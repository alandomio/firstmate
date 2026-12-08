package main

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

var testNow = time.Date(2026, 12, 5, 10, 0, 0, 0, time.Local)

func fixtureSnapshot(now time.Time) *Snapshot {
	item := func(id, state, kind, body string) Item {
		return Item{Home: MainHome, ID: id, State: state, Kind: kind, Repo: "demo", Title: "Titolo " + id, Body: body}
	}
	blocked := item("SW-4", "queued", "task", "parent: SW-2")
	blocked.BlockedBy = []string{"SW-3"}
	held := item("SW-5", "queued", "task", "parent: SW-2")
	held.Held, held.HoldKind, held.HoldReason = true, "captain", "serve una risposta"
	closed := item("SW-8", "done", "task", "parent: SW-2")
	closed.Closed = now.Format(time.DateOnly)
	old := item("SW-9", "done", "ship", "")
	old.Closed = "2026-11-01"
	finished := item("SW-11", "done", "epic", "")
	finished.Closed = "2026-11-20"
	return &Snapshot{
		Taken: now,
		Homes: []Home{{Name: MainHome}, {Name: "far", Remote: "box"}},
		Items: []Item{
			item("SW-1", "queued", "epic", "target: 2026-12-10\ncommitment: riunione di esempio"),
			item("SW-2", "queued", "story", "parent: SW-1"),
			item("SW-3", "in_flight", "ship", "parent: SW-2\ntickets: T-1, T-2\n\n## Criteri\n<script>alert(1)</script>"),
			blocked, held,
			item("SW-6", "in_flight", "ship", ""),
			item("SW-7", "queued", "ship", ""),
			closed, old,
			item("SW-10", "queued", "task", "parent: SW-404"),
			finished, item("SW-12", "done", "task", "parent: SW-11"),
			item("SW-13", "in_flight", "ship", ""), item("SW-14", "in_flight", "ship", ""),
		},
		Runs: []Run{
			{Home: MainHome, ID: "SW-3", State: "working", Kind: "ship", Harness: "claude", Model: "sonnet", Note: "working: prove in corso"},
			{Home: MainHome, ID: "SW-6", State: "done", PR: "https://gitlab.com/example/demo/-/merge_requests/12"},
			{Home: MainHome, ID: "pulizia", State: "working", Project: "demo", Note: "working: pulizia"},
			{Home: MainHome, ID: "SW-2", State: "working", Note: "working: storia"},
			{Home: MainHome, ID: "SW-14", State: "unknown", Detail: "backend target gone"},
		},
	}
}

type fixedLoader struct{ snap *Snapshot }

func (f fixedLoader) Load(context.Context) *Snapshot { return f.snap }
func (f fixedLoader) FullItem(_ context.Context, _ *Snapshot, it Item) (Item, error) {
	return it, nil
}

func request(t *testing.T, method, path, host string) *httptest.ResponseRecorder {
	t.Helper()
	s, err := NewServer(fixedLoader{fixtureSnapshot(testNow)}, []string{"100.64.0.1"})
	if err != nil {
		t.Fatal(err)
	}
	s.now = func() time.Time { return testNow }
	r := httptest.NewRequest(method, path, nil)
	r.Host = host
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, r)
	return w
}

func getPage(t *testing.T, path string, want ...string) string {
	t.Helper()
	w := request(t, http.MethodGet, path, "100.64.0.1:8787")
	body := w.Body.String()
	if w.Code != http.StatusOK {
		t.Fatalf("%s: %d %s", path, w.Code, body)
	}
	for _, s := range want {
		if !strings.Contains(body, s) {
			t.Errorf("%s: missing %q", path, s)
		}
	}
	return body
}

func TestBoardPage(t *testing.T) {
	body := getPage(t, "/board",
		"Serve te", "Pronti · 2", "In corso · 2", "In attesa di risposta · 1", "In revisione · 1", "Bloccati · 1", "Da chiudere · 1", "Chiusi oggi · 1",
		`href="/task/principale/SW-3"`, "prove in corso",
		`href="https://gitlab.com/example/demo/-/merge_requests/12"`, "MR !12",
		`href="https://gitlab.com/example/demo/-/merge_requests/12/pipelines"`,
		"Esecuzioni senza task nel piano", "pulizia", "non ancora raggiungibile",
		"task non sul board", `href="/task/principale/SW-2"`, "working: storia")
	if strings.Contains(body, "SW-9") {
		t.Error("a task closed on an earlier day is on the board")
	}
	if strings.Contains(body, "<form") {
		t.Error("a read-only page has a form")
	}
	for _, want := range []string{`data-scheda="/task/principale/SW-3"`, `<dialog id="modale"`} {
		if !strings.Contains(body, want) {
			t.Errorf("board lacks %q: a card must open in the dialog", want)
		}
	}
	active := body[strings.Index(body, `id="col-corso"`):strings.Index(body, `id="col-attesa"`)]
	card := active[strings.Index(active, `data-scheda="/task/principale/SW-14"`):]
	if !strings.Contains(card[:strings.Index(card, "</article>")], "stato non leggibile") {
		t.Error("an in-flight item with an unreadable run must sit in In corso marked stato non leggibile")
	}
	if task := getPage(t, "/task/principale/SW-3", `class="scheda"`); strings.Contains(task, `<dialog`) {
		t.Error("the dialog belongs to the board only")
	}
	if body := getPage(t, "/board?progetto=altro", "Pronti · 0"); strings.Contains(body, "/task/") {
		t.Error("the project filter kept another project's card")
	}
}

