package main

// Server-rendered pages. Every route but writePaths (edit.go) is a read.

import (
	"bytes"
	"context"
	"embed"
	"fmt"
	"html/template"
	"io/fs"
	"log"
	"maps"
	"net"
	"net/http"
	"net/url"
	"path"
	"regexp"
	"slices"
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
	Decisions(ctx context.Context, homes []Home) ([]Decision, []string)
	Pipeline(ctx context.Context, home Home, task string) (*Pipeline, error)
	Answer(ctx context.Context, snap *Snapshot, card Ask, text string) (delivered bool, err error)
	WritePlan(ctx context.Context, snap *Snapshot, c Change) (id string, notified, err error)
	Verify(ctx context.Context, snap *Snapshot, v Verification, at time.Time) error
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

	// Open decisions are read apart from the snapshot: they can take minutes
	// the first time. All guarded by mu.
	decisions    []Decision
	foldWarnings []string
	foldedFrom   time.Time // start of the read that gave decisions
	foldedAt     time.Time // its end; zero asks for a new read
	folding      bool

	token string // CSRF token of every form
	sent  map[string]*Sending
	sends sync.WaitGroup

	edited   []Edited             // plan changes firstmate was not told of, newest first
	requests map[string]string    // plan forms saved or being saved, to where they went
	verified map[string]time.Time // verification requests sent, by Verification.key
}

// NewServer accepts requests addressed to one of hosts or to a *.ts.net name.
func NewServer(loader Loader, hosts []string) (*Server, error) {
	token, err := newToken()
	if err != nil {
		return nil, err
	}
	s := &Server{loader: loader, hosts: map[string]bool{}, now: time.Now, pages: map[string]*template.Template{}, token: token, sent: map[string]*Sending{}, requests: map[string]string{}, verified: map[string]time.Time{}}
	for _, h := range hosts {
		s.hosts[strings.ToLower(h)] = true
	}
	for _, page := range []string{"serve-te", "board", "piano", "task", "edit"} {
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
	mux.Handle("GET /{$}", http.RedirectHandler("/serve-te", http.StatusFound))
	mux.HandleFunc("GET /serve-te", s.serveTe)
	mux.HandleFunc("POST "+answerPath, s.answer)
	mux.HandleFunc("GET /board", s.board)
	mux.HandleFunc("GET /piano", s.plan)
	mux.HandleFunc("GET /task/{home}/{id}", s.task)
	mux.HandleFunc("GET "+newPath, s.newItem)
	mux.HandleFunc("GET /task/{home}/{id}/modifica", s.editItem)
	mux.HandleFunc("POST "+savePath, s.save)
	mux.HandleFunc("POST "+closePath, s.closeItem)
	mux.HandleFunc("POST "+verifyPath, s.verify)
	return s.guard(mux)
}

// guard refuses every write but writePaths, and foreign Host names, so
// a web page elsewhere cannot rebind its own name to this address and read it.
func (s *Server) guard(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		allow := "GET, HEAD"
		if writePaths[r.URL.Path] {
			allow = "POST"
		}
		if !slices.Contains(strings.Split(allow, ", "), r.Method) {
			w.Header().Set("Allow", allow)
			http.Error(w, "metodo non ammesso", http.StatusMethodNotAllowed)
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
		h.Set("Content-Security-Policy", "default-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")
		h.Set("Cache-Control", "no-store")
		// Not no-referrer: that makes a form post send "Origin: null".
		h.Set("Referrer-Policy", "same-origin")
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
				go s.refresh(false)
			}
			s.mu.Unlock()
			return snap
		}
	}
	s.mu.Unlock()
	return s.refresh(false)
}

// refresh reads the data again unless a fresh snapshot exists; force always
// reads, after any read already running, for checks that must see the present.
func (s *Server) refresh(force bool) *Snapshot {
	s.load.Lock()
	defer s.load.Unlock()
	s.mu.Lock()
	if !force && s.snap != nil && s.now().Sub(s.readAt) < freshFor {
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

// foldedDecisions returns the last read of the open decisions at once and
// starts a new one in the background when that read is no longer fresh.
func (s *Server) foldedDecisions(homes []Home) ([]Decision, []string, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.folding && (s.foldedAt.IsZero() || s.now().Sub(s.foldedAt) >= freshFor) {
		s.folding = true
		go s.refold(homes)
	}
	return s.decisions, s.foldWarnings, !s.foldedFrom.IsZero()
}

func (s *Server) refold(homes []Home) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*foldTimeout)
	defer cancel()
	start, wall := s.now(), time.Now()
	decisions, warnings := s.loader.Decisions(ctx, homes)
	log.Printf("%d open decisions read in %s, %d warnings", len(decisions), time.Since(wall).Round(100*time.Millisecond), len(warnings))
	s.mu.Lock()
	defer s.mu.Unlock()
	s.decisions, s.foldWarnings, s.foldedFrom, s.foldedAt, s.folding = decisions, warnings, start, s.now(), false
}

