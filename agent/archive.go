package main

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"reflect"
	"slices"
	"strings"
	"syscall"
	"time"
)

// Не передаём клиенту stderr PostgreSQL. Там могут быть имена пользователей и строки данных.
func pg(name string, args ...string) error { return pgNode("", name, args...) }
func pgNode(db, name string, args ...string) error {
	return pgStream(db, nil, nil, name, args...)
}
func pgStream(db string, input io.Reader, output io.Writer, name string, args ...string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Stdin = input
	cmd.Stdout = output
	cmd.Env = []string{"LC_ALL=C", "PGCONNECT_TIMEOUT=8"}
	for _, k := range []string{"PGHOST", "PGPORT", "PGUSER", "PGPASSWORD", "PGSSLMODE", "PGSSLROOTCERT", "PGPASSFILE"} {
		if v, ok := os.LookupEnv(k); ok {
			cmd.Env = append(cmd.Env, k+"="+v)
		}
	}
	if node, _, extra := strings.Cut(db, "/"); extra {
		c, ok := connections[node]
		if !ok {
			return errors.New("Контейнер отключён")
		}
		cmd.Env = []string{"LC_ALL=C", "PGCONNECT_TIMEOUT=8", "PGHOST=" + c.Host, "PGUSER=" + c.User, "PGPASSWORD=" + c.Password, "PGPORT=5432"}
	}
	var stderr strings.Builder
	cmd.Stderr = &stderr
	if e := cmd.Run(); e != nil {
		if ctx.Err() != nil {
			return errors.New("Превышено время работы " + name)
		}
		msg := stderr.String()
		switch {
		case strings.Contains(msg, "authentication failed"), strings.Contains(msg, "no password supplied"):
			return errors.New("PostgreSQL отклонил авторизацию. Проверьте имя пользователя и пароль")
		case strings.Contains(msg, "already exists"):
			return errors.New("Объект назначения уже существует. Выберите новую базу")
		case strings.Contains(msg, "permission denied"):
			return errors.New("Недостаточно прав PostgreSQL для " + name)
		case strings.Contains(msg, "connection to server"), strings.Contains(msg, "could not translate"):
			return errors.New("Нет соединения с PostgreSQL. Проверьте адрес, сеть и доступ")
		default:
			return errors.New("Ошибка " + name + ". Проверьте формат, права доступа и место на диске")
		}
	}
	return nil
}
func sum(r io.Reader) (string, int64, error) {
	h := sha256.New()
	n, e := io.Copy(h, r)
	return hex.EncodeToString(h.Sum(nil)), n, e
}
func check(a *Archive, path string) error {
	a.Verified = false
	a.TOC = false
	f, e := os.Open(path)
	if e != nil {
		return errors.New("Архив недоступен на диске")
	}
	defer f.Close()
	hash, n, e := sum(f)
	if e != nil || n == 0 || hash != a.SHA {
		return errors.New("SHA-256 не совпадает. Этот файл использовать нельзя")
	}
	a.Verified = true
	a.Size = n
	if e = readDump(a, path, "--list"); e != nil {
		return fmt.Errorf("pg_restore не смог прочитать оглавление архива. %w", e)
	}
	a.TOC = true
	return nil
}
func backup(j Job) (Archive, error) {
	start := time.Now()
	path := j.Archive + ".dump"
	tmp := path + ".part"
	defer os.Remove(tmp)
	a := Archive{Targets: j.Targets, ID: j.Archive, DB: j.DB, Storage: j.Storage, Cloud: "off"}
	// Путь закреплён за архивом. Переназначение базы не перемещает старые файлы.
	if j.ID != "" || len(j.Targets) > 0 {
		s, _ := transaction(nil)
		node := containerName(j.DB)
		if !nodeName.MatchString(node) {
			node = "primary"
		}
		if archiveName.MatchString(s.ServerID) {
			a.Prefix = s.ServerID + "/" + node + "/" + baseName(j.DB) + "/"
		}
	}
	if e := dumpFile(&a, tmp); e != nil {
		return a, e
	}
	f, e := os.Open(tmp)
	if e != nil {
		return a, errors.New("Файл копии недоступен")
	}
	a.SHA, _, e = sum(f)
	f.Close()
	if e != nil {
		return a, errors.New("Ошибка чтения новой копии")
	}
	if e = check(&a, tmp); e != nil {
		return a, e
	}
	if e = publish(tmp, a.ID); e != nil {
		return a, e
	}
	a.Local = true
	a.Created = now()
	a.Duration = time.Since(start).Milliseconds()
	if j.Storage != "local" {
		a.Cloud = "pending"
	}
	return a, nil
}

func uploadAt(a *Archive, path, store string) error {
	f, e := os.Open(path)
	if e != nil {
		return errors.New("Нет файла для выгрузки")
	}
	defer f.Close()
	hash, n, e := sum(f)
	if e != nil || n == 0 || hash != a.SHA {
		return errors.New("Передача отменена. Контрольная сумма локального архива изменилась")
	}
	if _, e = f.Seek(0, io.SeekStart); e != nil {
		return errors.New("Не удалось перечитать файл перед передачей")
	}
	if e = objectAt(store, "PUT", a.ID, a.SHA, f, nil, a.Prefix); e != nil {
		return e
	}
	return checkAt(a, store)
}

