package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type editLoader struct {
	fixedLoader
	source *Source
}

func (e editLoader) WritePlan(ctx context.Context, snap *Snapshot, c Change) (string, error, error) {
	return e.source.WritePlan(ctx, snap, c)
}

type editFixture struct {
	server              *Server
	root, log, main, mt string
}

// newEditFixture serves a plan whose writes reach stub guarded commands.
func newEditFixture(t *testing.T) editFixture {
	t.Helper()
	root, log := guardedStubs(t)
	write(t, root, "bin/fm-tasks-axi.sh", `#!/bin/sh
{
  printf 'CMD %s home=%s' "${0##*/}" "$FM_HOME"
  printf ' [%s]' "$@"
  printf '\n'
  prev=
  for a in "$@"; do
    [ "$prev" = --body-file ] && { printf 'BODY<'; cat "$a"; printf '>\n'; }
    prev=$a
  done
} >> '`+log+`'
if [ -e '`+root+`/fail-fm-tasks-axi.sh' ]; then echo 'refused by tasks-axi' >&2; exit 2; fi
[ "$1" = add ] && printf '{"ok":true,"action":"add","task":{"id":"nuovo-ab","title":"x"}}\n'
exit 0
`)
	main, mate := t.TempDir(), t.TempDir()
	item := func(home, id, state, kind, body string) Item {
		return Item{Home: home, ID: id, State: state, Kind: kind, Repo: "demo", Title: "Titolo " + id, Body: body, Priority: "2"}
	}
	held := item(MainHome, "H-1", "queued", "task", "parent: S-1")
	held.Held, held.HoldKind = true, "captain"
	snap := &Snapshot{Taken: testNow,
		Homes: []Home{{Name: MainHome, Path: main}, {Name: "mate", Path: mate}, {Name: "far", Remote: "box"}},
		Items: []Item{
			item(MainHome, "E-1", "queued", "epic", "Contesto.\ntarget: 2026-12-01\ncommitment: riunione"),
			item(MainHome, "S-1", "queued", "story", "parent: E-1\ntarget: 2026-12-08"),
			item(MainHome, "T-1", "queued", "task", "parent: S-1"),
			item(MainHome, "F-1", "in_flight", "ship", "parent: S-1"),
			held,
			item("mate", "M-1", "queued", "epic", ""),
			item(MainHome, "J-1", "queued", "task", "Nota mia.\n\n"+jiraTestBlock),
		},
		Runs: []Run{{Home: MainHome, ID: "T-1", State: "working"}},
	}
	s, err := NewServer(editLoader{fixedLoader{snap}, &Source{Root: root, Home: main}}, []string{"100.64.0.1"})
	if err != nil {
		t.Fatal(err)
	}
	s.now = func() time.Time { return testNow }
	return editFixture{s, root, log, main, mate}
}

func (f editFixture) post(path string, form url.Values, header ...string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(http.MethodPost, path, strings.NewReader(form.Encode()))
	r.Host = "100.64.0.1:8787"
	r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	for i := 0; i+1 < len(header); i += 2 {
		r.Header.Set(header[i], header[i+1])
	}
	w := httptest.NewRecorder()
	f.server.Handler().ServeHTTP(w, r)
	return w
}

func (f editFixture) get(t *testing.T, path string) string {
	t.Helper()
	r := httptest.NewRequest(http.MethodGet, path, nil)
	r.Host = "100.64.0.1"
	w := httptest.NewRecorder()
	f.server.Handler().ServeHTTP(w, r)
	if w.Code != http.StatusOK {
		t.Fatalf("%s: %d %s", path, w.Code, w.Body)
	}
	return w.Body.String()
}

func (f editFixture) calls(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(f.log)
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return string(raw)
}

func (f editFixture) want(t *testing.T, want ...string) {
	t.Helper()
	got := f.calls(t)
	for _, w := range want {
		if !strings.Contains(got, w) {
			t.Errorf("calls lack %q:\n%s", w, got)
		}
	}
}

func (f editFixture) form(kv ...string) url.Values {
	v := url.Values{"csrf": {f.server.token}}
	for i := 0; i+1 < len(kv); i += 2 {
		v.Set(kv[i], kv[i+1])
	}
	return v
}

