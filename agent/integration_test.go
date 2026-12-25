package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
)

// Этот тест требует явного выбора изолированной тестовой PostgreSQL 16 и её клиентских утилит.
func TestStorageWithPostgres(t *testing.T) {
	db := os.Getenv("ARCA_TEST_DB")
	if db == "" {
		t.Skip("Нужна учебная база в ARCA_TEST_DB")
	}
	if !dbName.MatchString(db) {
		t.Fatal("Неверное имя базы")
	}
	t.Chdir(t.TempDir())
	t.Setenv("ARCA_DATA", ".")
	t.Setenv("ARCA_DATABASES", db)
	t.Setenv("ARCA_BUCKET", "local-test")
	t.Setenv("ARCA_IAM_TOKEN", "local-test")
	for _, k := range []string{"AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_ACCESS_KEY_ID_FILE", "AWS_SECRET_ACCESS_KEY_FILE", "ARCA_IAM_TOKEN_FILE"} {
		t.Setenv(k, "")
	}
	before := objectURL
	defer func() { objectURL = before; bucket = ""; keep = 0 }()
	configure()
	keep = 2
	var mu sync.Mutex
	objects := map[string]string{"unrelated": "marker"}
	failPut := false
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		if r.Header.Get("Authorization") != "Bearer local-test" || !strings.HasPrefix(r.URL.Path, "/local-test/arca/") {
			w.WriteHeader(403)
			return
		}
		switch r.Method {
		case "PUT":
			if failPut {
				w.WriteHeader(503)
				return
			}
			b, _ := io.ReadAll(r.Body)
			objects[r.URL.Path] = string(b)
		case "GET":
			b, ok := objects[r.URL.Path]
			if !ok {
				w.WriteHeader(404)
				return
			}
			io.WriteString(w, b)
		case "DELETE":
			delete(objects, r.URL.Path)
		}
	}))
	defer server.Close()
	objectURL = server.URL
	ids := []string{}
	for _, mode := range []string{"both", "s3", "both", "both"} {
		id := uid()
		ids = append(ids, id)
		j := Job{Op: "backup", DB: db, Storage: mode, Archive: id}
		if len(ids) == 1 {
			mu.Lock()
			failPut = true
			mu.Unlock()
			if execute(j) == nil {
				t.Fatal("Ожидался отказ при HTTP 503")
			}
			s, _ := transaction(nil)
			a := s.find(id)
			if a == nil || !a.Local || a.Cloud != "error" {
				t.Fatal("Локальная копия потеряна")
			}
			mu.Lock()
			failPut = false
			mu.Unlock()
			j.Op = "upload"
		}
		if err := execute(j); err != nil {
			t.Fatal(err)
		}
		s, _ := transaction(nil)
		a := s.find(id)
		if a == nil || a.Local != (mode != "s3") || a.Cloud != "ok" {
			t.Fatal("Неверный режим хранения")
		}
		if err := execute(Job{Op: "verify", DB: db, Archive: id}); err != nil {
			t.Fatal(err)
		}
		if mode == "s3" {
			if _, e := os.Stat(id + ".dump"); !os.IsNotExist(e) {
				t.Fatal("Лишняя копия")
			}
			origin, _ := os.Getwd()
			if e := os.Chdir(t.TempDir()); e != nil {
				t.Fatal(e)
			}
			if e := importArchive([]string{db, id, a.SHA}); e != nil {
				t.Fatal(e)
			}
			if e := os.Chdir(origin); e != nil {
				t.Fatal(e)
			}
		}
		t.Log(mode, id, a.Size, a.SHA)
		rotate(db)
		if len(ids) == 3 {
			if _, e := os.Stat(ids[0] + ".dump"); e != nil {
				t.Fatal("Ротация оставила на диске меньше двух копий")
			}
		}
	}
	mu.Lock()
	defer mu.Unlock()
	if len(objects) != 3 || objects["unrelated"] != "marker" || objects["/local-test/arca/"+ids[0]+".dump"] != "" {
		t.Fatal("Ошибка ротации")
	}
	if _, err := os.Stat(ids[0] + ".dump"); !os.IsNotExist(err) {
		t.Fatal("Старый файл остался на диске")
	}
}
