package main

import (
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"
)

type inspectTransport func(*http.Request) (*http.Response, error)

func (f inspectTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// Проверяем настоящие адреса и поля подписи на границе HTTP.
// Транспорт перехватывает запрос в памяти до любого сетевого соединения.
func TestProviderRequests(t *testing.T) {
	original := client
	defer func() { client = original }()
	for _, p := range providers {
		if p.ID == "custom" {
			continue
		}
		t.Run(p.ID, func(t *testing.T) {
			id := uid()
			prefix := uid() + "/crm/orders/"
			calls := 0
			client = &http.Client{Transport: inspectTransport(func(r *http.Request) (*http.Response, error) {
				calls++
				if r.URL.String() != p.Endpoint+"/arca-test/arca/"+prefix+id+".dump" || r.Method != "GET" {
					t.Fatal("Неверный путь")
				}
				if !strings.Contains(r.Header.Get("Authorization"), "/"+p.Region+"/s3/aws4_request") || r.Header.Get("X-Amz-Content-Sha256") == "" {
					t.Fatal("Не указан регион или сумма")
				}
				return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader("данные")), Header: make(http.Header)}, nil
			})}
			var dst strings.Builder
			err := sendObject(Store{Provider: p, ProviderID: p.ID, Bucket: "arca-test"}, access{uid(), uid()}, "GET", id, "", nil, &dst, prefix)
			if err != nil || calls != 1 || dst.String() != "данные" {
				t.Fatal("Ошибка обработки ответа", err)
			}
			t.Log(fmt.Sprintf("Без сети %s, %s, SigV4, путь подтверждён", p.Endpoint, p.Region))
		})
	}
}