func TestCreateStoryGoesThroughTasksAxi(t *testing.T) {
	f := newEditFixture(t)
	form := f.form("livello", "story", "casa", MainHome, "richiesta", "r1", "titolo", "Nuova storia", "sotto", "E-1",
		"progetto", "demo", "priorita", "1", "data", "2026-12-20", "impegno", "cliente, riunione del 05/12", "note", "Prima riga.\r\nSeconda.")
	w := f.post(savePath, form, "Origin", "http://100.64.0.1:8787", "Sec-Fetch-Site", "same-origin")
	if w.Code != http.StatusSeeOther || w.Header().Get("Location") != "/task/principale/nuovo-ab" {
		t.Fatalf("code = %d, location %q: %s", w.Code, w.Header().Get("Location"), w.Body)
	}
	f.want(t, "CMD fm-tasks-axi.sh home="+f.main+" [add] [Nuova storia] [--mint] [--kind] [story] [--json] [--repo] [demo] [--priority] [1] [--body-file]",
		"BODY<Prima riga.\nSeconda.\nparent: E-1\ntarget: 2026-12-20\ncommitment: cliente, riunione del 05/12>",
		"CMD fm-inbox.sh home="+f.main+" [note] [--request-id] [dashboard-piano-",
		"Dashboard, piano: il capitano ha creato storia nuovo-ab «Nuova storia» nella casa principale (progetto demo, priorità P1, sotto E-1, data obiettivo 2026-12-20, impegno: cliente, riunione del 05/12), con note.")
	// A second tap on the same form creates nothing more.
	if w := f.post(savePath, form); w.Code != http.StatusSeeOther {
		t.Fatalf("second tap = %d", w.Code)
	}
	if n := strings.Count(f.calls(t), "[add]"); n != 1 {
		t.Errorf("adds = %d", n)
	}
	if body := f.get(t, "/piano"); strings.Contains(body, "il capitano ha creato") {
		t.Error("a change firstmate heard of is still shown on the plan")
	}
}

// tasks-axi refuses `add --body-file` naming an empty file ("--body requires a
// value"), so an epic created with a title alone must not pass one.
func TestCreateWithTitleOnlyPassesNoBody(t *testing.T) {
	f := newEditFixture(t)
	w := f.post(savePath, f.form("livello", "epic", "casa", MainHome, "titolo", "Solo titolo"))
	if w.Code != http.StatusSeeOther {
		t.Fatalf("code = %d: %s", w.Code, w.Body)
	}
	f.want(t, "CMD fm-tasks-axi.sh home="+f.main+" [add] [Solo titolo] [--mint] [--kind] [epic] [--json]\n")
	if strings.Contains(f.calls(t), "--body-file") {
		t.Errorf("an empty body was passed:\n%s", f.calls(t))
	}
}

func TestCreateInSecondmateHome(t *testing.T) {
	f := newEditFixture(t)
	w := f.post(savePath, f.form("livello", "task", "casa", "mate", "titolo", "Lavoro", "sotto", "S-1"))
	if w.Code != http.StatusSeeOther {
		t.Fatalf("code = %d: %s", w.Code, w.Body)
	}
	// The item goes to its own home; firstmate hears of it in the main home.
	f.want(t, "CMD fm-tasks-axi.sh home="+f.mt+" [add] [Lavoro] [--mint] [--kind] [task] [--json] [--body-file]",
		"BODY<parent: S-1>", "CMD fm-inbox.sh home="+f.main)
	if strings.Contains(f.calls(t), "[data]") {
		t.Error("a task carries no target date")
	}
}

func TestEditRewritesOnlyChangedFields(t *testing.T) {
	f := newEditFixture(t)
	page := f.get(t, "/task/principale/E-1/modifica")
	for _, want := range []string{`value="2026-12-01"`, `value="riunione"`, "Contesto.</textarea>", `name="versione"`} {
		if !strings.Contains(page, want) {
			t.Errorf("edit form lacks %q", want)
		}
	}
	if strings.Contains(page, "hx-trigger") {
		t.Error("an open form must not refresh itself")
	}
	it := f.server.snapshot().Items[0]
	form := f.form("casa", MainHome, "id", "E-1", "versione", version(it), "titolo", "Titolo E-1", "progetto", "demo",
		"priorita", "2", "data", "", "impegno", "riunione", "note", "Contesto.")
	if w := f.post(savePath, form); w.Code != http.StatusSeeOther || w.Header().Get("Location") != "/task/principale/E-1" {
		t.Fatalf("code = %d: %s", w.Code, w.Body)
	}
	f.want(t, "CMD fm-tasks-axi.sh home="+f.main+" [update] [E-1] [--body-file]", "BODY<Contesto.\ncommitment: riunione>",
		"il capitano ha modificato epic E-1 «Titolo E-1» nella casa principale: data obiettivo tolto.")
	if c := f.calls(t); strings.Contains(c, "--title") || strings.Contains(c, "--priority") || strings.Contains(c, "--archive-body") {
		t.Errorf("unchanged fields were rewritten:\n%s", c)
	}
}

