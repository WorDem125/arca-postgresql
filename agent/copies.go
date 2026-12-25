package main

import (
	"errors"
	"os"
)

// В режиме полной проверки ошибка любого обещанного места завершает задание ошибкой.
// Для чтения достаточно одной копии, повторно сверенной с исходной суммой.
func materialize(a *Archive, full bool) (string, func(), error) {
	clean := func() {}
	local := a.ID + ".dump"
	diskExpected := a.Local || a.Storage != "s3"
	cloudExpected := a.Cloud != "off" || a.Storage == "both" || a.Storage == "s3"
	var diskErr error
	if diskExpected {
		diskErr = check(a, local)
		a.Local = diskErr == nil
		if a.Local {
			if full && cloudExpected {
				if e := checkObject(a); e != nil {
					a.Cloud = "error"
					a.Error = "На диске проверено. S3 не подтверждён. " + e.Error() + ". Проверьте доступ и повторите проверку или выгрузку."
					return "", clean, errors.New(a.Error)
				}
				a.Cloud = "ok"
			}
			if a.Cloud != "error" && a.Cloud != "pending" {
				a.Error = ""
			}
			return local, clean, nil
		}
		a.Error = "Локальная копия непригодна. " + diskErr.Error()
		if !cloudExpected {
			return "", clean, errors.New(a.Error)
		}
	}
	a.Verified = false
	a.TOC = false
	f, cleanup, e := temporary("transfer")
	if e == nil {
		e = fetch(a, f, full)
		if f.Close() != nil && e == nil {
			e = errors.New("Ошибка записи временного файла. Проверьте место на диске")
		}
		if e == nil {
			e = check(a, f.Name())
		}
	}
	if e != nil {
		a.Cloud = "error"
		a.Error = "Не удалось проверить S3. " + e.Error() + ". Проверьте доступ и повторите проверку."
		if diskErr != nil {
			a.Error = "Локальная копия непригодна. " + diskErr.Error() + " " + a.Error
		}
		return "", cleanup, errors.New(a.Error)
	}
	a.Cloud = "ok"
	a.Error = ""
	for _, status := range a.Replicas {
		if status == "error" {
			a.Cloud = "error"
			a.Error = "Получен исправный архив. Одно из хранилищ недоступно. Проверьте остальные копии."
			break
		}
	}
	if diskErr != nil {
		a.Error = "Локальная копия непригодна. " + diskErr.Error() + " Доступна проверенная копия S3. Скачайте её в отдельный файл и проверьте диск."
		if full {
			return "", cleanup, errors.New(a.Error)
		}
	}
	return f.Name(), cleanup, nil
}

// Заново проверяем источник перед каждой попыткой. Повтор GET может подтвердить
// предыдущий PUT, даже если тогда не удалось прочитать ответ или скачать объект.
func push(a *Archive) error {
	path := a.ID + ".dump"
	if !a.Local && a.Storage == "s3" {
		// Если локального файла нет, исправная реплика может восстановить остальные.
		good, clean, e := materialize(a, false)
		defer clean()
		if e != nil {
			return e
		}
		if e = upload(a, good); e != nil {
			a.Cloud = "error"
			a.Error = e.Error()
			return e
		}
		a.Cloud = "ok"
		a.Error = ""
		return nil
	}
	if e := check(a, path); e != nil {
		// Независимую облачную копию не перезаписываем повреждённым файлом.
		_, clean, err := materialize(a, true)
		defer clean()
		if err != nil {
			return err
		}
		return errors.New("Файл изменился во время проверки. Повторите выгрузку")
	}
	a.Local = true
	previous := a.Cloud
	if a.Storage == "local" {
		a.Storage = "both"
	}
	a.Cloud = "pending"
	a.Error = ""
	record(*a)
	var err error
	if previous == "ok" || previous == "error" {
		err = checkObject(a)
		if errors.Is(err, errRemoteMissing) || errors.Is(err, errRemoteMismatch) || len(a.Targets) > 1 {
			err = upload(a, path)
		}
	} else {
		err = upload(a, path)
	}
	if err != nil {
		a.Cloud = "error"
		if check(a, path) != nil {
			a.Local = false
			a.Error = "Локальный файл изменился. Выгрузка не подтверждена. Сохраните остальные копии и повторите проверку."
		} else {
			a.Error = "На сервере сохранено. Выгрузка в S3 не подтверждена. " + err.Error() + ". Проверьте доступ и повторите выгрузку."
		}
		return errors.New(a.Error)
	}
	a.Cloud = "ok"
	if a.Storage == "s3" {
		record(*a)
		if os.Remove(path) != nil {
			a.Error = "S3 проверен, но удалить промежуточную копию не удалось. Проверьте том."
			return errors.New(a.Error)
		}
		a.Local = false
		if e := syncDirectory(); e != nil {
			a.Error = e.Error()
			return e
		}
	} else {
		a.Storage = "both"
	}
	return nil
}
