package main

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"strings"
	"syscall"
	"unicode/utf8"

	"filippo.io/age"
)

// В Compose и установщике пароль лежит на отдельном томе. Для запуска
// отдельного процесса без контейнера используется рабочий каталог.
func vault() string {
	if v := os.Getenv("ARCA_VAULT"); v != "" {
		return v
	}
	return "."
}
func passwordFile() string { return vault() + "/archive.password" }

const ageHeader = "age-encryption.org/v1\n"

var errPassword = errors.New("Пароль архива отсутствует или файл повреждён. Восстановите archive.password из защищённой копии либо используйте исходный пароль на чистом сервере")
var errDecrypt = errors.New("Не удалось открыть архив age. Проверьте пароль исходного сервера и целостность файла")

// Идентификатор случаен. В журнал и паспорт не попадает даже хеш пароля.
func readPassword(id string) (string, error) {
	st, e := os.Lstat(passwordFile())
	if e != nil || !st.Mode().IsRegular() || st.Mode().Perm() != 0600 || st.Sys().(*syscall.Stat_t).Uid != uint32(os.Geteuid()) || st.Size() > 400 {
		return "", errPassword
	}
	raw, e := os.ReadFile(passwordFile())
	if e != nil {
		return "", errPassword
	}
	digest, body, ok := strings.Cut(string(raw), "\n")
	key, p, found := strings.Cut(body, "\n")
	hash := sha256.Sum256([]byte(body))
	if !ok || !found || !archiveName.MatchString(key) || key != id || hex.EncodeToString(hash[:]) != digest || p == "" {
		return "", errPassword
	}
	return p, nil
}

func writePassword(id, p string) error {
	f, e := os.CreateTemp(vault(), "key-new-")
	if e != nil {
		return errPassword
	}
	defer os.Remove(f.Name())
	body := id + "\n" + p
	hash := sha256.Sum256([]byte(body))
	_, e = f.WriteString(hex.EncodeToString(hash[:]) + "\n" + body)
	syncErr := f.Sync()
	if f.Close() != nil || e != nil || syncErr != nil || os.Link(f.Name(), passwordFile()) != nil {
		return errors.New("Пароль не сохранён. Проверьте свободное место и наличие прежнего файла archive.password")
	}
	return syncFolder(vault())
}

func configureEncryption(r Request) error {
	p := r.Passphrase
	if !r.Confirm || !utf8.ValidString(p) || len(p) < 16 || len(p) > 256 || strings.TrimSpace(p) != p || strings.ContainsAny(p, "\x00\r\n") || strings.ContainsRune(p, utf8.RuneError) {
		return errors.New("Подтвердите пароль от 16 до 256 байт без пробелов по краям и переносов строк")
	}
	guard := lock("config.lock", syscall.LOCK_EX)
	defer guard.Close()
	_, e := transaction(func(s *State) error {
		for _, j := range s.Jobs {
			if j.Op == "backup" && (j.State == "running" || j.State == "queued") {
				return errors.New("Дождитесь завершения резервирования перед изменением шифрования")
			}
		}
		if s.KeyID == "" {
			if r.Disabled {
				return errors.New("Шифрование ещё не настроено")
			}
			// После сбоя между записью файла и журнала завершить настройку
			// можно только с прежним паролем. Другой ключ не подменит существующий.
			raw, err := os.ReadFile(passwordFile())
			if errors.Is(err, os.ErrNotExist) {
				s.KeyID = uid()
				if err := writePassword(s.KeyID, p); err != nil {
					return err
				}
			} else {
				parts := strings.SplitN(string(raw), "\n", 3)
				if err != nil || len(parts) != 3 {
					return errPassword
				}
				old, e := readPassword(parts[1])
				if e != nil || subtle.ConstantTimeCompare([]byte(old), []byte(p)) != 1 {
					return errPassword
				}
				s.KeyID = parts[1]
			}
		} else {
			old, err := readPassword(s.KeyID)
			if err != nil {
				return err
			}
			if subtle.ConstantTimeCompare([]byte(old), []byte(p)) != 1 {
				return errors.New("Нужен прежний пароль шифрования этого сервера")
			}
		}
		s.Encryption = "on"
		if r.Disabled {
			s.Encryption = "off"
		}
		return nil
	})
	return e
}

