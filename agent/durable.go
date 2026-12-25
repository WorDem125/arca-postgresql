package main

import (
	"errors"
	"fmt"
	"os"
	"regexp"
	"syscall"
)

func syncDirectory() error {
	return syncFolder(".")
}

func syncFolder(dir string) error {
	d, e := os.Open(dir)
	if e == nil {
		e = d.Sync()
		if d.Close() != nil && e == nil {
			e = errors.New("Закрытие каталога")
		}
	}
	if e != nil {
		return errors.New("Каталог не синхронизирован. Проверьте том и свободное место до повтора")
	}
	return nil
}

// Жёсткая ссылка создаёт окончательное имя без перезаписи ранее сохранённой копии.
func publish(tmp, id string) error {
	if !archiveName.MatchString(id) {
		return errors.New("Неверное имя архива")
	}
	f, e := os.OpenFile(tmp, os.O_RDWR, 0)
	if e != nil {
		return errors.New("Не удалось открыть архив перед сохранением")
	}
	syncErr := f.Sync()
	if f.Close() != nil || syncErr != nil {
		return errors.New("Запись архива не подтверждена. Проверьте том и свободное место")
	}
	if os.Link(tmp, id+".dump") != nil {
		return errors.New("Не удалось сохранить файл. Проверьте свободное место, поддержку жёстких ссылок и отсутствие архива с тем же именем")
	}
	if e = os.Remove(tmp); e != nil {
		return errors.New("Окончательное имя создано. Не удалось снять временную ссылку, проверьте том")
	}
	return syncDirectory()
}

// Импорт и скачивание могут выполняться даже во время перезапуска основного процесса.
func temporary(prefix string) (*os.File, func(), error) {
	guard := lock("work.lock", syscall.LOCK_SH)
	f, e := os.CreateTemp(".", prefix+"-*")
	if e != nil {
		guard.Close()
		return nil, func() {}, errors.New("Не удалось создать временный файл. Проверьте место на томе")
	}
	return f, func() {
		if e := os.Remove(f.Name()); e != nil && !os.IsNotExist(e) {
			fmt.Fprintln(os.Stderr, "ARCA: не удалось убрать временный файл, проверьте том")
		}
		guard.Close()
	}, nil
}

var temporaryName = regexp.MustCompile(`^([0-9a-f]{32}\.dump\.part|(transfer|import|key-new)-[0-9]+)$`)

func cleanInterrupted() error {
	// Тот же порядок блокировок, что при проверке и сохранении ключей.
	config := lock("config.lock", syscall.LOCK_EX)
	defer config.Close()
	guard := lock("work.lock", syscall.LOCK_EX)
	defer guard.Close()
	entries, e := os.ReadDir(".")
	if e != nil {
		return errors.New("Проверьте права чтения каталога ARCA")
	}
	for _, entry := range entries {
		if entry.Type().IsRegular() && temporaryName.MatchString(entry.Name()) {
			if os.Remove(entry.Name()) != nil {
				return errors.New("Не удалось очистить временные файлы. Проверьте права и состояние тома")
			}
		}
	}
	return syncDirectory()
}
