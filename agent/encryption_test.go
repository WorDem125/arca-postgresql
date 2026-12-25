package main

import (
	"bytes"
	"errors"
	"os"
	"strings"
	"testing"
)

// Файлы пароля и состояния могут находиться на разных томах и пережить сбой по отдельности.
func TestEncryptionRecovery(t *testing.T) {
	t.Chdir(t.TempDir())
	dir := t.TempDir()
	t.Setenv("ARCA_VAULT", dir)
	p := uid()
	request := Request{Op: "encryption", Confirm: true, Passphrase: p}
	for _, bad := range []string{"", "short", p + " ", p + "\n", p + "\x00", strings.Repeat("я", 129)} {
		r := request
		r.Passphrase = bad
		if configureEncryption(r) == nil {
			t.Fatal("Принят недопустимый пароль")
		}
	}
	if e := configureEncryption(Request{Passphrase: p}); e == nil {
		t.Fatal("Нет подтверждения")
	}
	id := uid()
	if e := writePassword(id, p); e != nil {
		t.Fatal(e)
	}
	if e := dumpFile(&Archive{DB: "orders"}, "lost"); !errors.Is(e, errPassword) {
		t.Fatal("Потеря журнала не остановила копирование")
	}
	wrong := request
	wrong.Passphrase = uid()
	if configureEncryption(wrong) == nil {
		t.Fatal("Подменён ключ незавершённой операции")
	}
	if e := configureEncryption(request); e != nil {
		t.Fatal(e)
	}
	s, _ := transaction(nil)
	if s.Encryption != "on" || s.KeyID != id {
		t.Fatal("Журнал не восстановлен")
	}
	raw, e := os.ReadFile("state.json")
	if e != nil || bytes.Contains(raw, []byte(p)) {
		t.Fatal("Ошибка приватности журнала")
	}
	if _, e := os.Stat("archive.password"); !os.IsNotExist(e) {
		t.Fatal("Пароль оказался в каталоге архивов")
	}
	if e := os.Chmod(passwordFile(), 0644); e != nil {
		t.Fatal(e)
	}
	if _, e := readPassword(id); e == nil {
		t.Fatal("Принят общедоступный файл")
	}
	if e := os.Remove(passwordFile()); e != nil {
		t.Fatal(e)
	}
	if e := dumpFile(&Archive{DB: "orders"}, "lost"); !errors.Is(e, errPassword) {
		t.Fatal("Копирование продолжилось без ключа")
	}
	if configureEncryption(wrong) == nil {
		t.Fatal("Утраченный ключ заменён другим")
	}
}

func TestEncryptionDuringBackup(t *testing.T) {
	t.Chdir(t.TempDir())
	t.Setenv("ARCA_VAULT", t.TempDir())
	_, e := transaction(func(s *State) error { s.add(Job{Op: "backup", State: "queued"}); return nil })
	if e != nil {
		t.Fatal(e)
	}
	if configureEncryption(Request{Confirm: true, Passphrase: uid()}) == nil {
		t.Fatal("Изменены условия принятого задания")
	}
}