func TestEditTitleAndPriorityOnly(t *testing.T) {
	f := newEditFixture(t)
	it := f.server.snapshot().Items[2]
	form := f.form("casa", MainHome, "id", "T-1", "versione", version(it), "titolo", "Nuovo titolo", "progetto", "demo",
		"priorita", "0", "sotto", "S-1", "note", "")
	if w := f.post(savePath, form); w.Code != http.StatusSeeOther {
		t.Fatalf("code = %d: %s", w.Code, w.Body)
	}
	f.want(t, "[update] [T-1] [--title] [Nuovo titolo] [--priority] [0]\n")
	if strings.Contains(f.calls(t), "--body-file") {
		t.Error("an unchanged body was rewritten")
	}
}

func TestEditRefusals(t *testing.T) {
	f := newEditFixture(t)
	it := f.server.snapshot().Items[0]
	good := f.form("casa", MainHome, "id", "E-1", "versione", version(it), "titolo", "Altro", "progetto", "demo", "priorita", "2")
	with := func(kv ...string) url.Values {
		v := url.Values{}
		for k, list := range good {
			v[k] = list
		}
		for i := 0; i+1 < len(kv); i += 2 {
			v.Set(kv[i], kv[i+1])
		}
		return v
	}
	for name, tc := range map[string]struct {
		path   string
		form   url.Values
		header []string
		want   int
	}{
		"no token":         {savePath, with("csrf", ""), nil, http.StatusForbidden},
		"wrong token":      {savePath, with("csrf", "nope"), nil, http.StatusForbidden},
		"foreign origin":   {savePath, good, []string{"Origin", "http://evil.example"}, http.StatusForbidden},
		"cross site":       {closePath, f.form("casa", MainHome, "id", "S-1"), []string{"Sec-Fetch-Site", "cross-site"}, http.StatusForbidden},
		"close no token":   {closePath, url.Values{"casa": {MainHome}, "id": {"S-1"}}, nil, http.StatusForbidden},
		"changed item":     {savePath, with("versione", "old"), nil, http.StatusConflict},
		"empty title":      {savePath, with("titolo", " "), nil, http.StatusBadRequest},
		"dash title":       {savePath, with("titolo", "--json"), nil, http.StatusBadRequest},
		"bad date":         {savePath, with("data", "20/12/2026"), nil, http.StatusBadRequest},
		"bad project":      {savePath, with("progetto", "a b"), nil, http.StatusBadRequest},
		"cleared project":  {savePath, with("progetto", ""), nil, http.StatusBadRequest},
		"bad priority":     {savePath, with("priorita", "9"), nil, http.StatusBadRequest},
		"epic parent":      {savePath, with("sotto", "S-1"), nil, http.StatusBadRequest},
		"remote home":      {savePath, with("casa", "far"), nil, http.StatusConflict},
		"unknown item":     {savePath, with("id", "Z-9"), nil, http.StatusConflict},
		"story no parent":  {savePath, f.form("livello", "story", "casa", MainHome, "titolo", "x"), nil, http.StatusBadRequest},
		"task under epic":  {savePath, f.form("livello", "task", "casa", MainHome, "titolo", "x", "sotto", "E-1"), nil, http.StatusBadRequest},
		"new in far home":  {savePath, f.form("livello", "epic", "casa", "far", "titolo", "x"), nil, http.StatusBadRequest},
		"bad level":        {savePath, f.form("livello", "saga", "casa", MainHome, "titolo", "x"), nil, http.StatusBadRequest},
		"close in flight":  {closePath, f.form("casa", MainHome, "id", "F-1"), nil, http.StatusConflict},
		"close held":       {closePath, f.form("casa", MainHome, "id", "H-1"), nil, http.StatusConflict},
		"close with a run": {closePath, f.form("casa", MainHome, "id", "T-1"), nil, http.StatusConflict},
	} {
		if w := f.post(tc.path, tc.form, tc.header...); w.Code != tc.want {
			t.Errorf("%s = %d, want %d: %s", name, w.Code, tc.want, w.Body)
		}
	}
	for _, path := range []string{savePath, closePath} {
		for _, method := range []string{http.MethodGet, http.MethodPut, http.MethodDelete} {
			if w := request(t, method, path, "100.64.0.1"); w.Code != http.StatusMethodNotAllowed {
				t.Errorf("%s %s = %d", method, path, w.Code)
			}
		}
		if w := request(t, http.MethodPost, path, "evil.example"); w.Code != http.StatusForbidden {
			t.Errorf("foreign host %s = %d", path, w.Code)
		}
	}
	if w := request(t, http.MethodPost, newPath, "100.64.0.1"); w.Code != http.StatusMethodNotAllowed {
		t.Errorf("POST %s = %d", newPath, w.Code)
	}
	if got := f.calls(t); got != "" {
		t.Errorf("a refused request ran a command:\n%s", got)
	}
}

