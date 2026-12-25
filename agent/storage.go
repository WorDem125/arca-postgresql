package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/aws/aws-sdk-go-v2/aws"
	v4 "github.com/aws/aws-sdk-go-v2/aws/signer/v4"
	"io"
	"net/http"
	"os"
	"regexp"
	"time"
)

var errRemoteMissing = errors.New("S3 не нашёл объект (HTTP 404)")
var errRemoteMismatch = errors.New("SHA-256 объекта S3 не совпадает")

var archivePrefix = regexp.MustCompile("^[0-9a-f]{32}/[a-zA-Z0-9_-]{1,80}/[a-z][a-z0-9_]{0,62}/$")
var objectURL = "https://storage.yandexcloud.net"
var metadataURL = "http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token"
var client = &http.Client{Transport: &http.Transport{}, Timeout: 12 * time.Minute, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}

func token() (string, error) {
	if t := secret("ARCA_IAM_TOKEN"); t != "" {
		return t, nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	r, _ := http.NewRequestWithContext(ctx, "GET", metadataURL, nil)
	r.Header.Set("Metadata-Flavor", "Google")
	resp, e := client.Do(r)
	if e != nil {
		return "", errors.New("Сервис метаданных недоступен")
	}
	defer resp.Body.Close()
	var data struct {
		Token string `json:"access_token"`
	}
	if resp.StatusCode != 200 || json.NewDecoder(io.LimitReader(resp.Body, 16384)).Decode(&data) != nil || data.Token == "" {
		return "", errors.New("Нет IAM-токена сервисного аккаунта")
	}
	return data.Token, nil
}
func object(method, id, sha string, src *os.File, dst io.Writer) error {
	return objectAt("default", method, id, sha, src, dst)
}
func objectAt(store, method, id, sha string, src *os.File, dst io.Writer, prefix ...string) error {
	v := builtin()
	if store != "default" || bucket != "" {
		s, _ := transaction(nil)
		if chosen, ok := s.lookup(store); ok {
			v = chosen
		} else if store != "default" {
			return errors.New("Старое хранилище недоступно")
		}
	}
	if v.Disabled {
		return errors.New("Хранилище отключено. Включите его для доступа к архиву")
	}
	key, e := credentials(v)
	if e != nil {
		return e
	}
	return sendObject(v, key, method, id, sha, src, dst, prefix...)
}
func sendObject(v Store, access access, method, id, sha string, src *os.File, dst io.Writer, prefix ...string) error {
	if v.Bucket == "" || !archiveName.MatchString(id) || (!v.Managed && !permitted(v)) {
		return errors.New("Облачное хранилище не настроено")
	}
	directory := ""
	if len(prefix) > 0 && prefix[0] != "" {
		directory = prefix[0]
		if !archivePrefix.MatchString(directory) {
			return errors.New("Некорректный путь резервной копии")
		}
	}
	url := v.Endpoint + "/" + v.Bucket + "/arca/" + directory + id + ".dump"
	if method == "LAB" && os.Getenv("ARCA_LAB") == "1" && !v.Managed {
		method = "PUT"
		url = v.Endpoint + "/" + v.Bucket
	}
	r, e := http.NewRequest(method, url, nil)
	if e != nil {
		return errors.New("Неверный адрес объекта")
	}
	if src != nil {
		stat, e := src.Stat()
		if e != nil {
			return errors.New("Не удалось прочитать архив для выгрузки")
		}
		r.Body = src
		r.ContentLength = stat.Size()
	} else {
		sha = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
	}
	key, sec := access.Key, access.Secret
	if key != "" || sec != "" {
		if key == "" || sec == "" {
			return errors.New("Неполные ключи S3")
		}
		r.Header.Set("X-Amz-Content-Sha256", sha)
		creds := aws.Credentials{AccessKeyID: key, SecretAccessKey: sec}
		if v4.NewSigner().SignHTTP(context.Background(), creds, r, sha, "s3", v.Region, time.Now().UTC()) != nil {
			return errors.New("Ошибка подписи S3")
		}
	} else {
		if !v.Managed || v.Endpoint != objectURL {
			return errors.New("Нужны ключи хранилища")
		}
		t, e := token()
		if e != nil {
			return e
		}
		r.Header.Set("Authorization", "Bearer "+t)
	}
	resp, e := client.Do(r)
	if e != nil {
		return errors.New("Нет соединения с S3")
	}
	defer resp.Body.Close()
	if resp.StatusCode == 403 {
		return errors.New("S3 отказал в доступе (403). Сверьте права, ключи и регион")
	}
	if method == "GET" && resp.StatusCode == http.StatusNotFound {
		return errRemoteMissing
	}
	if resp.StatusCode != 200 && !(method == "DELETE" && resp.StatusCode == 204) {
		return fmt.Errorf("S3 вернул HTTP %d", resp.StatusCode)
	}
	if dst != nil {
		if _, e = io.Copy(dst, resp.Body); e != nil {
			return errors.New("Обрыв чтения из S3")
		}
	}
	return nil
}