func (s *Server) queue(snap *Snapshot) Queue {
	decisions, _, _ := s.foldedDecisions(snap.Homes)
	return buildQueue(snap, decisions, s.now())
}

type queueView struct {
	Groups  []queueGroup
	Total   int
	Urgent  int
	Codes   []Ask // the cards with a code, in page order, for the row of codes
	Pending bool  // the status logs have not been read yet
	Done    []Sending
	Sending map[string]Sending
	Token   string
}

type queueGroup struct {
	ID, Title string
	Folded    bool
	Cards     []Ask
}

// groups splits the queue as the approved mockup does: urgent calls first,
// then the captain's decisions, then what workers relayed from their status
// logs, folded, and last the calls deferred to a date.
func groups(q Queue) []queueGroup {
	var urgent, decisions, workers []Ask
	for _, c := range slices.Concat(q.Recent, q.Old) {
		switch {
		case c.Urgent():
			urgent = append(urgent, c)
		case c.Captain():
			decisions = append(decisions, c)
		default:
			workers = append(workers, c)
		}
	}
	return []queueGroup{
		{"urgenti", "Urgenti", false, urgent},
		{"decisioni", "Decisioni", false, decisions},
		{"lavori", "Blocchi e richieste dei lavori", true, workers},
		{"rimandate", "Rimandate a una data", true, q.Deferred},
	}
}

func (s *Server) serveTe(w http.ResponseWriter, r *http.Request) {
	snap := s.snapshot()
	p := basePage(snap, r, "serve-te", "Serve te")
	decisions, warnings, ready := s.foldedDecisions(snap.Homes)
	p.Warnings = slices.Concat(p.Warnings, warnings)
	q := buildQueue(snap, decisions, s.now())
	seen := map[string]bool{}
	for _, c := range q.all() {
		if c.Project != "" {
			seen[c.Project] = true
		}
	}
	p.Projects = slices.Sorted(maps.Keys(seen))
	q, done, sending := s.outcomes(q, snap.Taken)
	p.count(q)
	if p.Project != "" {
		other := func(c Ask) bool { return c.Project != p.Project }
		q.Recent, q.Old, q.Deferred = slices.DeleteFunc(q.Recent, other), slices.DeleteFunc(q.Old, other), slices.DeleteFunc(q.Deferred, other)
	}
	v := queueView{Total: q.Total(), Pending: !ready, Done: done, Sending: sending, Token: s.token, Groups: groups(q)}
	for _, g := range v.Groups[:2] {
		for _, c := range g.Cards {
			if c.Urgent() {
				v.Urgent++
			}
			if c.Code != "" {
				v.Codes = append(v.Codes, c)
			}
		}
	}
	p.Data = v
	s.render(w, "serve-te", p)
}

type page struct {
	Title, Nav, Self string
	Static           bool // no periodic refresh: a form is open
	Taken            time.Time
	Warnings         []string
	Remote           []Home
	Waiting          int // open cards of Serve te, for its tab
	Urgent           bool
	Projects         []string
	Project          string
	Data             any
}

func (s *Server) newPage(snap *Snapshot, r *http.Request, nav, title string) page {
	p := basePage(snap, r, nav, title)
	q, _, _ := s.outcomes(s.queue(snap), snap.Taken)
	p.count(q)
	return p
}

// count fills the Serve te tab from the open queue.
func (p *page) count(q Queue) {
	p.Waiting = q.Total()
	p.Urgent = slices.ContainsFunc(q.all(), Ask.Urgent)
}

func basePage(snap *Snapshot, r *http.Request, nav, title string) page {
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
	b := buildBoard(snap, p.Project, r.URL.Query().Get("tutte"), s.now())
	markRisk(&b, snap.Items, p.Project, s.now())
	p.Data = b
	s.render(w, "board", p)
}

// nodeArgs passes a node and the status table to a nested template.
type nodeArgs struct {
	Node   *Node
	Status map[*Node]string
}

