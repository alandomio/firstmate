package main

import (
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const sampleCard = `{"format":"fm-decision-card/v1","code":"Q7","project":"demo","question":"Should the nightly job run?","context":"Merged but off.","options":[{"id":"A","label":"Every night","text":"run and publish","consequence":"may learn mistakes"},{"id":"B","label":"Collect only","text":"run and wait for approval","consequence":"costs review time"}],"recommended":"B","reason":"answers are still unproven","links":["https://example.test/mr/707"],"urgent":true}`

func TestParseCard(t *testing.T) {
	c, err := parseCard([]byte(sampleCard))
	if err != nil || c.Recommended != "B" || len(c.Options) != 2 || !c.Urgent {
		t.Fatalf("card = %+v, %v", c, err)
	}
	for name, raw := range map[string]string{
		"unknown field":    strings.Replace(sampleCard, `"urgent":true`, `"urgent":true,"notes":"x"`, 1),
		"wrong format":     strings.Replace(sampleCard, "fm-decision-card/v1", "v0", 1),
		"one option":       `{"format":"fm-decision-card/v1","question":"q","options":[{"id":"A","label":"a"}],"recommended":"A"}`,
		"ids out of order": strings.Replace(sampleCard, `"id":"B"`, `"id":"C"`, 1),
		"no such option":   strings.Replace(sampleCard, `"recommended":"B"`, `"recommended":"D"`, 1),
		"not json":         "Opzioni: A si; B no",
	} {
		if _, err := parseCard([]byte(raw)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestQueueRendersCardsFromFields(t *testing.T) {
	home := t.TempDir()
	cardPath := filepath.Join(home, "data", "crew", "decisions", "k1.json")
	write(t, home, "data/crew/decisions/k1.json", sampleCard)
	outside := filepath.Join(t.TempDir(), "k2.json")
	if err := os.WriteFile(outside, []byte(sampleCard), 0o600); err != nil {
		t.Fatal(err)
	}
	snap := &Snapshot{Taken: testNow, Homes: []Home{{Name: MainHome, Path: home}}, Items: []Item{{
		Home: MainHome, ID: "held", State: "queued", Kind: "captain", Title: "T held", HoldKind: "captain", Held: true,
		HoldReason: "rendered text, Opzioni: (1) x (2) y",
		Body:       "Captain hold set: 2026-12-06T10:00:00Z\nDecision card: " + sampleCard,
	}}}
	q := buildQueue(snap, []Decision{
		{Home: MainHome, Task: "crew", Key: "k1", Verb: "needs-decision", Note: "card=" + cardPath + " Should the nightly job run?", Opened: testNow.Add(-time.Hour)},
		{Home: MainHome, Task: "crew", Key: "k2", Verb: "needs-decision", Note: "card=" + outside + " outside every home", Opened: testNow.Add(-2 * time.Hour)},
	}, testNow)
	byID := map[string]Ask{}
	for _, c := range q.all() {
		byID[c.ID] = c
	}
	for _, id := range []string{"h:principale:held", "s:principale:crew:k1"} {
		c := byID[id]
		// The card's own code is not in the register, so the card shows none.
		if c.Decision == nil || c.Code != "" || c.Title != "Should the nightly job run?" || len(c.Options) != 2 ||
			c.Options[1].Title != "Collect only" || c.Options[1].Consequence != "costs review time" || !c.Options[1].Recommended ||
			c.Options[0].Recommended || c.Recommendation != "Consiglio B: answers are still unproven" ||
			len(c.URLs) != 1 || c.ShownContext != "Merged but off." {
			t.Errorf("%s = %+v", id, c)
		}
		if got, err := answerText(posted("opzione-B"), c); err != nil || got != "opzione B · Collect only" {
			t.Errorf("%s answer = %q, %v", id, got, err)
		}
	}
	if c := byID["s:principale:crew:k2"]; c.Decision != nil {
		t.Errorf("a card outside every home's data was read: %+v", c)
	}
}

func posted(action string) *http.Request {
	r := httptest.NewRequest(http.MethodPost, answerPath, strings.NewReader(url.Values{"azione": {action}}.Encode()))
	r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	return r
}
