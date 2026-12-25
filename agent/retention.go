package main

import (
	"errors"
	"os"
	"reflect"
	"slices"
	"syscall"
)

// Сначала проверяем весь набор, затем удаляем. Каждому месту хранения нужны
// собственные KEEP более свежих копий. Импортированные архивы вне ротации.
func rotate(db string) {
	if !slices.Contains(allowed, db) {
		return
	}
	guard := lock("rotation.lock", syscall.LOCK_EX)
	defer guard.Close()
	s, _ := transaction(nil)
	keep := s.policy(db).Keep
	if keep <= 0 {
		return
	}
	var own []Archive
	for _, a := range s.Archives {
		if a.DB == db && !a.Imported {
			own = append(own, a)
		}
	}
	if len(own) <= keep {
		return
	}
	disk, remote := 0, map[string]int{}
	var obsolete []Archive
	for _, a := range own {
		if !archiveName.MatchString(a.ID) || !digest.MatchString(a.SHA) || a.Deleting || a.Cloud == "pending" {
			stopRotation(db, a.ID, "Проверьте журнал и дождитесь завершения передачи")
			return
		}
		before := a.clone()
		_, clean, e := materialize(&a, true)
		clean()
		if !reflect.DeepEqual(before, a) {
			record(a)
		}
		if e != nil {
			stopRotation(db, a.ID, e.Error())
			return
		}
		onDisk, inCloud := a.Local, a.Cloud == "ok"
		if !onDisk && !inCloud || a.Error != "" {
			stopRotation(db, a.ID, "Не все места хранения подтверждены. Повторите проверку")
			return
		}
		enough := true
		for _, id := range a.destinations() {
			if remote[id] < keep {
				enough = false
			}
		}
		if (!onDisk || disk >= keep) && enough {
			obsolete = append(obsolete, a)
			continue
		}
		if onDisk {
			disk++
		}
		if inCloud {
			for _, id := range a.destinations() {
				remote[id]++
			}
		}
	}
	for _, a := range obsolete {
		if !removeExpired(a) {
			return
		}
	}
}

func stopRotation(db, id, msg string) {
	transaction(func(s *State) error {
		s.add(Job{Op: "rotate", DB: db, Archive: id, State: "error", Message: "Удаление остановлено. " + msg})
		return nil
	})
}

func removeExpired(a Archive) bool {
	_, e := transaction(func(s *State) error {
		row := s.find(a.ID)
		if row == nil || !reflect.DeepEqual(*row, a) {
			return errors.New("Состояние копии изменилось")
		}
		for _, j := range s.Jobs {
			if j.Archive == a.ID && (j.State == "queued" || j.State == "running") {
				return errors.New("Копия нужна активному заданию")
			}
		}
		row.Deleting = true
		return nil
	})
	if e != nil {
		stopRotation(a.DB, a.ID, e.Error())
		return false
	}
	j := Job{Op: "rotate", DB: a.DB, Archive: a.ID, State: "done", Message: "Удалено по политике хранения"}
	if a.Cloud == "ok" {
		for _, id := range a.destinations() {
			if objectAt(id, "DELETE", a.ID, "", nil, nil, a.Prefix) != nil {
				j.State = "error"
				j.Message = "S3 не подтвердил удаление. Проверьте объект и доступ"
				a.Cloud = "error"
				a.mark(id, "error")
				break
			}
			a.mark(id, "off")
		}
		if j.State == "done" {
			a.Cloud = "off"
		}
	}
	if j.State == "done" && a.Local {
		if os.Remove(a.ID+".dump") != nil {
			j.State = "error"
			j.Message = "Не удалось удалить локальный файл. Проверьте права и наличие копии"
		} else {
			a.Local = false
			if e := syncDirectory(); e != nil {
				j.State = "error"
				j.Message = e.Error()
			}
		}
	}
	transaction(func(s *State) error {
		if j.State == "done" {
			s.Archives = slices.DeleteFunc(s.Archives, func(v Archive) bool { return v.ID == a.ID })
		} else if row := s.find(a.ID); row != nil {
			a.Error = j.Message
			if !a.Local {
				a.Verified = false
				a.TOC = false
			}
			*row = a
		}
		s.add(j)
		return nil
	})
	return j.State == "done"
}