type planView struct {
	Edited  []Edited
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
	view := planView{Edited: s.editedList(), Roadmap: keep(plan.Roadmap), Epics: keep(plan.Epics), Loose: keep(plan.Loose), Closed: keep(plan.Closed), Status: map[*Node]string{}}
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
		if unreadable(runs) {
			return "in corso · stato non leggibile"
		}
		return "in corso"
	case colWaiting:
		return "in attesa"
	case colReview:
		return "in revisione"
	case colBlocked:
		return "bloccato"
	case colToClose:
		return "da chiudere"
	}
	return "pronto"
}

// jiraBlock is the block bin/fm-jira-backlog.sh keeps at the end of a body:
// a header line, the description quoted line by line, and a closing line.
type jiraBlock struct {
	Key, Type, Status, URL string
	Text                   template.HTML
}

var (
	jiraStart = regexp.MustCompile(`^jira-sync: ([A-Z][A-Z0-9]*-[0-9]+) · (.*)$`)
	jiraQuote = regexp.MustCompile(`^> ?`)
)

// description renders a body without its key lines: the notes, and apart
// the Jira description, unquoted, when the body carries a Jira block.
func description(body string) (template.HTML, *jiraBlock) {
	lines := strings.Split(body, "\n")
	if i, end, ok := jiraSpan(lines); ok {
		m := jiraStart.FindStringSubmatch(lines[i])
		j := &jiraBlock{Key: m[1]}
		fields := strings.Split(m[2], " · ")
		for k, f := range fields {
			switch {
			case webURL(f) != "":
				j.URL = f
			case k == 0:
				j.Type = f
			case k == 1:
				j.Status = f
			}
		}
		quoted := make([]string, 0, end-i-1)
		for _, l := range lines[i+1 : end] {
			quoted = append(quoted, jiraQuote.ReplaceAllString(l, ""))
		}
		j.Text = markdown(strings.Join(quoted, "\n"))
		notes := strings.TrimSpace(strings.Join(slices.Concat(lines[:i], lines[end+1:]), "\n"))
		return markdown(notes), j
	}
	return markdown(strings.TrimSpace(body)), nil
}

// jiraSpan finds the first Jira block in lines, from its header through its
// closing line; ok is false when there is none or it is not closed.
func jiraSpan(lines []string) (start, end int, ok bool) {
	for i, line := range lines {
		if m := jiraStart.FindStringSubmatch(line); m != nil {
			end := slices.Index(lines[i+1:], "jira-sync: fine "+m[1])
			return i, end + i + 1, end >= 0
		}
	}
	return 0, 0, false
}

