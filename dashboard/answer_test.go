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

// guardedStubs replaces the guarded commands with ones that record how they
// were called: home, arguments, stdin and any decision file.
func guardedStubs(t *testing.T) (root, log string) {
	t.Helper()
	root = t.TempDir()
	log = filepath.Join(root, "calls")
	for _, name := range []string{"fm-send.sh", "fm-captain-hold.sh", "fm-inbox.sh", "fm-question-code.sh"} {
		write(t, root, "bin/"+name, `#!/bin/sh
{
  printf 'CMD %s home=%s' "${0##*/}" "$FM_HOME"
  printf ' [%s]' "$@"
  printf '\n'
  case ${0##*/} in
    fm-captain-hold.sh) printf 'DECISION '; cat "$4" ;;
    fm-inbox.sh) printf 'NOTE '; cat ;;
  esac
} >> '`+log+`'
if [ -e '`+root+`/fail-'"${0##*/}" ]; then echo 'refused by the guard' >&2; exit 1; fi
`)
	}
	return root, log
}

type answeringLoader struct {
	fixedLoader
	source    *Source
	decisions []Decision
}

func (a answeringLoader) Decisions(context.Context, []Home) ([]Decision, []string) {
	return a.decisions, nil
}
func (a answeringLoader) WritePlan(ctx context.Context, snap *Snapshot, c Change) (string, error, error) {
	return a.source.WritePlan(ctx, snap, c)
}
func (a answeringLoader) Verify(ctx context.Context, snap *Snapshot, v Verification, at time.Time) error {
	return a.source.Verify(ctx, snap, v, at)
}
func (a answeringLoader) Answer(ctx context.Context, snap *Snapshot, card Ask, text string) (bool, error) {
	return a.source.Answer(ctx, snap, card, text)
}

type answerFixture struct {
	server              *Server
	root, log, main, mt string
}

func newAnswerFixture(t *testing.T) answerFixture {
	t.Helper()
	root, log := guardedStubs(t)
	main, mate := t.TempDir(), t.TempDir()
	hold := func(home, id, kind string) Item {
		return Item{Home: home, ID: id, State: "queued", Kind: kind, Title: "T " + id, HoldKind: "captain", Held: true,
			HoldReason: "Opzioni: (1) riavviare (2) attendere. Raccomandazione: 1."}
	}
	snap := &Snapshot{Taken: testNow,
		Homes: []Home{{Name: MainHome, Path: main}, {Name: "mate", Path: mate}},
		Items: []Item{hold(MainHome, "question", "captain"), hold("mate", "work", "ship")},
	}
	loader := answeringLoader{fixedLoader{snap}, &Source{Root: root, Home: main}, []Decision{
		{Home: MainHome, Task: "crew", Key: "k1", Verb: "needs-decision", Note: "quale?"},
		{Home: MainHome, Task: "dead", Key: "k2", Verb: "needs-decision", Note: "quale?", Gone: true},
	}}
	s, err := NewServer(loader, []string{"100.64.0.1"})
	if err != nil {
		t.Fatal(err)
	}
	s.now = func() time.Time { return testNow }
	s.refold(snap.Homes)
	return answerFixture{s, root, log, main, mate}
}

func (f answerFixture) form(t *testing.T, id, action, text string) url.Values {
	t.Helper()
	for _, c := range f.server.queue(f.server.snapshot()).all() {
		if c.ID == id {
			return url.Values{"csrf": {f.server.token}, "id": {id}, "versione": {c.Version()}, "azione": {action}, "testo": {text}}
		}
	}
	t.Fatalf("no card %s", id)
	return nil
}

func (f answerFixture) post(form url.Values, header ...string) int {
	r := httptest.NewRequest(http.MethodPost, answerPath, strings.NewReader(form.Encode()))
	r.Host = "100.64.0.1:8787"
	r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	for i := 0; i+1 < len(header); i += 2 {
		r.Header.Set(header[i], header[i+1])
	}
	w := httptest.NewRecorder()
	f.server.Handler().ServeHTTP(w, r)
	f.server.sends.Wait()
	return w.Code
}