func TestCloseGoesThroughTasksAxi(t *testing.T) {
	f := newEditFixture(t)
	page := f.get(t, "/task/principale/S-1")
	if !strings.Contains(page, `action="/piano/chiudi"`) || !strings.Contains(page, "/task/principale/S-1/modifica") {
		t.Error("the task page offers no edit or close")
	}
	if page := f.get(t, "/task/principale/F-1"); strings.Contains(page, `action="/piano/chiudi"`) || !strings.Contains(page, "è in corso") {
		t.Error("an item in flight must not offer closing")
	}
	if w := f.post(closePath, f.form("casa", MainHome, "id", "S-1")); w.Code != http.StatusSeeOther {
		t.Fatalf("code = %d: %s", w.Code, w.Body)
	}
	f.want(t, "CMD fm-tasks-axi.sh home="+f.main+" [done] [S-1] [--note] ["+closedNote+"]",
		"il capitano ha chiuso storia S-1 «Titolo S-1» nella casa principale.")
}

func TestRefusedWriteTellsNobody(t *testing.T) {
	f := newEditFixture(t)
	write(t, f.root, "fail-fm-tasks-axi.sh", "")
	w := f.post(savePath, f.form("livello", "epic", "casa", MainHome, "titolo", "Epic", "richiesta", "r2"))
	if w.Code != http.StatusBadGateway || !strings.Contains(w.Body.String(), "refused by tasks-axi") || !strings.Contains(w.Body.String(), `value="Epic"`) {
		t.Errorf("the refusal is not shown with the form: %d %s", w.Code, w.Body)
	}
	if strings.Contains(f.calls(t), "fm-inbox.sh") {
		t.Error("firstmate was told about a change that did not happen")
	}
	// The same form can be sent again once the cause is gone.
	os.Remove(filepath.Join(f.root, "fail-fm-tasks-axi.sh"))
	if w := f.post(savePath, f.form("livello", "epic", "casa", MainHome, "titolo", "Epic", "richiesta", "r2")); w.Code != http.StatusSeeOther {
		t.Errorf("retry = %d", w.Code)
	}
}

func TestUnnotifiedChangeIsShown(t *testing.T) {
	f := newEditFixture(t)
	write(t, f.root, "fail-fm-inbox.sh", "")
	if w := f.post(closePath, f.form("casa", MainHome, "id", "S-1")); w.Code != http.StatusSeeOther {
		t.Fatalf("code = %d", w.Code)
	}
	if body := f.get(t, "/piano"); !strings.Contains(body, "firstmate non è stato avvisato") {
		t.Error("a change firstmate did not hear of is not flagged")
	}
}