type taskView struct {
	Item     Item
	Keys     Keys
	Status   string
	Notes    template.HTML
	Jira     *jiraBlock
	Parents  []*Node
	Children []*Node
	Blocks   []Item
	Runs     []Run
	Risk     string
	Progress string

	Pipelines    []*Pipeline
	PipelineErrs []string

	Token    string
	Verified map[string]string // when the last verification request went, by run home ("" for the task)
	Editable bool              // the edit form is offered
	Edit     *editView         // the in-place forms; nil when the full text was not read
	NoClose  string            // why it cannot be closed from here; "" means it can
	Edited   []Edited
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
	keys, _ := parseKeys(it.keyBody())
	_, body := parseKeys(it.Body)
	v := taskView{Item: it, Keys: keys, Runs: runsOf(snap, it)}
	v.Notes, v.Jira = description(body)
	v.Status = statusOf(it, v.Runs, s.now())
	v.Token = s.token
	v.Verified = map[string]string{}
	for _, home := range append([]string{""}, homesOf(v.Runs)...) {
		if at := s.verifiedAt(Verification{Home: it.Home, ID: it.ID, RunHome: home}); !at.IsZero() {
			v.Verified[home] = at.Format("02/01 15:04")
		}
	}
	if _, err := editable(snap, it.Home, it.ID); err == nil {
		v.Editable = true
		if !it.Cut {
			e := s.editForm(snap, editView{Level: levelOf(it), Home: it.Home, ID: it.ID, Title: it.Title, Repo: it.Repo,
				Priority: it.Priority, Text: splitBody(it.Body), Version: version(it),
				FixedRepo: it.Repo != "", FixedPrio: it.Priority != ""})
			v.Edit = &e
		}
		if err := closable(it, v.Runs); err != nil {
			v.NoClose = err.Error()
		}
	}
	for _, e := range s.editedList() {
		if e.Home == it.Home && e.ID == it.ID {
			v.Edited = append(v.Edited, e)
		}
	}
	for _, run := range v.Runs {
		for _, h := range snap.Homes {
			if h.Name != run.Home || h.Remote != "" {
				continue
			}
			pipeline, err := s.loader.Pipeline(r.Context(), h, run.ID)
			if err != nil {
				log.Printf("pipeline %s: %v", run.ID, err)
				v.PipelineErrs = append(v.PipelineErrs, "stato della verifica non letto: "+err.Error())
			} else if pipeline != nil {
				v.Pipelines = append(v.Pipelines, pipeline)
			}
		}
	}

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

// fieldArgs passes the task page and the fields of one in-place form.
type fieldArgs struct {
	View   taskView
	Fields string
}

// verifyArgs passes the task page and one run home to the verify form.
type verifyArgs struct {
	View    taskView
	RunHome string
}

func homesOf(runs []Run) []string {
	out := make([]string, len(runs))
	for i, r := range runs {
		out[i] = r.Home
	}
	return out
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

// linkLabel names a link as the mockup does: "MR !412", "PR #87", a ticket
// key, or the page's host and last path part.
func linkLabel(u string) string {
	if changeNumber.MatchString(u) {
		return mrLabel(u)
	}
	if k := ticket(u); k != "" {
		return k
	}
	p, err := url.Parse(u)
	if err != nil {
		return u
	}
	last := path.Base(strings.TrimRight(p.Path, "/"))
	if last == "." || last == "/" {
		return p.Host
	}
	return p.Host + " · " + excerpt(last, 40)
}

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

// cardArgs passes a card and what its form needs to a nested template.
type cardArgs struct {
	Card    Ask
	Token   string
	Running bool
}

func (s *Server) funcs() template.FuncMap {
	return template.FuncMap{
		"href": func(home, id string) string {
			return "/task/" + url.PathEscape(home) + "/" + url.PathEscape(id)
		},
		"webURL":    webURL,
		"prose":     prose,
		"card":      func(c Ask, v queueView) cardArgs { return cardArgs{c, v.Token, v.Sending[c.ID].Running} },
		"ciURL":     ciURL,
		"mrLabel":   mrLabel,
		"linkLabel": linkLabel,
		"category": func(c Ask) string {
			switch {
			case c.Verb == "blocked":
				return "Blocco"
			case c.Captain():
				return "Decisione"
			}
			return "Richiesta"
		},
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
		"clock":  func(t time.Time) string { return t.Format("02/01 15:04:05") },
		"minute": func(t time.Time) string { return t.Format("02/01 15:04") },
		"day":    func(t time.Time) string { return t.Format("02/01") },
		"date":   func(t time.Time) string { return t.Format("02/01/2006") },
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
		"duration": func(d time.Duration) string {
			if d <= 0 {
				return ""
			}
			return d.Round(time.Second).String()
		},
		"stepLabel": func(state string) string {
			if l, ok := map[string]string{"completed": "fatto", "running": "in corso", "pending": "da fare", "skipped": "saltato",
				"failed": "fallito", "awaiting_approval": "attende risposta", "fix_review": "attende risposta", "fixing": "in correzione",
				"cancelled": "annullato", "passed": "superata", "checks-passed": "controlli superati"}[state]; ok {
				return l
			}
			return state
		},
		"stepTone": func(state string) string {
			switch state {
			case "completed", "passed", "checks-passed":
				return "ok"
			case "running", "fixing":
				return "wip"
			case "awaiting_approval", "fix_review":
				return "att"
			case "failed":
				return "ko"
			}
			return ""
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
			case "parked", "paused", "in attesa", "da chiudere", "in corso · stato non leggibile":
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
		"args":       func(n *Node, status map[*Node]string) nodeArgs { return nodeArgs{n, status} },
		"list":       func(v ...string) []string { return v },
		"verifyArgs": func(v taskView, runHome string) verifyArgs { return verifyArgs{v, runHome} },
		"fields":     func(v taskView, campi string) fieldArgs { return fieldArgs{v, campi} },
		"request": func() string {
			t, _ := newToken()
			return t
		},
		"without": func(list []string, drop string) string {
			return strings.Join(slices.DeleteFunc(slices.Clone(list), func(l string) bool { return l == drop }), ", ")
		},
		"node": func(it Item) *Node { return &Node{Item: it} },
		"dict": func(kv ...string) map[string]string {
			m := map[string]string{}
			for i := 0; i+1 < len(kv); i += 2 {
				m[kv[i]] = kv[i+1]
			}
			return m
		},
		"hasParent": func(list []*Node, id string) bool {
			return slices.ContainsFunc(list, func(n *Node) bool { return n.ID == id })
		},
		"newUnder": func(level string, n *Node) string {
			q := url.Values{"livello": {level}, "sotto": {n.Home + "/" + n.ID}}
			return newPath + "?" + q.Encode()
		},
	}
}
