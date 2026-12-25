package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"slices"
)

// Для восстановления достаточно одной проверенной реплики. Полная проверка
// охватывает все обещанные адреса, включая те, которые уже не входят в правило.
func fetch(a *Archive, f *os.File, full bool) error {
	var last error
	found := false
	for _, id := range a.destinations() {
		if found && !full {
			break
		}
		var e error
		if found {
			e = checkAt(a, id)
		} else {
			if e = f.Truncate(0); e == nil {
				_, e = f.Seek(0, io.SeekStart)
			}
			if e == nil {
				e = objectAt(id, "GET", a.ID, "", nil, f, a.Prefix)
			}
			if e == nil {
				e = check(a, f.Name())
			}
		}
		if e == nil {
			found = true
			a.mark(id, "ok")
		} else {
			last = e
			a.mark(id, "error")
		}
	}
	if !found {
		if last == nil {
			return errors.New("Нет подключённых копий")
		}
		return last
	}
	if full && last != nil {
		return fmt.Errorf("Одна из копий недоступна. %w", last)
	}
	return nil
}
func checkObject(a *Archive) error {
	var last error
	for _, id := range a.destinations() {
		if e := checkAt(a, id); e != nil {
			a.mark(id, "error")
			last = e
		} else {
			a.mark(id, "ok")
		}
	}
	return last
}
func upload(a *Archive, path string) error {
	dest := a.destinations()
	if len(dest) == 0 {
		dest = []string{"default"}
	}
	var last error
	for _, id := range dest {
		if a.Replicas[id] != "" {
			// Сетевой сбой или отказ в чтении не означает, что объект отсутствует.
			e := checkAt(a, id)
			if e == nil {
				a.mark(id, "ok")
				continue
			}
			if !errors.Is(e, errRemoteMismatch) && !errors.Is(e, errRemoteMissing) {
				a.mark(id, "error")
				last = e
				continue
			}
		}
		if e := uploadAt(a, path, id); e != nil {
			a.mark(id, "error")
			last = e
		} else {
			a.mark(id, "ok")
		}
	}
	return last
}
func copyArchive(a *Archive, id string) error {
	path, clean, e := materialize(a, false)
	defer clean()
	if e != nil {
		return e
	}
	if e = checkAt(a, id); e != nil && !errors.Is(e, errRemoteMissing) {
		return e
	}
	if e != nil {
		if e = uploadAt(a, path, id); e != nil {
			return e
		}
	}
	a.Targets = append(slices.Clone(a.destinations()), id)
	a.mark(id, "ok")
	if a.Cloud != "error" {
		a.Cloud = "ok"
	}
	if a.Storage == "local" {
		a.Storage = "both"
	}
	return nil
}