func (f answerFixture) calls(t *testing.T) string {
	t.Helper()
	raw, err := os.ReadFile(f.log)
	if err != nil && !os.IsNotExist(err) {
		t.Fatal(err)
	}
	return string(raw)
}

func (f answerFixture) wantCalls(t *testing.T, want ...string) {
	t.Helper()
	got := f.calls(t)
	for _, w := range want {
		if !strings.Contains(got, w) {
			t.Errorf("calls lack %q:\n%s", w, got)
		}
	}
}

func TestAnswerToWorkerGoesThroughSend(t *testing.T) {
	f := newAnswerFixture(t)
	form := f.form(t, "s:principale:crew:k1", "testo", "--key Escape")
	if code := f.post(form, "Origin", "http://100.64.0.1:8787", "Sec-Fetch-Site", "same-origin"); code != http.StatusSeeOther {
		t.Fatalf("code = %d", code)
	}
	f.wantCalls(t, "CMD fm-send.sh home="+f.main+" [crew] [--resolve-key] [k1] [Risposta del capitano (dalla dashboard): --key Escape]",
		"CMD fm-inbox.sh home="+f.main+" [note] [--request-id] [dashboard-", "crew [key=k1]")
	// A second tap on the same page sends nothing more.
	f.post(form)
	if n := strings.Count(f.calls(t), "CMD fm-send.sh"); n != 1 {
		t.Errorf("sends = %d", n)
	}
}

func TestAnswerToHoldGoesThroughCaptainHold(t *testing.T) {
	f := newAnswerFixture(t)
	if code := f.post(f.form(t, "h:principale:question", "opzione-2", "")); code != http.StatusSeeOther {
		t.Fatalf("code = %d", code)
	}
	f.wantCalls(t, "CMD fm-captain-hold.sh home="+f.main+" [answer] [question] [--decision-file]",
		"DECISION Risposta del capitano (dalla dashboard): opzione 2: attendere.", "CMD fm-inbox.sh")
	if strings.Contains(f.calls(t), "[--release]") {
		t.Error("answering a question row must close it")
	}
	// Answering the question held on a work item keeps the item, in its home.
	f.post(f.form(t, "h:mate:work", "testo", "non più rilevante"))
	f.wantCalls(t, "CMD fm-captain-hold.sh home="+f.mt+" [answer] [work] [--decision-file]", "[--release]",
		"DECISION Risposta del capitano (dalla dashboard): non più rilevante")
	if body := f.page(t); strings.Contains(body, `id="h:principale:question"`) || strings.Count(body, "arrivata al lavoratore") != 2 {
		t.Error("a delivered answer must leave the queue and be listed")
	}
}

func TestDashboardAnswerClosesTheRegisterCode(t *testing.T) {
	f := newAnswerFixture(t)
	f.server.loader.(answeringLoader).snap.Codes = []QuestionCode{{Code: "Q160", Task: "question"}}
	if code := f.post(f.form(t, "h:principale:question", "opzione-1", "")); code != http.StatusSeeOther {
		t.Fatalf("code = %d", code)
	}
	f.wantCalls(t, "CMD fm-question-code.sh home="+f.main+" [close] [Q160]", "Q160 (question)")
	// A refused close leaves the answer delivered and says so.
	f.server.loader.(answeringLoader).snap.Codes = []QuestionCode{{Code: "Q161", Task: "crew", Key: "k1"}}
	write(t, f.root, "fail-fm-question-code.sh", "")
	f.post(f.form(t, "s:principale:crew:k1", "testo", "la prima"))
	f.wantCalls(t, "CMD fm-question-code.sh home="+f.main+" [close] [Q161]", "CMD fm-inbox.sh", "Q161 (crew [key=k1])")
	if body := f.page(t); !strings.Contains(body, "Q161 non è stato chiuso") || strings.Count(body, "arrivata al lavoratore") != 2 {
		t.Error("a refused close must keep the answer delivered and be reported")
	}
	// A card without a code closes nothing.
	if n := strings.Count(f.calls(t), "CMD fm-question-code.sh"); n != 2 {
		t.Errorf("closes = %d", n)
	}
}

