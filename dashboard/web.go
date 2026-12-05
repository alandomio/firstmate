package main

// Server-rendered pages. Every route is a read.

import (
	"bytes"
	"context"
	"embed"
	"fmt"
	"html/template"
	"io/fs"
	"log"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"
)

//go:embed templates static
var assets embed.FS

const (
	freshFor  = 60 * time.Second // a younger snapshot is served as is
	usableFor = 5 * time.Minute  // an older one is rebuilt before serving
)

// Loader provides the data behind the pages.
type Loader interface {
	Load(ctx context.Context) *Snapshot
	FullItem(ctx context.Context, snap *Snapshot, it Item) (Item, error)
}

type Server struct {
	loader Loader
	hosts  map[string]bool // exact Host names accepted
	now    func() time.Time
	pages  map[string]*template.Template

	mu         sync.Mutex
	snap       *Snapshot
	readAt     time.Time // when the load of snap finished
	refreshing bool
	load       sync.Mutex
}

// NewServer accepts requests addressed to one of hosts or to a *.ts.net name.
func NewServer(loader Loader, hosts []string) (*Server, error) {
	s := &Server{loader: loader, hosts: map[string]bool{}, now: time.Now, pages: map[string]*template.Template{}}
	for _, h := range hosts {
		s.hosts[strings.ToLower(h)] = true
	}
	for _, page := range []string{"board", "piano", "task"} {
		t, err := template.New("layout.html").Funcs(s.funcs()).ParseFS(assets, "templates/layout.html", "templates/"+page+".html")
		if err != nil {
			return nil, err
		}
		s.pages[page] = t
	}
	return s, nil
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	static, err := fs.Sub(assets, "static")
	if err != nil {
		panic(err)
	}
	mux.Handle("GET /static/", http.StripPrefix("/static/", http.FileServerFS(static)))
	mux.Handle("GET /{$}", http.RedirectHandler("/board", http.StatusFound))
	mux.HandleFunc("GET /board", s.board)
	mux.HandleFunc("GET /piano", s.plan)
	mux.HandleFunc("GET /task/{home}/{id}", s.task)
	return s.guard(mux)
}

// guard keeps the server read-only and refuses foreign Host names, so a web
// page elsewhere cannot rebind its own name to this address and read it.
func (s *Server) guard(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			w.Header().Set("Allow", "GET, HEAD")
			http.Error(w, "sola lettura", http.StatusMethodNotAllowed)
			return
		}
		host, _, err := net.SplitHostPort(r.Host)
		if err != nil {
			host = r.Host
		}
		host = strings.ToLower(strings.TrimSuffix(host, "."))
		if !s.hosts[host] && !strings.HasSuffix(host, ".ts.net") {
			http.Error(w, "nome host non accettato", http.StatusForbidden)
			return
		}
		h := w.Header()
		h.Set("Content-Security-Policy", "default-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
		h.Set("Cache-Control", "no-store")
		h.Set("Referrer-Policy", "no-referrer")
		h.Set("X-Content-Type-Options", "nosniff")
		next.ServeHTTP(w, r)
	})
}

// snapshot serves a recent snapshot at once and refreshes it in the background.
func (s *Server) snapshot() *Snapshot {
	s.mu.Lock()
	snap := s.snap
	if snap != nil {
		// Age counts from the end of the load, which can be slow on a busy machine.
		age := s.now().Sub(s.readAt)
		if age < usableFor {
			if age >= freshFor && !s.refreshing {
				s.refreshing = true
				go s.refresh()
			}
			s.mu.Unlock()
			return snap
		}
	}
	s.mu.Unlock()
	return s.refresh()
}

func (s *Server) refresh() *Snapshot {
	s.load.Lock()
	defer s.load.Unlock()
	s.mu.Lock()
	if s.snap != nil && s.now().Sub(s.readAt) < freshFor {
		defer s.mu.Unlock()
		s.refreshing = false
		return s.snap
	}
	s.mu.Unlock()
	// Not the request context: the result is shared by every viewer.
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	start := time.Now()
	snap := s.loader.Load(ctx)
	log.Printf("data read in %s, %d warnings", time.Since(start).Round(100*time.Millisecond), len(snap.Warnings))
	s.mu.Lock()
	defer s.mu.Unlock()
	s.snap, s.readAt, s.refreshing = snap, s.now(), false
	return snap
}

type page struct {
	Title, Nav, Self string
	Taken            time.Time
	Warnings         []string
	Remote           []Home
	Projects         []string
	Project          string
	Data             any
}

func (s *Server) newPage(snap *Snapshot, r *http.Request, nav, title string) page {
	p := page{Title: title, Nav: nav, Self: r.URL.RequestURI(), Taken: snap.Taken, Warnings: snap.Warnings, Project: r.URL.Query().Get("progetto")}
	for _, h := range snap.Homes {
		if h.Remote != "" {
			p.Remote = append(p.Remote, h)
		}
	}
	return p
}

