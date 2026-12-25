package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strings"
	"sync"
	"testing"
)

// Проверяем оба места хранения, имитируя только транспорт S3. Утилиты PostgreSQL настоящие.
func TestRecoveryWithPostgres(t *testing.T) {
	db := os.Getenv("ARCA_TEST_DB")
	if db == "" {
		t.Skip("Нужна учебная база в ARCA_TEST_DB")
	}
	t.Chdir(t.TempDir())
	t.Setenv("ARCA_DATA", ".")
	t.Setenv("ARCA_DATABASES", db)
	t.Setenv("ARCA_BUCKET", "local-test")
	t.Setenv("ARCA_IAM_TOKEN", "test")
	for _, k := range []string{"AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_ACCESS_KEY_ID_FILE", "AWS_SECRET_ACCESS_KEY_FILE", "ARCA_IAM_TOKEN_FILE"} {
		t.Setenv(k, "")
	}
	before := objectURL
	defer func() { objectURL = before; bucket = ""; keep = 0 }()
	configure()
	keep = 1
	var mu sync.Mutex
	objects := map[string][]byte{}
	puts, deletes := 0, 0
	offline := false
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		id := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/local-test/arca/"), ".dump")
		if !archiveName.MatchString(id) {
			w.WriteHeader(400)
			return
		}
		switch r.Method {
		case "PUT":
			puts++
			objects[id], _ = io.ReadAll(r.Body)
		case "GET":
			if offline {
				w.WriteHeader(503)
				return
			}
			if b, ok := objects[id]; ok {
				w.Write(b)
			} else {
				w.WriteHeader(404)
			}
		case "DELETE":
			deletes++
			delete(objects, id)
			w.WriteHeader(204)
		}
	}))
	defer server.Close()
	objectURL = server.URL
	key := func(mode string) string {
		id := uid()
		if e := execute(Job{Op: "backup", DB: db, Archive: id, Storage: mode}); e != nil {
			t.Fatal(e)
		}
		return id
	}
	read := func(id string) Archive {
		s, _ := transaction(nil)
		a := s.find(id)
		if a == nil {
			t.Fatal("Исчезла запись", id)
		}
		return *a
	}
	verify := func(id string) error { return execute(Job{Op: "verify", DB: db, Archive: id}) }
	uploadAgain := func(id string) error { return execute(Job{Op: "upload", DB: db, Archive: id}) }
	assertCounts := func(wantPuts, wantDeletes int) {
		t.Helper()
		mu.Lock()
		defer mu.Unlock()
		if puts != wantPuts || deletes != wantDeletes {
			t.Fatalf("PUT %d, DELETE %d", puts, deletes)
		}
	}
	old := key("both")
	id := key("both")
	path := id + ".dump"
	original, e := os.ReadFile(path)
	if e != nil {
		t.Fatal(e)
	}
	write := func(b []byte) {
		if e := os.WriteFile(path, b, 0600); e != nil {
			t.Fatal(e)
		}
	}
	write([]byte("повреждение"))
	rotate(db)
	assertCounts(2, 0)
	if read(id).Local || read(id).Cloud != "ok" || !read(id).Verified || !strings.Contains(read(id).Error, "S3") {
		t.Fatal("Повреждение диска не отмечено")
	}
	if !read(old).Local {
		t.Fatal("Прежняя копия потеряна")
	}
	if verify(id) == nil {
		t.Fatal("Полная проверка ошибочно подтвердила оба места")
	}
	if uploadAgain(id) == nil {
		t.Fatal("Разрешена отправка испорченного файла")
	}
	assertCounts(2, 0)
	var out bytes.Buffer
	if e = sendArchive(id, &out); e != nil {
		t.Fatal(e)
	}
	var reply struct {
		Data   []byte
		SHA256 string
	}
	if json.Unmarshal(out.Bytes(), &reply) != nil || !bytes.Equal(reply.Data, original) || reply.SHA256 != read(id).SHA {
		t.Fatal("Не получен исходный архив из S3")
	}
	t.Log("Диск повреждён, полная проверка отклонена, скачан проверенный архив S3", id, reply.SHA256)
	if os.Getenv("ARCA_TEST_RESTORE") == "1" {
		target := "arca_test_" + uid()
		if e = execute(Job{Op: "restore", DB: db, Archive: id, Target: target}); e != nil {
			t.Fatal(e)
		}
		defer func() {
			if e := pg("dropdb", "--no-password", "--maintenance-db", db, target); e != nil {
				t.Error("Проверьте тестовую базу", target)
			}
		}()
		if read(id).Restored != target || read(id).Error == "" || read(id).Local {
			t.Fatal("Потеряна отметка об отказе диска")
		}
		for _, source := range []string{db, target} {
			result, err := exec.Command("psql", "-XwAt", "-d", source, "-c", "SELECT count(*),sum(amount) FROM orders").Output()
			if err != nil || string(result) != "4|1000\n" {
				t.Fatal("Отличается контрольная сумма заказов")
			}
			t.Log("Запрос к", source, strings.TrimSpace(string(result)))
		}
	}
	if current, e := os.ReadFile(path); e != nil || string(current) != "повреждение" {
		t.Fatal("Повреждённый исходник изменён")
	}
	mu.Lock()
	objects[id] = []byte("ошибка в облаке")
	mu.Unlock()
	out.Reset()
	if sendArchive(id, &out) == nil || out.Len() != 0 || read(id).Cloud != "error" || read(id).Verified {
		t.Fatal("Не заблокирован отказ обоих мест")
	}
	write(original)
	rotate(db)
	assertCounts(2, 0)
	if read(id).Cloud != "error" || !read(id).Local || verify(id) == nil {
		t.Fatal("Опубликован ложный успех S3")
	}
	if e = uploadAgain(id); e != nil {
		t.Fatal(e)
	}
	if e = uploadAgain(id); e != nil {
		t.Fatal(e)
	}
	assertCounts(3, 0)
	mu.Lock()
	offline = true
	mu.Unlock()
	if verify(id) == nil || uploadAgain(id) == nil || read(id).Cloud != "error" {
		t.Fatal("Сбой 503 не замечен")
	}
	assertCounts(3, 0)
	rotate(db)
	assertCounts(3, 0)
	mu.Lock()
	offline = false
	mu.Unlock()
	if e = verify(id); e != nil || read(id).Error != "" || read(id).Cloud != "ok" {
		t.Fatal("Проверка не восстановила статус", e)
	}
	if e = uploadAgain(id); e != nil {
		t.Fatal(e)
	}
	assertCounts(3, 0)
	rotate(db)
	assertCounts(3, 1)
	if _, e := os.Stat(old + ".dump"); !os.IsNotExist(e) {
		t.Fatal("Старая копия не удалена после устранения ошибок")
	}
	t.Log("Ротация отложена при порче диска, ошибке SHA-256 в S3 и HTTP 503. После исправления удалён один старый архив")
	cloudID := key("s3")
	mu.Lock()
	offline = true
	mu.Unlock()
	if verify(cloudID) == nil || read(cloudID).Verified || read(cloudID).TOC || read(cloudID).Cloud != "error" {
		t.Fatal("Недоступный S3 отмечен исправным")
	}
	mu.Lock()
	offline = false
	mu.Unlock()
	if e = verify(cloudID); e != nil || read(cloudID).Cloud != "ok" || read(cloudID).Local {
		t.Fatal("Не восстановлен статус облачной копии")
	}
	entries, _ := os.ReadDir(".")
	for _, entry := range entries {
		if temporaryName.MatchString(entry.Name()) {
			t.Fatal("Остался временный файл", entry.Name())
		}
	}
}