func (f answerFixture) page(t *testing.T) string {
	t.Helper()
	r := httptest.NewRequest(http.MethodGet, "/serve-te", nil)
	r.Host = "100.64.0.1"
	w := httptest.NewRecorder()
	f.server.Handler().ServeHTTP(w, r)
	if w.Code != http.StatusOK {
		t.Fatalf("serve-te: %d %s", w.Code, w.Body)
	}
	return w.Body.String()
}

func TestServeTePage(t *testing.T) {
	f := newAnswerFixture(t)
	body := f.page(t)
	for _, want := range []string{"4 schede", "riavviare", "Scegli 1", "<b>Consiglio 1.</b>", f.server.token,
		`action="/serve-te/rispondi"`, "Il lavoratore di questa domanda non c'è più",
		// Held calls are the captain's decisions; what workers relay is apart.
		"<h2>Decisioni</h2>", "<h2>Blocchi e richieste dei lavori · 2</h2>",
		// The tab carries the count of open cards.
		`Serve te <span class="tag">4</span>`,
		// The recommended option is marked and its button is the primary one;
		// free text stays available, folded, beside the options.
		`<div class="op rec"><div class="optxt"><div><b class="lab">1 · riavviare</b> <span class="tag wip">consigliata</span></div></div><button class="pri" name="azione" value="opzione-1">Scegli 1</button>`,
		`<details class="altra"><summary class="mut">Altra risposta o domanda</summary>`} {
		if !strings.Contains(body, want) {
			t.Errorf("missing %q", want)
		}
	}
	// No card offers to close it without an answer, and none shows a task id.
	for _, unwanted := range []string{`value="chiudi"`, "Lavoratore:", "Raccomandazione", ">crew<", ">question<"} {
		if strings.Contains(body, unwanted) {
			t.Errorf("unexpected %q", unwanted)
		}
	}
	// The options are not repeated in the question text: once per card.
	if strings.Count(body, "attendere") != 2 {
		t.Errorf("option text shown %d times", strings.Count(body, "attendere"))
	}
}

func TestRefusedAnswerStaysVisible(t *testing.T) {
	f := newAnswerFixture(t)
	write(t, f.root, "fail-fm-send.sh", "")
	f.post(f.form(t, "s:principale:crew:k1", "testo", "sì"))
	body := f.page(t)
	if !strings.Contains(body, "risposta non inviata") || !strings.Contains(body, "refused by the guard") || !strings.Contains(body, `id="s:principale:crew:k1"`) {
		t.Errorf("the refusal is not shown:\n%s", body)
	}
	if strings.Contains(f.calls(t), "fm-inbox.sh") {
		t.Error("firstmate was told about an answer that was not sent")
	}
}

func TestAnswerRefusals(t *testing.T) {
	f := newAnswerFixture(t)
	good := f.form(t, "s:principale:crew:k1", "testo", "sì")
	with := func(key, value string) url.Values {
		v := url.Values{}
		for k, list := range good {
			v[k] = list
		}
		v.Set(key, value)
		return v
	}
	for name, tc := range map[string]struct {
		form   url.Values
		header []string
		want   int
	}{
		"no token":       {with("csrf", ""), nil, http.StatusForbidden},
		"wrong token":    {with("csrf", "nope"), nil, http.StatusForbidden},
		"foreign origin": {good, []string{"Origin", "http://evil.example"}, http.StatusForbidden},
		"opaque origin":  {good, []string{"Origin", "null"}, http.StatusForbidden},
		"cross site":     {good, []string{"Sec-Fetch-Site", "cross-site"}, http.StatusForbidden},
		"changed card":   {with("versione", "old"), nil, http.StatusConflict},
		"unknown card":   {with("id", "s:principale:crew:zzz"), nil, http.StatusConflict},
		"dead worker":    {f.form(t, "s:principale:dead:k2", "testo", "sì"), nil, http.StatusConflict},
		"empty text":     {with("testo", "  "), nil, http.StatusBadRequest},
		"unknown option": {with("azione", "opzione-9"), nil, http.StatusBadRequest},
		"oversized text": {with("testo", strings.Repeat("a", answerLimit+1)), nil, http.StatusBadRequest},
	} {
		if code := f.post(tc.form, tc.header...); code != tc.want {
			t.Errorf("%s = %d, want %d", name, code, tc.want)
		}
	}
	for _, method := range []string{http.MethodGet, http.MethodPut, http.MethodDelete} {
		if w := request(t, method, answerPath, "100.64.0.1"); w.Code != http.StatusMethodNotAllowed {
			t.Errorf("%s = %d", method, w.Code)
		}
	}
	if w := request(t, http.MethodPost, "/serve-te", "100.64.0.1"); w.Code != http.StatusMethodNotAllowed {
		t.Errorf("POST /serve-te = %d", w.Code)
	}
	if w := request(t, http.MethodPost, answerPath, "evil.example"); w.Code != http.StatusForbidden {
		t.Errorf("foreign host = %d", w.Code)
	}
	if got := f.calls(t); got != "" {
		t.Errorf("a refused request ran a command:\n%s", got)
	}
}