func TestBodySplitAndJoin(t *testing.T) {
	body := "Decisione: «target: 2026-01-01»\ntarget: 2026-01-01\nNote.\nparent: `E-1`\ntickets: T-1\ntarget: 2026-12-20\ncommitment: cliente"
	got := splitBody(body)
	want := planText{Notes: "Decisione: «target: 2026-01-01»\ntarget: 2026-01-01\nNote.\ntickets: T-1", Parent: "E-1", Target: "2026-12-20", Commitment: "cliente", targetLine: "2026-12-20"}
	if got != want {
		t.Fatalf("split = %#v", got)
	}
	// A cleared key quoted earlier in the notes gets an empty line, so the quote does not come back.
	was := got
	got.Target, got.Commitment = "", ""
	joined := joinBody(got, was)
	if !strings.HasSuffix(joined, "tickets: T-1\nparent: E-1\ntarget:") {
		t.Errorf("join = %q", joined)
	}
	if k, _ := parseKeys(joined); !k.Target.IsZero() || k.Parent != "E-1" || k.Tickets != "T-1" {
		t.Errorf("reread = %#v", k)
	}
	if joinBody(planText{}, planText{}) != "" {
		t.Error("an empty body grew lines")
	}
}

func TestTargetIsKeptAsWritten(t *testing.T) {
	was := splitBody("Contesto.\ntarget: 2026-12-20 (provvisoria)")
	if was.Target != "2026-12-20" || was.Notes != "Contesto." {
		t.Fatalf("split = %#v", was)
	}
	now := was
	now.Notes += "\nAltro."
	if got := joinBody(now, was); got != "Contesto.\nAltro.\ntarget: 2026-12-20 (provvisoria)" {
		t.Errorf("after a notes edit = %q", got)
	}
	now.Target = "2027-01-10"
	if got := joinBody(now, was); !strings.HasSuffix(got, "\ntarget: 2027-01-10") {
		t.Errorf("after a date change = %q", got)
	}
	now.Target = ""
	if k, _ := parseKeys(joinBody(now, was)); !k.Target.IsZero() {
		t.Errorf("a cleared date is still read: %v", k.Target)
	}
	// A target with no date is not the form's: it stays in the notes.
	was = splitBody("Contesto.\ntarget: fine mese")
	now = was
	now.Notes += "\nAltro."
	if was.Target != "" || joinBody(now, was) != "Contesto.\ntarget: fine mese\nAltro." {
		t.Errorf("split = %#v, join = %q", was, joinBody(now, was))
	}
}

func TestTaskEditKeepsKeysItHasNoFieldFor(t *testing.T) {
	f := newEditFixture(t)
	snap := f.server.snapshot()
	snap.Items[2].Body = "parent: S-1\ntarget: 2026-12-20\ncommitment: cliente"
	form := f.form("casa", MainHome, "id", "T-1", "versione", version(snap.Items[2]), "titolo", "Nuovo titolo", "progetto", "demo",
		"priorita", "2", "sotto", "S-1", "note", "")
	if w := f.post(savePath, form); w.Code != http.StatusSeeOther {
		t.Fatalf("code = %d: %s", w.Code, w.Body)
	}
	if c := f.calls(t); strings.Contains(c, "--body-file") || strings.Contains(c, "tolto") {
		t.Errorf("a title edit touched the body:\n%s", c)
	}
}

func TestClearedKeyStaysCleared(t *testing.T) {
	body := "parent: E-1\ncommitment: riunione\nNote.\nparent: E-2\ncommitment: cliente"
	was := splitBody(body)
	now := was
	now.Parent, now.Commitment = "", ""
	cleared := joinBody(now, was)
	for i := 0; i < 2; i++ {
		k, _ := parseKeys(cleared)
		if k.Parent != "" || k.Commitment != "" {
			t.Fatalf("round %d: %q reads parent %q, commitment %q", i, cleared, k.Parent, k.Commitment)
		}
		// A later notes edit must not bring the older lines back.
		was = splitBody(cleared)
		now = was
		now.Notes += "\nAltro."
		cleared = joinBody(now, was)
	}
}

func TestEditKeepsAParentThatIsNotOffered(t *testing.T) {
	f := newEditFixture(t)
	snap := f.server.snapshot()
	snap.Items[0].State = "done"
	page := f.get(t, "/task/principale/S-1/modifica")
	if !strings.Contains(page, `<option value="E-1" selected>`) {
		t.Fatalf("the closed parent is not the selected choice:\n%s", page)
	}
	form := f.form("casa", MainHome, "id", "S-1", "versione", version(snap.Items[1]), "titolo", "Altro titolo", "progetto", "demo",
		"priorita", "2", "sotto", "E-1", "data", "2026-12-08", "note", "")
	if w := f.post(savePath, form); w.Code != http.StatusSeeOther {
		t.Fatalf("code = %d: %s", w.Code, w.Body)
	}
	if c := f.calls(t); strings.Contains(c, "--body-file") || strings.Contains(c, "elemento padre") {
		t.Errorf("a title edit touched the parent:\n%s", c)
	}
	// A parent that is neither current nor open is still refused.
	form.Set("sotto", "Z-9")
	if w := f.post(savePath, form); w.Code != http.StatusBadRequest {
		t.Errorf("unknown parent = %d", w.Code)
	}
}