func (s *Server) render(w http.ResponseWriter, name string, p page) {
	var buf bytes.Buffer
	if err := s.pages[name].Execute(&buf, p); err != nil {
		log.Printf("render %s: %v", name, err)
		http.Error(w, "pagina non generata", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	_, _ = w.Write(buf.Bytes())
}

func (s *Server) board(w http.ResponseWriter, r *http.Request) {
	snap := s.snapshot()
	p := s.newPage(snap, r, "board", "Board")
	p.Projects = projects(snap, s.now())
	p.Data = buildBoard(snap, p.Project, r.URL.Query().Get("tutte"), s.now())
	s.render(w, "board", p)
}

// nodeArgs passes a node and the status table to a nested template.
type nodeArgs struct {
	Node   *Node
	Status map[*Node]string
}

type planView struct {
	Roadmap []*Node
	Epics   []*Node
	Loose   []*Node
	Closed  []*Node
	Status  map[*Node]string
}

func (s *Server) plan(w http.ResponseWriter, r *http.Request) {
	snap := s.snapshot()
	p := s.newPage(snap, r, "piano", "Piano e roadmap")
	p.Projects = projects(snap, s.now())
	plan := buildPlan(snap.Items)
	keep := func(list []*Node) []*Node {
		if p.Project == "" {
			return list
		}
		var out []*Node
		for _, n := range list {
			match := false
			n.walk(map[*Node]bool{}, func(c *Node) { match = match || c.Repo == p.Project })
			if match {
				out = append(out, n)
			}
		}
		return out
	}
	view := planView{Roadmap: keep(plan.Roadmap), Epics: keep(plan.Epics), Loose: keep(plan.Loose), Closed: keep(plan.Closed), Status: map[*Node]string{}}
	for _, n := range append(plan.nodes, plan.Closed...) {
		view.Status[n] = statusOf(n.Item, runsOf(snap, n.Item), s.now())
	}
	p.Data = view
	s.render(w, "piano", p)
}

// runsOf returns the runs sharing the item's id, preferring the item's home.
func runsOf(snap *Snapshot, it Item) []Run {
	local := map[string]bool{}
	for _, other := range snap.Items {
		if other.ID == it.ID {
			local[other.Home] = true
		}
	}
	var out []Run
	for _, r := range snap.Runs {
		if r.ID == it.ID && (r.Home == it.Home || !local[r.Home]) {
			out = append(out, r)
		}
	}
	return out
}

// statusOf is the one-word state of an item, matching its board column.
func statusOf(it Item, runs []Run, now time.Time) string {
	if it.State == "done" {
		return "chiuso"
	}
	switch column(Item{State: it.State, Held: it.Held, HoldKind: it.HoldKind, BlockedBy: it.BlockedBy}, runs, now.Format(time.DateOnly)) {
	case colActive:
		return "in corso"
	case colWaiting:
		return "in attesa"
	case colReview:
		return "in revisione"
	case colBlocked:
		return "bloccato"
	}
	return "pronto"
}

type section struct{ Title, Text string }

var heading = regexp.MustCompile(`^#{1,6}[ \t]+(.+)$`)

func sections(body string) []section {
	var out []section
	cur := section{Title: "Descrizione"}
	flush := func() {
		if cur.Text = strings.Trim(cur.Text, "\n"); strings.TrimSpace(cur.Text) != "" {
			out = append(out, cur)
		}
	}
	for _, line := range strings.Split(body, "\n") {
		if m := heading.FindStringSubmatch(line); m != nil {
			flush()
			cur = section{Title: m[1]}
			continue
		}
		cur.Text += line + "\n"
	}
	flush()
	return out
}

type taskView struct {
	Item     Item
	Keys     Keys
	Status   string
	Sections []section
	Parents  []*Node
	Children []*Node
	Blocks   []Item
	Runs     []Run
	Risk     string
	Progress string
}

func (s *Server) task(w http.ResponseWriter, r *http.Request) {
	snap := s.snapshot()
	home, id := r.PathValue("home"), r.PathValue("id")
	var found *Item
	for i := range snap.Items {
		if snap.Items[i].Home == home && snap.Items[i].ID == id {
			found = &snap.Items[i]
			break
		}
	}
	if found == nil {
		http.Error(w, "task non trovato", http.StatusNotFound)
		return
	}
	it := *found
	p := s.newPage(snap, r, "", it.ID)
	full, err := s.loader.FullItem(r.Context(), snap, it)
	if err != nil {
		log.Printf("show %s: %v", id, err)
		p.Warnings = append(append([]string(nil), p.Warnings...), "testo completo non letto, quello mostrato può essere troncato")
	} else {
		it = full
	}
	keys, body := parseKeys(it.Body)
	v := taskView{Item: it, Keys: keys, Sections: sections(body), Runs: runsOf(snap, it)}
	v.Status = statusOf(it, v.Runs, s.now())

	plan := buildPlan(snap.Items)
	byID := map[string][]*Node{}
	for _, n := range plan.nodes {
		byID[n.ID] = append(byID[n.ID], n)
	}
	seen := map[string]bool{it.ID: true}
	for parent, from := keys.Parent, home; parent != "" && !seen[parent]; {
		seen[parent] = true
		n := findNode(byID, parent, from)
		if n == nil {
			break
		}
		v.Parents = append([]*Node{n}, v.Parents...)
		parent, from = n.Keys.Parent, n.Home
	}
	for _, n := range plan.nodes {
		if n.ID == it.ID && n.Home == it.Home {
			v.Children, v.Risk = n.Children, n.Risk(s.now())
			if done, total := n.Progress(); n.Level() != "task" {
				v.Progress = fmt.Sprintf("%d/%d task chiusi", done, total)
			}
		}
	}
	for _, other := range snap.Items {
		for _, b := range other.BlockedBy {
			if b == it.ID && other.Home == it.Home {
				v.Blocks = append(v.Blocks, other)
			}
		}
	}
	p.Data = v
	s.render(w, "task", p)
}

// webURL returns u only when it is an http(s) address.
func webURL(u string) string {
	parsed, err := url.Parse(u)
	if err != nil || parsed.Host == "" || parsed.Scheme != "http" && parsed.Scheme != "https" {
		return ""
	}
	return u
}

// ciURL is the checks page of a merge or pull request.
func ciURL(u string) string {
	switch {
	case webURL(u) == "":
		return ""
	case strings.Contains(u, "/-/merge_requests/"):
		return u + "/pipelines"
	case strings.Contains(u, "/pull/"):
		return u + "/checks"
	}
	return ""
}

var changeNumber = regexp.MustCompile(`/(merge_requests|pull|pulls)/(\d+)`)

func mrLabel(u string) string {
	m := changeNumber.FindStringSubmatch(u)
	switch {
	case m == nil:
		return "MR/PR"
	case m[1] == "merge_requests":
		return "MR !" + m[2]
	}
	return "PR #" + m[2]
}

func (s *Server) funcs() template.FuncMap {
	return template.FuncMap{
		"href": func(home, id string) string {
			return "/task/" + url.PathEscape(home) + "/" + url.PathEscape(id)
		},
		"webURL":  webURL,
		"ciURL":   ciURL,
		"mrLabel": mrLabel,
		"filter": func(path, project string) string {
			if project == "" {
				return path
			}
			return path + "?progetto=" + url.QueryEscape(project)
		},
		"expand": func(project, column string) string {
			q := url.Values{"tutte": {column}}
			if project != "" {
				q.Set("progetto", project)
			}
			return "/board?" + q.Encode()
		},
		"clock": func(t time.Time) string { return t.Format("02/01 15:04:05") },
		"day":   func(t time.Time) string { return t.Format("02/01") },
		"date":  func(t time.Time) string { return t.Format("02/01/2006") },
		"since": func(t time.Time) string {
			if t.IsZero() {
				return ""
			}
			d := s.now().Sub(t)
			switch {
			case d < time.Hour:
				return fmt.Sprintf("%d min", max(0, int(d.Minutes())))
			case d < 48*time.Hour:
				return fmt.Sprintf("%d h %02d", int(d.Hours()), int(d.Minutes())%60)
			}
			return fmt.Sprintf("%d giorni", int(d.Hours()/24))
		},
		"away": func(target time.Time) string {
			switch d := daysLeft(target, s.now()); {
			case d == 0:
				return "oggi"
			case d == 1:
				return "domani"
			case d == -1:
				return "ieri"
			case d < 0:
				return fmt.Sprintf("%d giorni fa", -d)
			default:
				return fmt.Sprintf("tra %d giorni", d)
			}
		},
		"risk": func(n *Node) string { return n.Risk(s.now()) },
		"percent": func(n *Node) int {
			done, total := n.Progress()
			if total == 0 {
				return 0
			}
			return done * 100 / total
		},
		"fraction": func(n *Node) string {
			done, total := n.Progress()
			return fmt.Sprintf("%d/%d", done, total)
		},
		"join": func(v []string) string { return strings.Join(v, ", ") },
		"runLabel": func(state string) string {
			if l, ok := map[string]string{"working": "in corso", "parked": "attende risposta", "done": "finita",
				"blocked": "bloccata", "paused": "in pausa", "failed": "fallita"}[state]; ok {
				return l
			}
			return "stato ignoto"
		},
		"tone": func(word string) string {
			switch word {
			case "done", "chiuso":
				return "ok"
			case "working", "in corso", "in revisione":
				return "wip"
			case "parked", "paused", "in attesa":
				return "att"
			case "blocked", "failed", "bloccato", "0", "P0":
				return "ko"
			}
			return ""
		},
		"priority": func(p string) string {
			if p == "" || strings.HasPrefix(p, "P") {
				return p
			}
			return "P" + p
		},
		"args": func(n *Node, status map[*Node]string) nodeArgs { return nodeArgs{n, status} },
	}
}
