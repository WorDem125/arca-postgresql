package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type Request struct {
	Passphrase string   `json:"passphrase,omitempty"`
	Name       string   `json:"name,omitempty"`
	Store      Store    `json:"store,omitempty"`
	StoreID    string   `json:"storeId,omitempty"`
	AccessKey  string   `json:"accessKey,omitempty"`
	SecretKey  string   `json:"secretKey,omitempty"`
	Scope      string   `json:"scope,omitempty"`
	Targets    []string `json:"targets,omitempty"`
	Keep       int      `json:"keep,omitempty"`
	Inherit    bool     `json:"inherit,omitempty"`
	Disabled   bool     `json:"disabled,omitempty"`
	Op         string   `json:"op"`
	DB         string   `json:"db,omitempty"`
	ID         string   `json:"id,omitempty"`
	RequestID  string   `json:"requestId,omitempty"`
	Target     string   `json:"target,omitempty"`
	Confirm    bool     `json:"confirm,omitempty"`
	Minutes    int      `json:"minutes,omitempty"`
	Next       string   `json:"next,omitempty"`
	Storage    string   `json:"storage,omitempty"`
}

type Archive struct {
	Encrypted  bool              `json:"encrypted,omitempty"`
	KeyID      string            `json:"keyId,omitempty"`
	RetryAt    string            `json:"retryAt,omitempty"`
	Prefix     string            `json:"prefix,omitempty"`
	Targets    []string          `json:"targets,omitempty"`
	Replicas   map[string]string `json:"replicas,omitempty"`
	ID         string            `json:"id"`
	DB         string            `json:"db"`
	Created    string            `json:"created"`
	Size       int64             `json:"size"`
	Duration   int64             `json:"durationMs"`
	SHA        string            `json:"sha256"`
	Verified   bool              `json:"verified"`
	TOC        bool              `json:"toc"`
	Restored   string            `json:"restored"`
	RestoredAt string            `json:"restoredAt"`
	Cloud      string            `json:"cloud"`
	Local      bool              `json:"local"`
	Storage    string            `json:"storage"`
	Error      string            `json:"error"`
	Deleting   bool              `json:"deleting,omitempty"`
	Imported   bool              `json:"imported,omitempty"`
}

type Job struct {
	Targets   []string `json:"targets,omitempty"`
	Started   string   `json:"started,omitempty"`
	Finished  string   `json:"finished,omitempty"`
	ID        string   `json:"id"`
	DB        string   `json:"db"`
	Op        string   `json:"op"`
	State     string   `json:"state"`
	Message   string   `json:"message"`
	Time      string   `json:"time"`
	Archive   string   `json:"archive"`
	Target    string   `json:"target,omitempty"`
	RequestID string   `json:"requestId,omitempty"`
	Storage   string   `json:"storage,omitempty"`
	Duration  int64    `json:"durationMs"`
}

type Schedule struct {
	DB      string `json:"db"`
	Minutes int    `json:"minutes"`
	Next    string `json:"next"`
	Storage string `json:"storage"`
}

type State struct {
	Encryption string     `json:"encryption"`
	KeyID      string     `json:"keyId,omitempty"`
	ServerID   string     `json:"serverId,omitempty"`
	Nodes      []Node     `json:"nodes"`
	Providers  []Provider `json:"providers"`
	Stores     []Store    `json:"stores"`
	Rules      []Rule     `json:"rules"`
	Databases  []string   `json:"databases"`
	Cloud      bool       `json:"cloud"`
	Archives   []Archive  `json:"archives"`
	Jobs       []Job      `json:"jobs"`
	Schedules  []Schedule `json:"schedules"`
}

