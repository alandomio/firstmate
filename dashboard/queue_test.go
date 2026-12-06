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

func TestParseChoices(t *testing.T) {
	for name, tc := range map[string]struct {
		text   string
		labels string
		advice string
	}{
		"numbered":           {"Cosa si decide. Opzioni: (1) riavviare, poi controllare; (2) attendere. Raccomando la (1). Link: /x/report.md", "12", "Raccomando la (1)."},
		"lettered":           {"Options: (a) delete all (irreversible); (b) keep. Recommendation: b.", "ab", "Recommendation: b."},
		"spelled":            {"DECISION. Option A: keep strict. Option B: run 5 consumers. Option C: leave. Recommendation: A now.", "ABC", "Recommendation: A now."},
		"two questions":      {"Decidere: (1) release di arrivo (2) finestra. Nessuna lista.", "", ""},
		"two lists":          {"Opzioni: (1) a (2) b. Seconda domanda, opzioni: (1) c (2) d.", "", ""},
		"no list":            {"Va bene procedere?", "", ""},
		"single marker":      {"Opzioni: (1) solo questa", "", ""},
		"three questions":    {"Tre domande.\n1) Prima? Opzioni: (a) x; (b) y. Raccomandazione: a.\n2) Seconda? Opzioni: confermare; oppure no. Raccomandazione: confermare.", "", ""},
		"numbered questions": {"1) Quale release?\n2) Quando? Opzioni: (1) oggi (2) domani.", "", ""},
		"outside the cue":    {"Prima (1) e (2) sono fatti. Opzioni: da definire.", "", ""},
	} {
		options, advice := parseChoices(tc.text)
		labels := ""
		for _, o := range options {
			labels += o.Label
		}
		if labels != tc.labels || advice != tc.advice {
			t.Errorf("%s: labels %q advice %q", name, labels, advice)
		}
	}
	options, _ := parseChoices("Opzioni: (1) riavviare, poi controllare; (2) attendere. Raccomandazione: 1.")
	if len(options) != 2 || options[0].Text != "riavviare, poi controllare" || options[1].Text != "attendere." {
		t.Errorf("option texts = %+v", options)
	}
}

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