func TestCloseChecksTheCurrentState(t *testing.T) {
	f := newEditFixture(t)
	snap := f.server.snapshot()
	f.get(t, "/task/principale/S-1")
	// firstmate dispatches S-1 while the page is open.
	later := *snap
	later.Items = append([]Item(nil), snap.Items...)
	later.Items[1].State = "in_flight"
	loader := f.server.loader.(editLoader)
	loader.snap = &later
	f.server.loader = loader
	if w := f.post(closePath, f.form("casa", MainHome, "id", "S-1")); w.Code != http.StatusConflict {
		t.Errorf("close of work now in flight = %d: %s", w.Code, w.Body)
	}
	if c := f.calls(t); c != "" {
		t.Errorf("a refused close ran a command:\n%s", c)
	}
}

func TestRiskBoundaries(t *testing.T) {
	node := func(target string, states ...string) *Node {
		k, _ := parseKeys("target: " + target)
		n := &Node{Item: Item{ID: "E", Kind: "epic", State: "queued"}, Keys: k}
		for _, s := range states {
			n.Children = append(n.Children, &Node{Item: Item{ID: "t", State: s}})
		}
		return n
	}
	now := time.Date(2026, 12, 10, 18, 0, 0, 0, time.Local)
	for _, tc := range []struct {
		target string
		states []string
		want   string
	}{
		{"2026-12-18", []string{"queued"}, ""},                                  // 8 days: not near yet
		{"2026-12-17", []string{"queued"}, "1 task aperto, 7 giorni alla data"}, // 7 days: near
		{"2026-12-10", []string{"queued", "done"}, "1 task aperto, la data è oggi"},
		{"2026-12-01", []string{"queued", "queued"}, "2 task aperti, data passata da 9 giorni"},
		{"2026-12-01", []string{"done"}, ""}, // everything closed: no risk
		{"2026-12-12", nil, "nessun task nel piano, 2 giorni alla data"},
	} {
		if got := node(tc.target, tc.states...).Risk(now); got != tc.want {
			t.Errorf("%s %v = %q, want %q", tc.target, tc.states, got, tc.want)
		}
	}
}

func TestBoardFlagsRisk(t *testing.T) {
	f := newEditFixture(t)
	body := f.get(t, "/board")
	for _, want := range []string{"Date a rischio:", `href="/task/principale/E-1"`, `href="/task/principale/S-1"`, "data a rischio · S-1"} {
		if !strings.Contains(body, want) {
			t.Errorf("board lacks %q", want)
		}
	}
}

// A form of the task page names its fields in "campi"; the others stay as they are.
func TestInPlaceFormChangesOnlyItsFields(t *testing.T) {
	f := newEditFixture(t)
	page := f.get(t, "/task/principale/E-1")
	for _, want := range []string{`name="campi" value="etichette"`, `name="campi" value="data"`, `name="campi" value="titolo"`,
		`name="campi" value="note"`, `name="campi" value="priorita"`, `name="aggiungi"`} {
		if !strings.Contains(page, want) {
			t.Errorf("task page lacks %q", want)
		}
	}
	it := f.server.snapshot().Items[0]
	form := f.form("casa", MainHome, "id", "E-1", "versione", version(it), "campi", "etichette", "etichette", "", "aggiungi", "da fare, ux,  ux ")
	if w := f.post(savePath, form); w.Code != http.StatusSeeOther || w.Header().Get("Location") != "/task/principale/E-1" {
		t.Fatalf("code = %d: %s", w.Code, w.Body)
	}
	f.want(t, "[update] [E-1] [--body-file]", "BODY<Contesto.\ntarget: 2026-12-01\ncommitment: riunione\nlabels: da-fare, ux>",
		"il capitano ha modificato epic E-1 «Titolo E-1» nella casa principale: etichette da-fare, ux.")
	if c := f.calls(t); strings.Contains(c, "--title") || strings.Contains(c, "--priority") || strings.Contains(c, "--repo") {
		t.Errorf("fields the form did not carry were rewritten:\n%s", c)
	}
}