var (
	dbName      = regexp.MustCompile("^[a-z][a-z0-9_]{0,62}$")
	targetName  = regexp.MustCompile("^arca_test_[a-z0-9_]{1,53}$")
	reqName     = regexp.MustCompile("^[a-zA-Z0-9_-]{1,100}$")
	archiveName = regexp.MustCompile("^[0-9a-f]{32}$")
	digest      = regexp.MustCompile("^[0-9a-f]{64}$")
	allowed     []string
	bucket      string
	keep        int
)

func now() string { return time.Now().UTC().Format(time.RFC3339) }
func uid() string { var bytes [16]byte; rand.Read(bytes[:]); return hex.EncodeToString(bytes[:]) }
func secret(key string) string {
	if p := os.Getenv(key + "_FILE"); p != "" {
		b, e := os.ReadFile(p)
		if e != nil {
			die(errors.New("Не удалось прочитать файл секрета " + key))
		}
		return strings.TrimRight(string(b), "\r\n")
	}
	return os.Getenv(key)
}
func die(e error) {
	json.NewEncoder(os.Stdout).Encode(map[string]string{"error": e.Error()})
	os.Exit(1)
}
func configure() {
	syscall.Umask(0077)
	path := os.Getenv("ARCA_DATA")
	if path == "" {
		path = "/data"
	}
	if os.Chdir(path) != nil {
		die(errors.New("Том ARCA недоступен"))
	}
	allowed = strings.Split(os.Getenv("ARCA_DATABASES"), ",")
	for i, d := range allowed {
		d = strings.TrimSpace(d)
		if !dbName.MatchString(d) || strings.HasPrefix(d, "arca_test_") || slices.Contains(allowed[:i], d) {
			die(errors.New("Проверьте список ARCA_DATABASES"))
		}
		allowed[i] = d
	}
	primaryDBs = slices.Clone(allowed)
	reloadNodes()
	bucket = os.Getenv("ARCA_BUCKET")
	if bucket != "" && !regexp.MustCompile("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$").MatchString(bucket) {
		die(errors.New("Некорректное имя бакета"))
	}
	if k := os.Getenv("ARCA_KEEP"); k != "" {
		n, e := strconv.Atoi(k)
		if e != nil || n < 0 {
			die(errors.New("Проверьте ARCA_KEEP"))
		}
		keep = n
	}
	if p := secret("PGPASSWORD"); p != "" {
		os.Setenv("PGPASSWORD", p)
	}
	os.Setenv("PGCONNECT_TIMEOUT", "8")
	os.Setenv("LC_ALL", "C")
}

func lock(p string, mode int) *os.File {
	f, e := os.OpenFile(p, os.O_RDWR|os.O_CREATE, 0600)
	if e != nil || syscall.Flock(int(f.Fd()), mode) != nil {
		die(errors.New("Не удалось заблокировать журнал. Проверьте права на том и состояние агента"))
	}
	return f
}