func TestVerificationRequestReachesMainInbox(t *testing.T) {
	f := newAnswerFixture(t)
	post := func(form url.Values, header ...string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(http.MethodPost, verifyPath, strings.NewReader(form.Encode()))
		r.Host = "100.64.0.1:8787"
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		for i := 0; i+1 < len(header); i += 2 {
			r.Header.Set(header[i], header[i+1])
		}
		w := httptest.NewRecorder()
		f.server.Handler().ServeHTTP(w, r)
		return w
	}
	form := url.Values{"csrf": {f.server.token}, "casa": {"mate"}, "id": {"work"}}
	if w := post(form, "Sec-Fetch-Site", "cross-site"); w.Code != http.StatusForbidden {
		t.Errorf("cross-site request = %d", w.Code)
	}
	if w := post(url.Values{"casa": {"mate"}, "id": {"work"}}); w.Code != http.StatusForbidden {
		t.Errorf("request without the page token = %d", w.Code)
	}
	if w := post(url.Values{"csrf": {f.server.token}, "casa": {"mate"}, "id": {"nope"}}); w.Code != http.StatusNotFound {
		t.Errorf("unknown task = %d", w.Code)
	}
	if w := post(url.Values{"csrf": {f.server.token}, "casa": {"mate"}, "id": {"work"}, "esecuzione": {"elsewhere"}}); w.Code != http.StatusNotFound {
		t.Errorf("unknown run = %d", w.Code)
	}
	if got := f.calls(t); got != "" {
		t.Fatalf("a refused request reached a command:\n%s", got)
	}

	w := post(form)
	if w.Code != http.StatusSeeOther || w.Header().Get("Location") != "/task/mate/work" {
		t.Fatalf("verify = %d to %q: %s", w.Code, w.Header().Get("Location"), w.Body)
	}
	f.wantCalls(t, "CMD fm-inbox.sh home="+f.main+" [note] [--request-id] [dashboard-verifica-",
		"NOTE Dashboard: il capitano chiede una verifica del task work «T work» (casa mate).")
	if strings.Contains(f.calls(t), "fm-send.sh") || strings.Contains(f.calls(t), "fm-captain-hold.sh") {
		t.Error("a verification request must only queue a note")
	}

	r := httptest.NewRequest(http.MethodGet, "/task/mate/work", nil)
	r.Host = "100.64.0.1"
	page := httptest.NewRecorder()
	f.server.Handler().ServeHTTP(page, r)
	for _, want := range []string{`action="/verifica"`, "Chiedi una verifica", "verifica chiesta il " + testNow.Format("02/01 15:04")} {
		if !strings.Contains(page.Body.String(), want) {
			t.Errorf("task page lacks %q", want)
		}
	}

	write(t, f.root, "fail-fm-inbox.sh", "")
	if w := post(form); w.Code != http.StatusBadGateway || !strings.Contains(w.Body.String(), "non è stato avvisato") {
		t.Errorf("an undelivered note = %d %s", w.Code, w.Body)
	}
}
