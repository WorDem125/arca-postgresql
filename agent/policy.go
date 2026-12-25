package main

import (
	"encoding/json"
	"errors"
	"maps"
	"os"
	"regexp"
	"slices"
	"strings"
)

type Node struct {
	Name      string   `json:"name"`
	Databases []string `json:"databases"`
}
type connection struct {
	Name, Host, User, Password string
	Databases                  []string
}
type Rule struct {
	Scope   string   `json:"scope"`
	Targets []string `json:"targets"`
	Keep    int      `json:"keep"`
}

var primaryDBs []string
var connections = map[string]connection{}
var nodes []Node
var nodeName = regexp.MustCompile("^[a-z][a-z0-9_-]{0,62}$")

func primaryName() string {
	n := os.Getenv("PGHOST")
	if n == "" {
		return "db"
	}
	return n
}
func baseName(key string) string {
	_, name, extra := strings.Cut(key, "/")
	if extra {
		return name
	}
	return key
}
func containerName(key string) string {
	n, _, extra := strings.Cut(key, "/")
	if extra {
		return n
	}
	return primaryName()
}

// Старые ключи основной базы действуют и после подключения других контейнеров.
// Внутри остальных узлов имя базы уникально только вместе с именем контейнера.
func reloadNodes() {
	if primaryDBs == nil {
		return
	}
	path := os.Getenv("ARCA_NODES_FILE")
	if path == "" {
		path = "/run/arca/nodes.json"
	}
	var list []connection
	raw, e := os.ReadFile(path)
	if e == nil {
		e = json.Unmarshal(raw, &list)
	}
	if e != nil && !os.IsNotExist(e) {
		die(errors.New("Проверьте доступ и формат списка контейнеров"))
	}
	nodes = []Node{{primaryName(), primaryDBs}}
	allowed = slices.Clone(primaryDBs)
	connections = map[string]connection{}
	for _, c := range list {
		if _, dup := connections[c.Name]; dup || !nodeName.MatchString(c.Name) || c.Name == primaryName() || c.Host == "" || c.User == "" || len(c.Databases) == 0 {
			die(errors.New("Неверный или повторный контейнер"))
		}
		n := Node{Name: c.Name}
		for _, d := range c.Databases {
			key := c.Name + "/" + d
			if !dbName.MatchString(d) || strings.HasPrefix(d, "arca_test_") || slices.Contains(allowed, key) {
				die(errors.New("Неверное или повторное имя базы"))
			}
			n.Databases = append(n.Databases, key)
			allowed = append(allowed, key)
		}
		connections[n.Name] = c
		nodes = append(nodes, n)
	}
}
func (s *State) prepare() {
	s.Nodes = nodes
	s.Providers = providers
	if s.Stores == nil {
		s.Stores = []Store{}
	}
	if bucket != "" {
		if old, ok := s.lookup("default"); !ok {
			s.Stores = append(s.Stores, builtin())
		} else if old.Bucket != bucket {
			die(errors.New("Изменился основной бакет. Верните прежний бакет и добавьте новый отдельно"))
		}
	}
	s.Cloud = false
	for _, v := range s.Stores {
		if !v.Disabled && (!v.Managed || bucket != "") {
			s.Cloud = true
		}
	}
	if len(s.Rules) == 0 {
		t := []string{}
		if bucket != "" {
			t = append(t, "default")
		}
		s.Rules = []Rule{{"server", t, keep}}
	}
}
func (s *State) lookup(id string) (Store, bool) {
	for _, v := range s.Stores {
		if v.ID == id {
			return v, true
		}
	}
	return Store{}, false
}
func (s *State) active(id string) bool {
	v, ok := s.lookup(id)
	return ok && !v.Disabled && (!v.Managed || bucket != "")
}

func (s *State) policy(db string) Rule {
	for _, k := range []string{"db:" + db, "node:" + containerName(db), "server"} {
		for _, r := range s.Rules {
			if k == r.Scope {
				return r
			}
		}
	}
	return Rule{}
}
func (s *State) setRule(r Request) error {
	valid := r.Scope == "server"
	for _, db := range allowed {
		valid = valid || r.Scope == "db:"+db || r.Scope == "node:"+containerName(db)
	}
	if !valid || !r.Confirm || r.Inherit && r.Scope == "server" || r.Keep < 0 || r.Keep > 10000 || len(r.Targets) > 12 {
		return errors.New("Проверьте уровень, подтверждение и число копий")
	}
	for i, id := range r.Targets {
		if !s.active(id) || slices.Contains(r.Targets[:i], id) {
			return errors.New("Хранилище отключено, не найдено или выбрано дважды")
		}
	}
	s.Rules = slices.DeleteFunc(s.Rules, func(v Rule) bool { return v.Scope == r.Scope })
	if !r.Inherit {
		s.Rules = append(s.Rules, Rule{r.Scope, append([]string{}, r.Targets...), r.Keep})
	}
	// Явное расписание S3 нельзя молча заменить локальной копией.
	for _, t := range s.Schedules {
		if (t.Storage == "s3" || t.Storage == "both") && len(s.policy(t.DB).Targets) == 0 {
			return errors.New("Сначала измените расписание S3 для " + t.DB)
		}
	}
	return nil
}
func (a Archive) destinations() []string {
	if len(a.Targets) > 0 {
		return a.Targets
	}
	if a.Cloud != "" && a.Cloud != "off" {
		return []string{"default"}
	}
	return nil
}
func (a Archive) clone() Archive {
	a.Replicas = maps.Clone(a.Replicas)
	a.Targets = slices.Clone(a.Targets)
	return a
}
func (a *Archive) mark(id, status string) {
	if a.Replicas == nil {
		a.Replicas = map[string]string{}
	}
	a.Replicas[id] = status
}