// Блокируем только чтение и замену журнала. Долгая работа с базой проходит вне этой секции.
func transaction(change func(*State) error) (State, error) {
	f := lock("state.lock", syscall.LOCK_EX)
	defer f.Close()
	s := State{Jobs: []Job{}, Schedules: []Schedule{}, Archives: []Archive{}}
	raw, e := os.ReadFile("state.json")
	if !errors.Is(e, os.ErrNotExist) && (e != nil || json.Unmarshal(raw, &s) != nil) {
		die(errors.New("Не удалось прочитать журнал ARCA, запись остановлена"))
	}
	if s.Encryption == "" && s.KeyID == "" {
		s.Encryption = "off"
	}
	s.Databases = allowed
	s.prepare()
	if change != nil && s.ServerID == "" {
		s.ServerID = uid()
	}
	if change == nil {
		return s, nil
	}
	if e = change(&s); e != nil {
		return s, e
	}
	tmp, e := os.OpenFile("state.tmp", os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0600)
	if e != nil || json.NewEncoder(tmp).Encode(s) != nil || tmp.Sync() != nil || tmp.Close() != nil || os.Rename("state.tmp", "state.json") != nil {
		die(errors.New("Журнал не сохранён. Проверьте свободное место и права на том"))
	}
	if e := syncDirectory(); e != nil {
		die(e)
	}
	return s, nil
}
func (s *State) find(id string) *Archive {
	for i, a := range s.Archives {
		if a.ID == id && archiveName.MatchString(id) && slices.Contains(allowed, a.DB) {
			return &s.Archives[i]
		}
	}
	return nil
}
func (s *State) add(j Job) {
	j.ID = uid()
	j.Time = now()
	s.Jobs = append([]Job{j}, s.Jobs...)
}
func (s *State) submit(r Request) error {
	if r.RequestID != "" {
		if !reqName.MatchString(r.RequestID) {
			return errors.New("Неверный формат идентификатора запроса")
		}
		for _, j := range s.Jobs {
			if j.RequestID == r.RequestID {
				if (r.Op == "copy" && !slices.Contains(j.Targets, r.StoreID)) || j.Op != r.Op || j.Target != r.Target || (r.Op == "backup" && j.DB != r.DB) || (r.ID != "" && r.ID != j.Archive) || (r.Storage != "" && r.Storage != "auto" && r.Storage != j.Storage) {
					return errors.New("Этот идентификатор уже использован для другого запроса")
				}
				return nil
			}
		}
	}
	var targets []string
	switch r.Op {
	case "backup", "schedule":
		if !slices.Contains(allowed, r.DB) {
			return errors.New("Эта база не разрешена в настройках агента")
		}
		targets = s.policy(r.DB).Targets
		// Для автоматического расписания назначение определяем в момент запуска.
		if r.Storage != "auto" || r.Op != "schedule" {
			if r.Storage == "" || r.Storage == "auto" {
				r.Storage = "local"
				if len(targets) > 0 {
					r.Storage = "both"
				}
			}
			if !(r.Op == "schedule" && r.Minutes == 0) && r.Storage != "local" && ((r.Storage != "both" && r.Storage != "s3") || len(targets) == 0) {
				return errors.New("Хранилище не настроено")
			}
			if r.Storage == "local" {
				targets = nil
			}
		}
		if r.Op == "schedule" {
			if r.Minutes < 0 || r.Minutes > 525600 {
				return errors.New("Интервал задаётся в минутах до одного года")
			}
			s.Schedules = slices.DeleteFunc(s.Schedules, func(t Schedule) bool { return t.DB == r.DB })
			if r.Minutes > 0 {
				next := time.Now().Add(time.Duration(r.Minutes) * time.Minute)
				if r.Next != "" {
					var e error
					next, e = time.Parse(time.RFC3339, r.Next)
					if e != nil || next.Before(time.Now().Add(-time.Minute)) {
						return errors.New("Укажите ближайший запуск с часовым поясом")
					}
				}
				s.Schedules = append(s.Schedules, Schedule{r.DB, r.Minutes, next.UTC().Format(time.RFC3339), r.Storage})
			}
			return nil
		}
		r.ID = uid()
	case "verify", "restore", "upload", "copy":
		a := s.find(r.ID)
		if a == nil {
			return errors.New("Архив не найден")
		}
		if a.Deleting {
			return errors.New("Выполняется ротация этой копии")
		}
		r.DB = a.DB
		targets = a.destinations()
		if r.Op == "copy" {
			if !s.active(r.StoreID) || slices.Contains(targets, r.StoreID) {
				return errors.New("Выберите новое доступное хранилище")
			}
			targets = []string{r.StoreID}
		}
		if r.Op == "upload" && len(targets) == 0 {
			targets = s.policy(r.DB).Targets
		}
		if r.Op == "upload" && len(targets) == 0 {
			return errors.New("Облако не настроено")
		}
		if r.Op == "restore" && (!r.Confirm || !targetName.MatchString(r.Target) || slices.Contains(allowed, r.Target)) {
			return errors.New("Подтвердите восстановление в новую базу arca_test_… без перезаписи исходных данных")
		}
	default:
		return errors.New("Неизвестная операция")
	}
	for _, j := range s.Jobs {
		if j.State != "running" && j.State != "queued" {
			continue
		}
		if (r.ID != "" && j.Archive == r.ID) || (j.Op == r.Op && j.DB == r.DB) || (r.Target != "" && j.Target == r.Target) {
			return errors.New("Такое задание уже выполняется. Обновите состояние")
		}
	}
	if r.Op == "upload" {
		s.find(r.ID).RetryAt = ""
	}
	s.add(Job{DB: r.DB, Op: r.Op, State: "queued", Archive: r.ID, RequestID: r.RequestID, Target: r.Target, Storage: r.Storage, Targets: targets})
	return nil
}