func TestInPlaceFormRefusals(t *testing.T) {
	f := newEditFixture(t)
	it := f.server.snapshot().Items[0]
	for name, form := range map[string]url.Values{
		"unknown field": f.form("casa", MainHome, "id", "E-1", "versione", version(it), "campi", "stato"),
		"stale":         f.form("casa", MainHome, "id", "E-1", "versione", "vecchia", "campi", "titolo", "titolo", "Altro"),
		"long label":    f.form("casa", MainHome, "id", "E-1", "versione", version(it), "campi", "etichette", "aggiungi", strings.Repeat("x", 51)),
	} {
		if w := f.post(savePath, form); w.Code == http.StatusSeeOther {
			t.Errorf("%s: saved", name)
		}
	}
	if strings.Contains(f.calls(t), "[update]") {
		t.Errorf("a refused form wrote:\n%s", f.calls(t))
	}
}

func TestLabelsSplitAndJoin(t *testing.T) {
	was := splitBody("Note.\nlabels: a,b, a\nparent: E-1")
	if was.Labels != "a, b" || was.Notes != "Note." || was.Parent != "E-1" {
		t.Fatalf("split = %+v", was)
	}
	now := was
	now.Labels = ""
	if got := joinBody(now, was); got != "Note.\nparent: E-1" {
		t.Errorf("removing every label = %q", got)
	}
	// A labels line quoted in the notes is cleared by an empty one.
	quoted := splitBody("Nota: labels: x\nlabels: x\n> labels: y")
	quoted.Notes += "\nlabels: z"
	now = quoted
	now.Labels = ""
	if got := joinBody(now, quoted); !strings.HasSuffix(got, "\nlabels:") {
		t.Errorf("a quoted labels line must be cleared: %q", got)
	}
}

const jiraTestBlock = "jira-sync: GOP-7 · Task · To Do · aperto · https://example.atlassian.net/browse/GOP-7\n" +
	"parent: S-1\nlabels: jira-a\n> Descrizione **Jira**.\njira-sync: fine GOP-7"

// The Jira block belongs to the nightly sync: no dashboard form shows it as
// text to edit, and every save writes it back exactly as it was.
func TestEditKeepsTheJiraBlockAsItWas(t *testing.T) {
	for _, path := range []string{"/task/principale/J-1", "/task/principale/J-1/modifica"} {
		page := newEditFixture(t).get(t, path)
		if !strings.Contains(page, ">Nota mia.</textarea>") || strings.Contains(page, "jira-sync") {
			t.Errorf("%s: the notes to edit must be the captain's own, without the Jira block:\n%s", path, page)
		}
	}
	for _, c := range []struct {
		name string
		form []string
		body string
	}{
		{"notes", []string{"campi", "note", "note", "Nota nuova."}, "Nota nuova.\n\n" + jiraTestBlock},
		{"a label added", []string{"campi", "etichette", "etichette", "jira-a", "aggiungi", "mia"}, "Nota mia.\n\n" + jiraTestBlock + "\nlabels: jira-a, mia"},
		{"every label removed", []string{"campi", "etichette", "etichette", ""}, "Nota mia.\n\n" + jiraTestBlock + "\nlabels:"},
		{"the full form unchanged but the notes", []string{"titolo", "Titolo J-1", "progetto", "demo", "priorita", "2", "sotto", "S-1", "etichette", "jira-a", "note", "Altro."}, "Altro.\n\n" + jiraTestBlock},
	} {
		f := newEditFixture(t)
		it := f.server.snapshot().Items[6]
		form := f.form(append([]string{"casa", MainHome, "id", "J-1", "versione", version(it)}, c.form...)...)
		if w := f.post(savePath, form); w.Code != http.StatusSeeOther {
			t.Fatalf("%s: code = %d: %s", c.name, w.Code, w.Body)
		}
		f.want(t, "BODY<"+c.body+">")
	}
}

func TestInPlacePriorityCannotBeCleared(t *testing.T) {
	page := newEditFixture(t).get(t, "/task/principale/T-1")
	if strings.Contains(page, `aria-label="Priorità"><option value="">nessuna</option>`) {
		t.Error("an item with a priority must not offer to clear it, which saving refuses")
	}
}
