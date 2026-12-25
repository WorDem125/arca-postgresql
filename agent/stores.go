package main

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strings"
	"syscall"
	"time"
)

type Provider struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Endpoint string `json:"endpoint"`
	Region   string `json:"region"`
}
type Store struct {
	Provider
	ProviderID string `json:"provider"`
	Bucket     string `json:"bucket"`
	Managed    bool   `json:"managed"`
	Checked    string `json:"checked"`
	Error      string `json:"error"`
	Disabled   bool   `json:"disabled"`
}
type access struct{ Key, Secret string }

var providers = []Provider{
	{"yandex", "Яндекс Object Storage", "https://storage.yandexcloud.net", "ru-central1"},
	{"selectel", "Selectel", "https://s3.ru-1.storage.selcloud.ru", "ru-1"},
	{"cloudru", "Cloud.ru", "https://s3.cloud.ru", "ru-central-1"},
	{"timeweb", "Timeweb Cloud", "https://s3.twcstorage.ru", "ru-1"},
	{"mws", "МТС Web Services", "https://storage.mwsapis.ru", "ru-central1"},
	{"beget", "Beget", "https://s3.ru1.storage.beget.cloud", "ru1"},
	{"custom", "Другое S3", "", ""},
}

func builtin() Store {
	return Store{Provider: Provider{"default", "Яндекс Облако", objectURL, "ru-central1"}, ProviderID: "yandex", Bucket: bucket, Managed: true}
}

var regionOK = regexp.MustCompile("^[a-zA-Z0-9-]{1,64}$")
var bucketOK = regexp.MustCompile("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$")
var selectelOK = regexp.MustCompile("^https://s3[.][a-z0-9-]+[.]storage[.]selcloud[.]ru$")