func rpc() {
	var r Request
	d := json.NewDecoder(io.LimitReader(os.Stdin, 8192))
	d.DisallowUnknownFields()
	if d.Decode(&r) != nil {
		die(errors.New("Некорректный запрос JSON"))
	}
	var change func(*State) error
	if r.Op == "download" {
		if e := download(r.ID); e != nil {
			die(e)
		}
		return
	}
	if r.Op == "encryption" {
		if err := configureEncryption(r); err != nil {
			die(err)
		}
	} else if strings.HasPrefix(r.Op, "store") {
		if err := manage(r); err != nil {
			die(err)
		}
	} else if r.Op == "rule" {
		change = func(s *State) error { return s.setRule(r) }
	} else if r.Op != "status" {
		change = func(s *State) error { return s.submit(r) }
	}
	s, e := transaction(change)
	if e != nil {
		die(e)
	}
	s.Archives = slices.DeleteFunc(s.Archives, func(a Archive) bool { return !slices.Contains(allowed, a.DB) })
	s.Jobs = slices.DeleteFunc(s.Jobs, func(j Job) bool { return !slices.Contains(allowed, j.DB) })
	s.Schedules = slices.DeleteFunc(s.Schedules, func(t Schedule) bool { return !slices.Contains(allowed, t.DB) })
	for i, v := range s.Stores {
		if v.Managed && bucket == "" {
			s.Stores[i].Disabled = true
			s.Stores[i].Error = "Верните исходный бакет в установщике"
		}
	}
	json.NewEncoder(os.Stdout).Encode(s)
}

func main() {
	if len(os.Args) == 2 && os.Args[1] == "check-vault" {
		if e := checkVault(); e != nil {
			die(e)
		}
		fmt.Println("Файл пароля и журнал согласованы")
		return
	}
	configure()
	switch {
	case len(os.Args) == 2 && os.Args[1] == "lab-bucket" && os.Getenv("ARCA_LAB") == "1":
		// Только из консоли Docker, через SSH клиент создать бакет не может.
		var r Request
		if json.NewDecoder(io.LimitReader(os.Stdin, 8192)).Decode(&r) != nil || !bucketOK.MatchString(r.Store.Bucket) || (r.Store.Endpoint != "http://s3a:9000" && r.Store.Endpoint != "http://s3b:9000") || r.Store.Managed {
			die(errors.New("Нужен учебный бакет"))
		}
		if e := sendObject(r.Store, access{r.AccessKey, r.SecretKey}, "LAB", uid(), "", nil, nil); e != nil {
			die(e)
		}
	case len(os.Args) == 2 && os.Args[1] == "serve":
		serve()
	case len(os.Args) == 2 && os.Args[1] == "rpc":
		rpc()
	case (len(os.Args) == 5 || len(os.Args) == 6 || len(os.Args) == 7) && os.Args[1] == "import":
		if e := importArchive(os.Args[2:]); e != nil {
			die(e)
		}
		fmt.Println("Архив импортирован и проверен")
	default:
		die(errors.New("Команды ARCA: serve, rpc, import"))
	}
}