// Дамп поступает из stdout pg_dump прямо в age. Временный файл уже зашифрован.
func dumpFile(a *Archive, tmp string) error {
	s, _ := transaction(nil)
	if s.Encryption == "off" {
		if s.KeyID == "" {
			if _, e := os.Lstat(passwordFile()); !os.IsNotExist(e) {
				return errPassword
			}
		}
		return pgNode(a.DB, "pg_dump", "--no-password", "--format=custom", "--file", tmp, "--dbname", baseName(a.DB))
	}
	if s.Encryption != "on" {
		return errors.New("Неизвестный режим шифрования. Копирование остановлено")
	}
	p, e := readPassword(s.KeyID)
	if e != nil {
		return e
	}
	recipient, e := age.NewScryptRecipient(p)
	if e != nil {
		return errPassword
	}
	f, e := os.OpenFile(tmp, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if e != nil {
		return errors.New("Не удалось создать файл архива")
	}
	defer f.Close()
	w, e := age.Encrypt(f, recipient)
	if e != nil {
		return errors.New("Не удалось начать шифрование")
	}
	if e = pgStream(a.DB, nil, w, "pg_dump", "--no-password", "--format=custom", "--dbname", baseName(a.DB)); e != nil {
		return e
	}
	if w.Close() != nil || f.Sync() != nil {
		return errors.New("Ошибка записи зашифрованного архива")
	}
	a.Encrypted = true
	a.KeyID = s.KeyID
	return nil
}

// pg_restore --list может закрыть канал после оглавления. Дочитываем поток,
// чтобы age проверил и последнюю порцию данных до допуска к восстановлению.
func readDump(a *Archive, path string, args ...string) error {
	f, e := os.Open(path)
	if e != nil {
		return errors.New("Не удалось открыть копию")
	}
	defer f.Close()
	header := make([]byte, len(ageHeader))
	_, _ = io.ReadFull(f, header)
	if string(header) != ageHeader {
		if a.Encrypted {
			return errDecrypt
		}
		return pgNode(a.DB, "pg_restore", append(args, path)...)
	}
	s, _ := transaction(nil)
	p, e := readPassword(s.KeyID)
	if e != nil {
		return e
	}
	identity, e := age.NewScryptIdentity(p)
	if e != nil {
		return errPassword
	}
	identity.SetMaxWorkFactor(18)
	if _, e = f.Seek(0, 0); e != nil {
		return errDecrypt
	}
	reader, e := age.Decrypt(f, identity)
	if e != nil {
		return errDecrypt
	}
	a.Encrypted = true
	a.KeyID = s.KeyID
	if e = pgStream(a.DB, reader, nil, "pg_restore", args...); e != nil {
		return e
	}
	if _, e = io.Copy(io.Discard, reader); e != nil {
		return errDecrypt
	}
	return nil
}

// Диагностика работает и при остановленном агенте, на томах только для чтения.
// Пароль не попадает в консоль и не передаётся параметром командной строки.
func checkVault() error {
	st, e := os.Lstat(vault())
	if e != nil || !st.IsDir() || st.Mode().Perm() != 0700 || st.Sys().(*syscall.Stat_t).Uid != uint32(os.Geteuid()) {
		return errors.New("Проверьте владельца тома пароля и права 0700")
	}
	var s State
	raw, e := os.ReadFile("state.json")
	if !errors.Is(e, os.ErrNotExist) && (e != nil || json.Unmarshal(raw, &s) != nil) {
		return errors.New("Не удалось прочитать журнал для сверки пароля")
	}
	if s.KeyID == "" {
		if _, e = os.Lstat(passwordFile()); !os.IsNotExist(e) || (s.Encryption != "" && s.Encryption != "off") {
			return errPassword
		}
		return nil
	}
	if s.Encryption != "on" && s.Encryption != "off" {
		return errPassword
	}
	_, e = readPassword(s.KeyID)
	return e
}