// Через клиент нельзя направить запросы сервера на произвольный внутренний адрес.
// В учебной сети разрешены только явно перечисленные локальные службы.
func permitted(v Store) bool {
	u, e := url.Parse(v.Endpoint)
	if e != nil || u.Host == "" || u.User != nil || v.Endpoint != u.Scheme+"://"+u.Host {
		return false
	}
	known := false
	for _, p := range providers {
		if p.ID == v.ProviderID {
			known = true
			if p.Endpoint == v.Endpoint {
				return true
			}
		}
	}
	if !known {
		return false
	}
	if v.ProviderID == "selectel" && selectelOK.MatchString(v.Endpoint) {
		return true
	}
	if u.Scheme == "https" && slices.Contains(strings.Split(os.Getenv("ARCA_ENDPOINTS"), ","), v.Endpoint) {
		return true
	}
	return os.Getenv("ARCA_LAB") == "1" && (v.Endpoint == "http://s3a:9000" || v.Endpoint == "http://s3b:9000")
}
func credentials(v Store) (access, error) {
	if v.Managed {
		return access{secret("AWS_ACCESS_KEY_ID"), secret("AWS_SECRET_ACCESS_KEY")}, nil
	}
	var a access
	if !archiveName.MatchString(v.ID) {
		return a, errors.New("Неверное имя подключения")
	}
	b, e := os.ReadFile("key-" + v.ID)
	if e != nil || json.Unmarshal(b, &a) != nil || a.Key == "" || a.Secret == "" {
		return a, errors.New("Замените ключи доступа к S3")
	}
	return a, nil
}
func saveAccess(id string, a access) error {
	f, e := os.CreateTemp(".", "key-new-")
	if e != nil {
		return errors.New("Не удалось создать файл доступа")
	}
	defer os.Remove(f.Name())
	writeErr := json.NewEncoder(f).Encode(a)
	syncErr := f.Sync()
	closeErr := f.Close()
	if writeErr != nil || syncErr != nil || closeErr != nil || os.Rename(f.Name(), "key-"+id) != nil {
		return errors.New("Не удалось сохранить ключи")
	}
	return syncDirectory()
}
func probe(v Store, key access) error {
	id := uid()
	f, clean, e := temporary("transfer")
	if e != nil {
		return e
	}
	defer clean()
	defer f.Close()
	body := uid()
	if _, e = io.WriteString(f, body); e != nil {
		return errors.New("Проверьте место для тестового объекта")
	}
	if _, e = f.Seek(0, 0); e != nil {
		return e
	}
	sha := fmt.Sprintf("%x", sha256.Sum256([]byte(body)))
	if e = sendObject(v, key, "PUT", id, sha, f, nil); e != nil {
		return fmt.Errorf("Проверка записи. %w", e)
	}
	h := sha256.New()
	read := sendObject(v, key, "GET", id, "", nil, h)
	if e = sendObject(v, key, "DELETE", id, "", nil, nil); e != nil {
		return fmt.Errorf("Проверьте право удаления. Остался тестовый объект arca/%s.dump. %w", id, e)
	}
	if read != nil || fmt.Sprintf("%x", h.Sum(nil)) != sha {
		return errors.New("Проверьте чтение S3 и целостность тестового объекта")
	}
	return nil
}
func manage(r Request) error {
	guard := lock("config.lock", syscall.LOCK_EX)
	defer guard.Close()
	s, _ := transaction(nil)
	if r.Op != "storeTest" && !r.Confirm {
		return errors.New("Подтвердите изменение хранилища")
	}
	if r.Op == "storeRename" {
		// Архивы и правила привязаны к постоянному ID. Меняется только подпись.
		return updateStore(r.StoreID, func(s *State, v *Store) error {
			name := strings.TrimSpace(r.Name)
			if name == "" || len(name) > 160 || strings.ContainsAny(name, "\r\n\t\x00") {
				return errors.New("Укажите короткое название хранилища")
			}
			for _, other := range s.Stores {
				if other.ID != v.ID && strings.EqualFold(name, other.Name) {
					return errors.New("Это название уже занято")
				}
			}
			v.Name = name
			return nil
		})
	}
	if r.Op == "storeToggle" {
		return updateStore(r.StoreID, func(s *State, v *Store) error {
			if r.Disabled {
				for _, p := range s.Rules {
					if slices.Contains(p.Targets, v.ID) {
						return errors.New("Сначала снимите назначение в " + p.Scope)
					}
				}
				for _, j := range s.Jobs {
					if (j.State == "running" || j.State == "queued") && slices.Contains(j.Targets, v.ID) {
						return errors.New("Дождитесь завершения задания")
					}
				}
			}
			v.Disabled = r.Disabled
			return nil
		})
	}
	existing := r.StoreID != ""
	v := r.Store
	key := access{r.AccessKey, r.SecretKey}
	if existing {
		var ok bool
		v, ok = s.lookup(r.StoreID)
		if !ok {
			return errors.New("Нет такого подключения")
		}
		if v.Managed && bucket == "" {
			return errors.New("Верните исходный бакет в установщике")
		}
		if r.Op == "storeTest" {
			var e error
			key, e = credentials(v)
			if e != nil {
				return e
			}
		} else if r.Op != "storeKeys" || v.Managed {
			return errors.New("Для этого подключения действие недоступно")
		}
	} else {
		if r.Op != "storeTest" && r.Op != "storeAdd" {
			return errors.New("Проверьте тип операции")
		}
		v.ID = uid()
		v.Managed = false
		v.Disabled = false
		v.Error = ""
		v.Checked = ""
		v.Endpoint = strings.TrimSuffix(strings.TrimSpace(v.Endpoint), "/")
		v.Name = strings.TrimSpace(v.Name)
		if v.Name == "" || len(v.Name) > 160 || strings.ContainsAny(v.Name, "\r\n") || !bucketOK.MatchString(v.Bucket) || strings.Contains(v.Bucket, "..") || !regionOK.MatchString(v.Region) {
			return errors.New("Укажите имя, регион и корректное имя бакета")
		}
		if !permitted(v) {
			return errors.New("Адрес отсутствует в списке разрешённых на сервере. Сверьте HTTPS-адрес и настройки установщика")
		}
		for _, o := range s.Stores {
			if r.Op == "storeAdd" && (strings.EqualFold(o.Name, v.Name) || (o.Bucket == v.Bucket && o.Endpoint == v.Endpoint)) {
				return errors.New("Такое имя или бакет уже подключены")
			}
		}
	}
	if !v.Managed && (key.Key == "" || key.Secret == "" || strings.ContainsAny(key.Key+key.Secret, "\r\n\x00")) {
		return errors.New("Введите оба ключа S3")
	}
	started := time.Now()
	err := probe(v, key)
	if err != nil {
		if existing && r.Op == "storeTest" {
			_ = updateStore(v.ID, func(_ *State, o *Store) error { o.Error = err.Error(); return nil })
		}
		return err
	}
	v.Checked = started.UTC().Format(time.RFC3339)
	v.Error = ""
	if r.Op != "storeTest" {
		if e := saveAccess(v.ID, key); e != nil {
			return e
		}
	}
	if existing {
		return updateStore(v.ID, func(_ *State, o *Store) error { *o = v; return nil })
	}
	if r.Op == "storeAdd" {
		_, err = transaction(func(s *State) error { s.Stores = append(s.Stores, v); return nil })
	}
	return err
}
func updateStore(id string, fn func(*State, *Store) error) error {
	_, err := transaction(func(s *State) error {
		for i := range s.Stores {
			if s.Stores[i].ID == id {
				return fn(s, &s.Stores[i])
			}
		}
		return errors.New("Хранилище не найдено")
	})
	return err
}
