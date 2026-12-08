package main

import (
	"context"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestBuildQueue(t *testing.T) {
	now := testNow
	hold := func(home, id, kind, set string) Item {
		return Item{Home: home, ID: id, State: "queued", Kind: kind, Repo: "demo", Title: "T " + id,
			HoldKind: "captain", Held: true, HoldReason: "Domanda " + id + " https://example.test/pull/1.",
			Body: "Captain hold set: " + set + "\n\nContesto " + id}
	}
	deferred := hold(MainHome, "later", "captain", "2026-12-04T10:00:00Z")
	deferred.HoldUntil = "2027-01-01"
	closed := hold(MainHome, "closed", "captain", "2026-12-04T10:00:00Z")
	closed.State = "done"
	snap := &Snapshot{Taken: now, Items: []Item{
		hold(MainHome, "old", "captain", "2026-11-01T10:00:00Z"),
		hold(MainHome, "work", "ship", "2026-12-03T10:00:00Z"),
		hold("mate", "inner", "captain", "2026-12-04T10:00:00Z"),
		deferred, closed,
	}}
	q := buildQueue(snap, []Decision{
		{Home: MainHome, Task: "mate", Key: "captain-hold-inner-1", Verb: "needs-decision", Note: "relay"},
		{Home: MainHome, Task: "mate", Key: "captain-hold-gone-1", Verb: "needs-decision", Note: "relay left open", Opened: now.Add(-time.Hour)},
		{Home: MainHome, Task: "crew", Key: "default", Verb: "blocked", Note: "fermo", Project: "demo", Opened: now.Add(-2 * time.Hour)},
	}, now)
	ids := func(list []Ask) []string {
		var out []string
		for _, c := range list {
			out = append(out, c.ID)
		}
		return out
	}
	if got, want := ids(q.Recent), []string{"s:principale:mate:captain-hold-gone-1", "s:principale:crew:default", "h:mate:inner", "h:principale:work"}; !slices.Equal(got, want) {
		t.Errorf("recent, newest first = %v", got)
	}
	if got := ids(q.Old); !slices.Equal(got, []string{"h:principale:old"}) {
		t.Errorf("old = %v", got)
	}
	if got := ids(q.Deferred); !slices.Equal(got, []string{"h:principale:later"}) {
		t.Errorf("deferred = %v", got)
	}
	work := q.Recent[3]
	if !work.Release() || q.Old[0].Release() || work.Context != "Contesto work" || !slices.Equal(work.URLs, []string{"https://example.test/pull/1"}) {
		t.Errorf("work card = %+v", work)
	}
}

// The open set must come from the real fold in bin/fm-classify-lib.sh.
func TestDecisionsFromStatusLogs(t *testing.T) {
	root := t.TempDir()
	if err := os.CopyFS(root+"/bin", os.DirFS("../bin")); err != nil {
		t.Fatal(err)
	}
	home := t.TempDir()
	at := testNow.Add(-time.Hour).Unix()
	stamp := "[at=" + strconv.FormatInt(at, 10) + "]"
	write(t, home, "state/crew.meta", "kind=ship\nproject=/p/demo\n")
	write(t, home, "state/crew.status",
		"needs-decision [key=first] "+stamp+": quale strada? Opzioni: (1) a (2) b\n"+
			"needs-decision [key=second] "+stamp+": gia' risposta\n"+
			"resolved [key=second] "+stamp+": answered\n")
	write(t, home, "state/gone.status", "blocked [key=x]: manca l'accesso\n")
	s := &Source{Root: root, Home: home}
	homes := []Home{{Name: MainHome, Path: home}, {Name: "far", Remote: "box", Path: home}}
	for range 2 { // the second read is served from the memo
		got, warnings := s.Decisions(context.Background(), homes)
		if len(warnings) != 0 || len(got) != 2 {
			t.Fatalf("decisions = %+v warnings = %v", got, warnings)
		}
		first, gone := got[0], got[1]
		if first.Task != "crew" || first.Key != "first" || first.Project != "demo" || first.Opened.Unix() != at || first.Gone ||
			!strings.Contains(first.Note, "quale strada?") {
			t.Errorf("first = %+v", first)
		}
		if gone.Task != "gone" || gone.Verb != "blocked" || !gone.Gone {
			t.Errorf("gone = %+v", gone)
		}
	}
}

func TestTidyDropsInternalWords(t *testing.T) {
	in := "Cosa: collegare il telefono.\nReport: /home/alan/firstmate/data/mag/report.md\n\nCaptain hold origin: mag-areti\nOrigin: mag-areti\nLavoratore: crew\nVedi /home/alan/x/note.md, poi decidi."
	want := "Cosa: collegare il telefono.\n\nVedi note.md, poi decidi."
	if got := tidy(in); got != want {
		t.Errorf("tidy = %q, want %q", got, want)
	}
}

func TestAdviseReadsAsConsiglio(t *testing.T) {
	for _, tc := range []struct {
		rec, label, text string
	}{
		{"Raccomandazione: 1, perché è solo configurazione.", "1", "perché è solo configurazione."},
		{"Raccomandazione: A.", "A", ""},
		{"Raccomando la (B) dopo il rilascio", "B", "dopo il rilascio"},
		{"Consiglio A: è la scelta già fatta.", "A", "è la scelta già fatta."},
	} {
		c := Ask{Recommendation: tc.rec, Options: []Option{{Label: "A"}, {Label: "B"}, {Label: "1"}}}
		for i := range c.Options {
			c.Options[i].Recommended = c.Options[i].Label == tc.label
		}
		if got := advise(c); got != (Advice{tc.label, tc.text}) {
			t.Errorf("advise(%q) = %+v", tc.rec, got)
		}
	}
	card := Ask{Decision: &DecisionCard{Recommended: "B", Reason: "costa meno"}}
	if got := advise(card); got != (Advice{"B", "costa meno"}) {
		t.Errorf("card advice = %+v", got)
	}
}

func TestGroupsFollowTheMockup(t *testing.T) {
	urgent := Ask{ID: "u", Verb: "needs-decision", Decision: &DecisionCard{Urgent: true}}
	hold := Ask{ID: "h", Verb: "hold"}
	block := Ask{ID: "b", Verb: "blocked"}
	later := Ask{ID: "l", Verb: "hold", Until: "2027-01-01"}
	// A worker's question firstmate gave a code is the captain's decision.
	coded := Ask{ID: "c", Verb: "needs-decision", Code: "Q158"}
	request := Ask{ID: "r", Verb: "needs-decision"}
	g := groups(Queue{Recent: []Ask{block, urgent, coded, request}, Old: []Ask{hold}, Deferred: []Ask{later}})
	got := map[string][]string{}
	for _, x := range g {
		for _, c := range x.Cards {
			got[x.ID] = append(got[x.ID], c.ID)
		}
	}
	want := map[string][]string{"urgenti": {"u"}, "decisioni": {"c", "h"}, "lavori": {"b", "r"}, "rimandate": {"l"}}
	for k, v := range want {
		if !slices.Equal(got[k], v) {
			t.Errorf("%s = %v, want %v", k, got[k], v)
		}
	}
}

func TestLinkLabel(t *testing.T) {
	for u, want := range map[string]string{
		"https://github.com/o/r/pull/87":                  "PR #87",
		"https://gitlab.example/g/p/-/merge_requests/412": "MR !412",
		"https://alandomio.atlassian.net/browse/GOP-970":  "GOP-970",
		"https://docs.example/notes/disegno":              "docs.example · disegno",
		"https://docs.example/ISO-8601":                   "docs.example · ISO-8601",
	} {
		if got := linkLabel(u); got != want {
			t.Errorf("linkLabel(%s) = %q, want %q", u, got, want)
		}
	}
}

func TestRegisterCodesNameTheCards(t *testing.T) {
	dir := t.TempDir()
	reg := dir + "/question-codes.tsv"
	if err := os.WriteFile(reg, []byte("code\ttask\tkey\tproject\ttitle\tasked_at\tclosed_at\n"+
		"Q155\told\t\t\tchiusa\t2026-12-01T10:00:00Z\t2026-12-02T10:00:00Z\n"+
		"Q157\theld\t\tdemo\tUnire?\t2026-12-07T10:00:00Z\t\n"+
		"Q158\tcrew\tpick\tdemo\tQuale?\t2026-12-07T10:00:00Z\t\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	codes, err := readCodes(reg)
	if err != nil || len(codes) != 2 {
		t.Fatalf("open codes = %v, %v", codes, err)
	}
	if none, err := readCodes(dir + "/missing.tsv"); none != nil || err != nil {
		t.Errorf("a missing register = %v, %v", none, err)
	}
	snap := &Snapshot{Taken: testNow, Codes: codes, Items: []Item{
		{Home: MainHome, ID: "held", State: "queued", HoldKind: "captain", Held: true, Title: "Unire?", HoldReason: "Unire?"},
		{Home: MainHome, ID: "old", State: "queued", HoldKind: "captain", Held: true, Title: "Vecchia", HoldReason: "Vecchia"},
	}}
	q := buildQueue(snap, []Decision{
		{Home: MainHome, Task: "crew", Key: "pick", Verb: "needs-decision", Note: "quale?"},
		{Home: MainHome, Task: "crew", Key: "other", Verb: "needs-decision", Note: "altro?"},
		{Home: MainHome, Task: "crew", Key: "Q12", Verb: "needs-decision", Note: "chiave a forma di codice?"},
	}, testNow)
	got := map[string]string{}
	for _, c := range q.all() {
		got[c.ID] = c.Code
	}
	want := map[string]string{"h:principale:held": "Q157", "h:principale:old": "", "s:principale:crew:pick": "Q158",
		"s:principale:crew:other": "", "s:principale:crew:Q12": ""}
	for id, code := range want {
		if got[id] != code {
			t.Errorf("%s code = %q, want %q", id, got[id], code)
		}
	}
}

func TestTicketSkipsStandardNames(t *testing.T) {
	for text, want := range map[string]string{
		"Salvare in UTF-8 con SHA-256 come da GOP-970": "GOP-970",
		"Date ISO-8601, HTTP-2 e AES-128":              "",
		"Vedi SW-104":                                  "SW-104",
		"Il piano B-12 non è un ticket":                "",
	} {
		if got := ticket(text); got != want {
			t.Errorf("ticket(%q) = %q, want %q", text, got, want)
		}
	}
}