func TestPlanPage(t *testing.T) {
	body := getPage(t, "/piano",
		"Roadmap", "10/12", "tra 5 giorni", "a rischio", "3 task aperti, 5 giorni alla data", "riunione di esempio",
		"Titolo SW-1", "Titolo SW-2", "Titolo SW-4", "dipende da SW-3", `value="25"`, "1/4", "Fuori da un", "Titolo SW-10", "non ancora raggiungibile")
	if strings.Index(body, "Roadmap") > strings.Index(body, "Epic →") {
		t.Error("the roadmap must sit at the top")
	}
	closed := body[strings.Index(body, "Chiusi · 2"):]
	for _, id := range []string{"SW-9", "SW-11", "SW-12"} {
		if !strings.Contains(closed, `href="/task/principale/`+id+`"`) {
			t.Errorf("closed %s is not in the closed section of the plan", id)
		}
	}
}

func TestTaskPage(t *testing.T) {
	body := getPage(t, "/task/principale/SW-3",
		"SW-3 · Titolo SW-3", "Criteri", "T-1, T-2", "SW-2", "Titolo SW-1", "claude sonnet", "Blocca", "/task/principale/SW-4",
		`action="/verifica"`, `name="esecuzione" value="principale"`, "Chiedi una verifica di questa esecuzione",
		"&lt;script&gt;")
	if strings.Contains(body, "<script>alert") {
		t.Error("a backlog body reached the page unescaped")
	}
	getPage(t, "/task/principale/SW-5", "serve una risposta", "in attesa")
	getPage(t, "/task/principale/SW-14", "in corso · stato non leggibile")
	getPage(t, "/task/principale/SW-1", "1/4 task chiusi", "Data a rischio")
	if w := request(t, http.MethodGet, "/task/principale/nope", "100.64.0.1"); w.Code != http.StatusNotFound {
		t.Errorf("unknown task = %d", w.Code)
	}
}

func TestStaticAssetsAreServedLocally(t *testing.T) {
	body := getPage(t, "/board")
	for _, asset := range []string{"/static/app.css", "/static/app.js", "/static/htmx-2.0.11.min.js", "/static/icon.svg"} {
		if !strings.Contains(body, asset) {
			t.Errorf("page does not use %s", asset)
		}
		getPage(t, asset)
	}
}

func TestOnlyReadsFromExpectedHosts(t *testing.T) {
	for _, method := range []string{http.MethodPost, http.MethodPut, http.MethodDelete, http.MethodPatch} {
		if w := request(t, method, "/board", "100.64.0.1"); w.Code != http.StatusMethodNotAllowed {
			t.Errorf("%s = %d", method, w.Code)
		}
	}
	for host, want := range map[string]int{"evil.example": 403, "localhost:8787": 403, "box.tail1234.ts.net:8787": 200} {
		if w := request(t, http.MethodGet, "/board", host); w.Code != want {
			t.Errorf("host %s = %d, want %d", host, w.Code, want)
		}
	}
}

type countingLoader struct {
	fixedLoader
	loads *atomic.Int32
}

func (c countingLoader) Load(context.Context) *Snapshot {
	c.loads.Add(1)
	return &Snapshot{Taken: testNow}
}

func TestSnapshotIsReusedWhileFresh(t *testing.T) {
	var loads atomic.Int32
	s, err := NewServer(countingLoader{loads: &loads}, nil)
	if err != nil {
		t.Fatal(err)
	}
	now := testNow
	s.now = func() time.Time { return now }
	s.snapshot()
	now = now.Add(freshFor - time.Second)
	s.snapshot()
	if got := loads.Load(); got != 1 {
		t.Errorf("loads while fresh = %d", got)
	}
	now = now.Add(usableFor)
	s.snapshot()
	if got := loads.Load(); got != 2 {
		t.Errorf("a snapshot too old to serve must be reread first, loads = %d", got)
	}
}

func TestChangeLinks(t *testing.T) {
	if got := ciURL("https://github.com/o/r/pull/3"); got != "https://github.com/o/r/pull/3/checks" || mrLabel("https://github.com/o/r/pull/3") != "PR #3" {
		t.Errorf("github = %q", got)
	}
	for _, bad := range []string{"javascript:alert(1)", "data/report.md", ""} {
		if webURL(bad) != "" || ciURL(bad) != "" {
			t.Errorf("%q must not become a link", bad)
		}
	}
}

func (f fixedLoader) Decisions(context.Context, []Home) ([]Decision, []string) { return nil, nil }
func (f fixedLoader) Pipeline(context.Context, Home, string) (*Pipeline, error) {
	return nil, nil
}
func (f fixedLoader) Answer(context.Context, *Snapshot, Ask, string) (bool, error) {
	return true, nil
}
func (f fixedLoader) Verify(context.Context, *Snapshot, Verification, time.Time) error { return nil }
func (f fixedLoader) WritePlan(context.Context, *Snapshot, Change) (string, error, error) {
	return "", nil, errors.New("not in this test")
}
