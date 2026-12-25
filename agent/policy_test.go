package main

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestInheritance(t *testing.T) {
	t.Setenv("PGHOST", "db")
	allowed = []string{"orders", "crm/orders", "shop/orders"}
	s := State{Stores: []Store{{Provider: Provider{ID: "a"}}, {Provider: Provider{ID: "b"}}}}
	s.prepare()
	for _, r := range []Request{{Scope: "server", Targets: []string{"a"}}, {Scope: "node:crm", Targets: []string{"b"}}, {Scope: "db:shop/orders", Targets: []string{"a", "b"}}} {
		r.Confirm = true
		if e := s.setRule(r); e != nil {
			t.Fatal(e)
		}
	}
	for i, d := range allowed {
		if e := s.submit(Request{Op: "backup", DB: d, Storage: "auto"}); e != nil {
			t.Fatal(e)
		}
		if !slices.Equal(s.Jobs[0].Targets, [][]string{{"a"}, {"b"}, {"a", "b"}}[i]) {
			t.Fatal("Перепутаны назначения", d)
		}
	}
	if s.setRule(Request{Scope: "db:orders", Targets: []string{"unknown"}, Confirm: true}) == nil {
		t.Fatal("Принято неизвестное назначение")
	}
	if e := s.setRule(Request{Scope: "node:crm", Inherit: true, Confirm: true}); e != nil {
		t.Fatal(e)
	}
	if s.policy("crm/orders").Targets[0] != "a" || s.Jobs[1].Targets[0] != "b" {
		t.Fatal("Настройки изменили ранее поставленное задание")
	}
}

func TestRetry(t *testing.T) {
	allowed = []string{"orders"}
	now := time.Now().UTC()
	a := Archive{ID: uid(), DB: "orders", Cloud: "error", Storage: "both", Verified: true, TOC: true, Local: true, RetryAt: now.Add(time.Minute).Format(time.RFC3339), Targets: []string{"old"}}
	s := State{Archives: []Archive{a}, Rules: []Rule{{"server", []string{"new"}, 0}}}
	s.tick(now)
	if len(s.Jobs) > 0 {
		t.Fatal("Преждевременная передача")
	}
	s.tick(now.Add(2 * time.Minute))
	s.tick(now.Add(3 * time.Minute))
	if len(s.Jobs) != 1 || s.Jobs[0].Op != "upload" || s.Jobs[0].Targets[0] != "old" || s.Archives[0].RetryAt != "" {
		t.Fatal("Нарушен однократный повтор по старому адресу")
	}
}

func TestEndpointBoundary(t *testing.T) {
	t.Setenv("ARCA_LAB", "")
	t.Setenv("ARCA_ENDPOINTS", "https://storage.example.org")
	v := Store{ProviderID: "custom"}
	for _, endpoint := range []string{"http://s3a:9000", "http://127.0.0.1", "https://storage.example.org@other.example.org", "https://storage.example.org/path", "https://storage.example.org.evil"} {
		v.Endpoint = endpoint
		if permitted(v) {
			t.Fatal("Принят посторонний адрес")
		}
	}
	v.Endpoint = "https://storage.example.org"
	if !permitted(v) {
		t.Fatal("Отказ разрешённому адресу")
	}
	for _, p := range providers {
		if p.ID != "custom" && (p.Region == "" || !permitted(Store{Provider: p, ProviderID: p.ID})) {
			t.Fatal("Профиль", p.ID)
		}
	}
	raw, _ := json.Marshal(State{Stores: []Store{v}})
	if strings.Contains(string(raw), "secretKey") || strings.Contains(string(raw), "accessKey") {
		t.Fatal("Ключи в открытом состоянии")
	}
}
