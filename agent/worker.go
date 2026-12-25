package main

import (
	"errors"
	"fmt"
	"slices"
	"syscall"
	"time"
)

// После первого сбоя даём сети восстановиться. Повторяем передачу один раз,
// используя уже проверенный файл и прежний набор адресов. Восстановление и
// резервирование из-за обрыва связи заново не запускаются.
func (s *State) retryTransfers(t time.Time) {
	for i := range s.Archives {
		a := &s.Archives[i]
		if a.RetryAt == "" || !slices.Contains(allowed, a.DB) {
			continue
		}
		at, e := time.Parse(time.RFC3339, a.RetryAt)
		if e != nil || at.After(t) {
			continue
		}
		if !a.Local || !a.Verified || !a.TOC || a.Cloud != "error" || a.Deleting {
			a.RetryAt = ""
			continue
		}
		if e = s.submit(Request{Op: "upload", ID: a.ID, RequestID: "retry-" + a.ID}); e != nil {
			continue
		}
		a.RetryAt = ""
		return
	}
}
func (s *State) tick(t time.Time) {
	s.retryTransfers(t)
	for i, task := range s.Schedules {
		if !slices.Contains(allowed, task.DB) || task.Minutes <= 0 {
			continue
		}
		next, e := time.Parse(time.RFC3339, task.Next)
		if e != nil || next.After(t) {
			continue
		}
		interval := time.Duration(task.Minutes) * time.Minute
		missed := t.Sub(next) / interval
		s.Schedules[i].Next = next.Add((missed + 1) * interval).UTC().Format(time.RFC3339)
		if missed > 0 {
			s.add(Job{DB: task.DB, Op: "schedule", State: "error", Message: fmt.Sprintf("Пропущено запусков: %d. Выполняется одна актуальная копия", missed)})
		}
		if e = s.submit(Request{Op: "backup", DB: task.DB, Storage: task.Storage}); e != nil {
			s.add(Job{DB: task.DB, Op: "schedule", State: "error", Message: e.Error()})
		}
	}
}
func serve() {
	runner := lock("serve.lock", syscall.LOCK_EX|syscall.LOCK_NB)
	defer runner.Close()
	if e := cleanInterrupted(); e != nil {
		die(e)
	}
	transaction(func(s *State) error {
		for i, j := range s.Jobs {
			if j.State == "running" {
				s.Jobs[i].State = "error"
				s.Jobs[i].Message = "Работа прервана перезапуском. Проверьте результат перед повтором"
			}
		}
		for i, a := range s.Archives {
			if a.Deleting {
				s.Archives[i].Deleting = false
				s.Archives[i].Error = "Ротация прервана. Проверьте наличие копии"
			}
			if a.Cloud == "pending" {
				s.Archives[i].Cloud = "error"
				s.Archives[i].Error = "Передача прервана, повторите выгрузку"
			}
		}
		return nil
	})
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	idle := errors.New("Нет изменений")
	for {
		reloadNodes()
		var j Job
		transaction(func(s *State) error {
			before := len(s.Jobs)
			retryCount := 0
			for _, a := range s.Archives {
				if a.RetryAt != "" {
					retryCount++
				}
			}
			s.tick(time.Now())
			for _, a := range s.Archives {
				if a.RetryAt != "" {
					retryCount--
				}
			}
			for i := len(s.Jobs) - 1; i >= 0; i-- {
				if s.Jobs[i].State == "queued" {
					s.Jobs[i].State = "running"
					s.Jobs[i].Started = now()
					j = s.Jobs[i]
					return nil
				}
			}
			if len(s.Jobs) == before && retryCount == 0 {
				return idle
			}
			return nil
		})
		if j.ID == "" {
			<-ticker.C
			continue
		}
		start := time.Now()
		e := execute(j)
		transaction(func(s *State) error {
			for i, v := range s.Jobs {
				if v.ID == j.ID {
					v.Duration = time.Since(start).Milliseconds()
					v.Finished = now()
					if e == nil && j.Op == "restore" {
						if a := s.find(j.Archive); a != nil && !a.Local && a.Verified {
							v.Message = "Восстановлено из проверенной копии S3. " + a.Error
						}
					}
					v.State = "done"
					if e != nil {
						v.State = "error"
						v.Message = e.Error()
					}
					s.Jobs[i] = v
					break
				}
			}
			return nil
		})
		if j.Op == "backup" && e == nil {
			rotate(j.DB)
		}
	}
}

func record(a Archive) {
	transaction(func(s *State) error {
		if old := s.find(a.ID); old != nil {
			*old = a
		} else {
			s.Archives = append([]Archive{a}, s.Archives...)
		}
		return nil
	})
}

func execute(j Job) error {
	if !slices.Contains(allowed, j.DB) {
		return errors.New("Доступ к базе отозван")
	}

	var a Archive
	if j.Op == "backup" {
		b, e := backup(j)
		if e != nil {
			return e
		}
		a = b
		record(a)
		if a.Cloud == "off" {
			return nil
		}
	} else {
		s, _ := transaction(nil)
		b := s.find(j.Archive)
		if b == nil || b.DB != j.DB {
			return errors.New("Копия не найдена")
		}
		a = *b
	}
	defer func() { record(a) }()
	switch j.Op {
	case "backup", "upload":
		if len(a.Targets) == 0 {
			a.Targets = j.Targets
		}
		e := push(&a)
		if j.Op == "backup" && j.ID != "" && e != nil && a.Cloud == "error" && a.Local && a.Verified && a.TOC {
			a.RetryAt = time.Now().Add(2 * time.Minute).UTC().Format(time.RFC3339)
			return fmt.Errorf("%w Агент повторит отправку один раз через 2 минуты", e)
		}
		return e
	case "copy":
		return copyArchive(&a, j.Targets[0])
	case "verify", "restore":
		path, clean, e := materialize(&a, j.Op == "verify")
		defer clean()
		if e != nil {
			return e
		}
		if j.Op == "restore" {
			if e = restore(j, path); e != nil {
				return e
			}
			a.Restored = j.Target
			a.RestoredAt = now()
		}
		return nil
	default:
		return errors.New("Неизвестное задание")
	}
}