func checkAt(a *Archive, store string) error {
	h := sha256.New()
	if e := objectAt(store, "GET", a.ID, "", nil, h, a.Prefix); e != nil {
		return e
	}
	if hex.EncodeToString(h.Sum(nil)) != a.SHA {
		return errRemoteMismatch
	}
	return nil
}

func restore(j Job, path string) error {
	if !targetName.MatchString(j.Target) || slices.Contains(allowed, j.Target) {
		return errors.New("Запись поверх источника запрещена")
	}
	if e := pgNode(j.DB, "createdb", "--no-password", "--maintenance-db", baseName(j.DB), "--template=template0", j.Target); e != nil {
		return e
	}
	if e := readDump(&Archive{DB: j.DB}, path, "--no-password", "--single-transaction", "--exit-on-error", "--no-owner", "--no-privileges", "--dbname", j.Target); e != nil {
		return fmt.Errorf("%w. Проверьте новую базу %s вручную", e, j.Target)
	}
	return pgNode(j.DB, "psql", "-X", "-w", "-d", j.Target, "-v", "ON_ERROR_STOP=1", "-c", "SELECT count(*) FROM pg_catalog.pg_class")
}
func download(id string) error { return sendArchive(id, os.Stdout) }
func sendArchive(id string, out io.Writer) error {
	guard := lock("rotation.lock", syscall.LOCK_SH)
	defer guard.Close()
	s, _ := transaction(nil)
	a := s.find(id)
	if a == nil {
		return errors.New("Архив не найден")
	}
	if a.Deleting {
		return errors.New("Выполняется ротация этой копии")
	}
	before := a.clone()
	path, clean, e := materialize(a, false)
	defer clean()
	if !reflect.DeepEqual(before, *a) {
		transaction(func(current *State) error {
			// Не возвращаем уже удалённую запись и не теряем результат параллельной проверки.
			if row := current.find(id); row != nil && reflect.DeepEqual(*row, before) {
				*row = *a
			}
			return nil
		})
	}
	if e != nil {
		return e
	}
	f, e := os.Open(path)
	if e != nil {
		return errors.New("Копия недоступна")
	}
	defer f.Close()
	if _, e = fmt.Fprint(out, `{"data":"`); e != nil {
		return errors.New("Нет связи для скачивания. Повторите запрос")
	}
	enc := base64.NewEncoder(base64.StdEncoding, out)
	if _, e = io.Copy(enc, f); e != nil || enc.Close() != nil {
		return errors.New("Скачивание прервано. Получите файл заново и сверьте SHA-256")
	}
	if _, e = fmt.Fprintf(out, "\",\"sha256\":\"%s\"}\n", a.SHA); e != nil {
		return errors.New("Передача файла прервана. Повторите запрос")
	}
	return nil
}

// Импорт доступен только администратору, минуя SSH-команду клиента.
func importArchive(args []string) error {
	db, id, sha := args[0], args[1], args[2]
	if !slices.Contains(allowed, db) || !archiveName.MatchString(id) || !digest.MatchString(sha) {
		return errors.New("Проверьте базу, идентификатор и ожидаемую сумму SHA-256")
	}
	a := Archive{DB: db, ID: id, SHA: sha, Created: now(), Local: true, Cloud: "off", Storage: "local", Imported: true}
	f, clean, e := temporary("import")
	if e != nil {
		return errors.New("Нельзя создать файл импорта")
	}
	defer clean()
	if len(args) == 4 && args[3] == "-" {
		_, e = io.Copy(f, os.Stdin)
	} else if len(args) == 5 {
		// Для аварийного переноса нужны исходный путь и доверенная сумма из внешнего журнала.
		if args[4] != "" && !archivePrefix.MatchString(args[4]) {
			f.Close()
			return errors.New("Укажите исходный каталог архива с завершающим слешем")
		}
		a.Prefix = args[4]
		a.Targets = []string{args[3]}
		e = objectAt(args[3], "GET", id, "", nil, f, a.Prefix)
		a.Cloud = "ok"
		a.Storage = "both"
		a.mark(args[3], "ok")
	} else if len(args) == 4 {
		src, err := os.Open(args[3])
		if err != nil {
			f.Close()
			return errors.New("Файл для импорта недоступен")
		}
		_, e = io.Copy(f, src)
		src.Close()
	} else {
		e = object("GET", id, "", nil, f)
		a.Cloud = "ok"
		a.Storage = "both"
	}
	if f.Close() != nil || e != nil {
		return errors.New("Ошибка при получении архива")
	}
	if e = check(&a, f.Name()); e != nil {
		return e
	}
	_, e = transaction(func(s *State) error {
		for _, old := range s.Archives {
			if old.ID == id {
				return errors.New("Архив уже зарегистрирован")
			}
		}
		if e := publish(f.Name(), id); e != nil {
			return e
		}
		s.Archives = append([]Archive{a}, s.Archives...)
		s.add(Job{DB: db, Op: "import", State: "done", Archive: id, Message: "Проверены SHA-256 и оглавление"})
		return nil
	})
	return e
}
