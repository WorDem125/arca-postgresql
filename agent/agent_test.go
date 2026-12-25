package main

import (
	"bytes"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
)

func TestQueue(t *testing.T) {
	allowed = []string{"orders"}
	a := Archive{ID: uid(), DB: "orders", Local: true}
	s := State{Archives: []Archive{a}}
	for _, r := range []Request{
		{Op: "backup", DB: "notes"}, {Op: "backup", DB: "orders", Storage: "s3"},
		{Op: "restore", ID: a.ID, Target: "orders", Confirm: true},
		{Op: "restore", ID: a.ID, Target: "arca_test_new"},
		{Op: "restore", ID: a.ID, Target: "arca_test_../file", Confirm: true},
		{Op: "verify", ID: "../state.json"},
	} {
		if s.submit(r) == nil {
			t.Fatal("Не отклонено", r)
		}
	}
	r := Request{Op: "backup", DB: "orders", RequestID: "dedup"}
	if s.submit(r) != nil || s.submit(r) != nil || len(s.Jobs) != 1 {
		t.Fatal("Повтор запроса создал второе задание")
	}
	r.RequestID = "second"
	if s.submit(r) == nil {
		t.Fatal("Одновременный запуск")
	}
	s.Jobs[0].State = "done"
	r = Request{Op: "restore", ID: a.ID, Target: "arca_test_ok", Confirm: true}
	if s.submit(r) != nil {
		t.Fatal("Отказ безопасной цели")
	}
}

func TestSchedule(t *testing.T) {
	allowed = []string{"orders"}
	start := time.Date(2026, 5, 1, 3, 15, 0, 0, time.FixedZone("Владивосток", 36000))
	s := State{Schedules: []Schedule{{"orders", 60, start.Format(time.RFC3339), "local"}}}
	s.tick(start.Add(125 * time.Minute))
	if len(s.Jobs) != 2 || s.Jobs[0].Op != "backup" || s.Jobs[1].State != "error" || s.Schedules[0].Next != "2026-04-30T20:15:00Z" {
		t.Fatal(s)
	}
	s.tick(start.Add(126 * time.Minute))
	if len(s.Jobs) != 2 {
		t.Fatal("Повторный запуск до срока")
	}
}

func TestS3HTTP(t *testing.T) {
	// Локальный HTTP-стенд проверяет протокол запросов. Доступ к Яндексу проверяется отдельно.
	t.Chdir(t.TempDir())
	for _, k := range []string{"AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "ARCA_IAM_TOKEN"} {
		t.Setenv(k, "")
		t.Setenv(k+"_FILE", "")
	}
	bucket = "test"
	prevURL, prevMD := objectURL, metadataURL
	defer func() { objectURL = prevURL; metadataURL = prevMD; bucket = "" }()
	id := uid()
	const body = "synthetic data"
	if os.WriteFile("test.dump", []byte(body), 0600) != nil {
		t.Fatal("Нет файла")
	}
	hash, _, _ := sum(strings.NewReader(body))
	a := Archive{ID: id, SHA: hash}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/metadata" {
			if r.Header.Get("Metadata-Flavor") != "Google" {
				t.Error("Нет заголовка метаданных")
			}
			io.WriteString(w, `{"access_token":"unit-test"}`)
			return
		}
		if r.URL.Path != "/test/arca/"+id+".dump" {
			t.Error("Неверный путь")
		}
		auth := r.Header.Get("Authorization")
		if auth != "Bearer unit-test" && !strings.HasPrefix(auth, "AWS4-HMAC-SHA256 ") {
			t.Error("Нет авторизации")
		}
		switch r.Method {
		case "GET":
			io.WriteString(w, body)
		case "PUT":
			b, _ := io.ReadAll(r.Body)
			if !bytes.Equal(b, []byte(body)) {
				t.Error("Изменены байты")
			}
		case "DELETE":
			w.WriteHeader(204)
		default:
			t.Error("Неизвестный метод")
		}
	}))
	defer server.Close()
	metadataURL = server.URL + "/metadata"
	objectURL = server.URL
	if e := upload(&a, "test.dump"); e != nil {
		t.Fatal(e)
	}
	t.Setenv("AWS_ACCESS_KEY_ID", "unit-test")
	t.Setenv("AWS_SECRET_ACCESS_KEY", "unit-test")
	if e := upload(&a, "test.dump"); e != nil {
		t.Fatal(e)
	}
	if e := object("DELETE", id, "", nil, nil); e != nil {
		t.Fatal(e)
	}
	a.SHA = strings.Repeat("0", 64)
	if upload(&a, "test.dump") == nil {
		t.Fatal("Нет отказа при расхождении SHA-256")
	}
}
