package main

import (
	"os"
	"strings"
	"testing"
)

func TestPublishNoClobber(t *testing.T) {
	t.Chdir(t.TempDir())
	id := uid()
	if e := os.WriteFile("copy", []byte("1"), 0600); e != nil {
		t.Fatal(e)
	}
	if e := publish("copy", id); e != nil {
		t.Fatal(e)
	}
	if e := os.WriteFile("copy", []byte("2"), 0600); e != nil {
		t.Fatal(e)
	}
	if publish("copy", id) == nil {
		t.Fatal("Перезаписан прежний файл")
	}
	if b, e := os.ReadFile(id + ".dump"); e != nil || string(b) != "1" {
		t.Fatal("Утрачен исходный архив")
	}
	if publish("missing", uid()) == nil {
		t.Fatal("Скрыт сбой сохранения")
	}
}

func TestInterruptedFiles(t *testing.T) {
	t.Chdir(t.TempDir())
	keepFiles := []string{uid() + ".dump", "transfer-manual", "import-report", "notes.dump.part", "state.json"}
	garbage := []string{uid() + ".dump.part", "import-168401", "transfer-2834"}
	for _, p := range append(keepFiles, garbage...) {
		if e := os.WriteFile(p, []byte("данные"), 0600); e != nil {
			t.Fatal(e)
		}
	}
	if e := cleanInterrupted(); e != nil {
		t.Fatal(e)
	}
	for _, p := range keepFiles {
		if _, e := os.Stat(p); e != nil {
			t.Fatal("Удалён посторонний файл", p)
		}
	}
	for _, p := range garbage {
		if _, e := os.Stat(p); !os.IsNotExist(e) {
			t.Fatal("Не очищен временный файл", p)
		}
	}
}

func TestRotationRejectsCorruptedNewest(t *testing.T) {
	t.Chdir(t.TempDir())
	allowed = []string{"orders"}
	keep = 1
	defer func() { keep = 0 }()
	var ids []string
	for _, v := range []string{"исходные данные", "повреждение"} {
		id := uid()
		ids = append(ids, id)
		hash, n, _ := sum(strings.NewReader("исходные данные"))
		if e := os.WriteFile(id+".dump", []byte(v), 0600); e != nil {
			t.Fatal(e)
		}
		record(Archive{ID: id, DB: "orders", Local: true, Cloud: "off", Storage: "local", SHA: hash, Size: n, Verified: true, TOC: true})
	}
	rotate("orders")
	s, _ := transaction(nil)
	if len(s.Archives) != 2 || len(s.Jobs) != 1 || s.Jobs[0].State != "error" || s.find(ids[1]).Verified {
		t.Fatal("Ротация не заметила повреждение")
	}
	if _, e := os.Stat(ids[0] + ".dump"); e != nil {
		t.Fatal("Удалена предыдущая копия")
	}
}
