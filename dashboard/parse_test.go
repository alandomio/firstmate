package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func fixture(t *testing.T, name string) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("testdata", name))
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}

func TestParseTable(t *testing.T) {
	rows, err := parseTable(fixture(t, "list.toon"))
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 8 {
		t.Fatalf("rows = %d", len(rows))
	}
	byID := map[string]map[string]string{}
	for _, r := range rows {
		byID[r["id"]] = r
	}
	if got := byID["SW-1"]["body"]; !strings.Contains(got, "target: 2026-12-10\ncommitment: riunione di esempio") {
		t.Errorf("multi-line body = %q", got)
	}
	it := itemFrom(MainHome, false, byID["SW-3"])
	if !strings.HasPrefix(it.Title, `Leggere il backlog, con virgole e "virgolette"`) || !strings.HasSuffix(it.Title, "…") {
		t.Errorf("truncated title = %q", it.Title)
	}
	if got := itemFrom(MainHome, false, byID["SW-4"]).BlockedBy; len(got) != 1 || got[0] != "SW-3" {
		t.Errorf("blocked by = %v", got)
	}
	if got := itemFrom(MainHome, false, byID["SW-8"]).Links; len(got) != 1 || got[0] != (Link{"pr", "https://github.com/example/demo/pull/7"}) {
		t.Errorf("links = %v", got)
	}
}

func TestParseTableRefusesShortOrForeignOutput(t *testing.T) {
	for _, out := range []string{"tasks[2]{id,state}:\n  a,queued\n", "error: nope\n", `tasks[1]{id,title}:` + "\n" + `  a,"open`} {
		if rows, err := parseTable(out); err == nil {
			t.Errorf("%q accepted: %v", out, rows)
		}
	}
	rows, err := parseTable("count: 0\ntasks: 0 tasks in this backlog\n")
	if err != nil || len(rows) != 0 {
		t.Errorf("empty backlog: %v %v", rows, err)
	}
}

func TestParseObject(t *testing.T) {
	obj, err := parseObject(fixture(t, "show.toon"))
	if err != nil {
		t.Fatal(err)
	}
	if obj["id"] != "SW-3" || !strings.Contains(obj["title"], "troncato nella lista") || !strings.Contains(obj["body"], "## Criteri\nPrima riga.") {
		t.Errorf("object = %q", obj)
	}
}

func TestParseKeys(t *testing.T) {
	keys, rest := parseKeys("Decisione: la riga citata era\r\ntarget: 2020-01-01\nParent:  `SW-2`\n  parent: indented\ntarget: 2026-12-10 (confermata)\ncommitment: riunione: lunedì\ntickets: T-1, T-2\ntesto")
	if keys.Parent != "SW-2" || keys.Commitment != "riunione: lunedì" || keys.Tickets != "T-1, T-2" {
		t.Errorf("keys = %+v", keys)
	}
	if got := keys.Target.Format(time.DateOnly); got != "2026-12-10" {
		t.Errorf("target = %s, the last line must win", got)
	}
	if rest != "Decisione: la riga citata era\n  parent: indented\ntesto" {
		t.Errorf("rest = %q", rest)
	}
	if keys, _ := parseKeys("target: presto"); !keys.Target.IsZero() {
		t.Errorf("unreadable date = %v", keys.Target)
	}
}

func TestPlanHierarchyProgressAndRisk(t *testing.T) {
	now := time.Date(2026, 12, 5, 10, 0, 0, 0, time.Local)
	p := buildPlan(fixtureSnapshot(now).Items)
	if len(p.Epics) != 1 || p.Epics[0].ID != "SW-1" {
		t.Fatalf("epics = %+v", p.Epics)
	}
	epic := p.Epics[0]
	if done, total := epic.Progress(); done != 1 || total != 4 {
		t.Errorf("progress = %d/%d", done, total)
	}
	if got := epic.Risk(now); got != "3 task aperti, 5 giorni alla data" {
		t.Errorf("risk = %q", got)
	}
	if got := epic.Risk(now.AddDate(0, 0, -30)); got != "" {
		t.Errorf("risk far from the date = %q", got)
	}
	if got := epic.Risk(now.AddDate(0, 0, 8)); got != "3 task aperti, data passata da 3 giorni" {
		t.Errorf("overdue = %q", got)
	}
	if len(epic.Children) != 1 || len(epic.Children[0].Children) != 4 {
		t.Errorf("tree = %+v", epic.Children)
	}
	if len(p.Roadmap) != 1 {
		t.Errorf("roadmap = %d", len(p.Roadmap))
	}
	if len(p.Loose) != 1 || p.Loose[0].ID != "SW-10" {
		t.Errorf("a task with an unknown parent must stay visible: %+v", p.Loose)
	}
}

func TestPlanIgnoresParentCycles(t *testing.T) {
	p := buildPlan([]Item{
		{ID: "a", Kind: "story", State: "queued", Body: "parent: b"},
		{ID: "b", Kind: "story", State: "queued", Body: "parent: a"},
	})
	if len(p.Loose) != 2 {
		t.Fatalf("loose = %d", len(p.Loose))
	}
}

func TestBoardColumnsAndStrip(t *testing.T) {
	now := time.Date(2026, 12, 5, 10, 0, 0, 0, time.Local)
	board := buildBoard(fixtureSnapshot(now), "", "", now)
	where := map[string]string{}
	for _, c := range board.Columns {
		for _, card := range c.Cards {
			where[card.ID] = c.Key
		}
	}
	want := map[string]string{
		"SW-3": colActive, "SW-4": colBlocked, "SW-5": colWaiting, "SW-6": colReview,
		"SW-7": colReady, "SW-8": colClosed, "SW-10": colReady,
		// In flight with no worker: "Da chiudere"; with an unreadable worker: still "In corso".
		"SW-13": colToClose, "SW-14": colActive,
	}
	for id, col := range want {
		if where[id] != col {
			t.Errorf("%s in %q, want %q", id, where[id], col)
		}
	}
	for _, id := range []string{"SW-1", "SW-2", "SW-9"} {
		if where[id] != "" {
			t.Errorf("%s must not be on the board, found in %q", id, where[id])
		}
	}
	if len(board.Strip) != 1 || board.Strip[0].ID != "pulizia" {
		t.Errorf("strip = %+v", board.Strip)
	}
}

func TestBoardCapKeepsCardsWithRuns(t *testing.T) {
	snap := &Snapshot{}
	for i := range columnCap + 5 {
		id := "t" + strings.Repeat("x", i+1)
		snap.Items = append(snap.Items, Item{Home: MainHome, ID: id, State: "queued"})
		snap.Runs = append(snap.Runs, Run{Home: MainHome, ID: id, State: "unknown"})
	}
	snap.Items = append(snap.Items, Item{Home: MainHome, ID: "plain", State: "queued"})
	ready := buildBoard(snap, "", "", time.Now()).Columns[0]
	if ready.Total != columnCap+6 || len(ready.Cards) != columnCap+5 {
		t.Errorf("capped = %d of %d", len(ready.Cards), ready.Total)
	}
	if all := buildBoard(snap, "", colReady, time.Now()).Columns[0]; len(all.Cards) != all.Total {
		t.Errorf("expanded = %d of %d", len(all.Cards), all.Total)
	}
}

func TestReadHomes(t *testing.T) {
	home := t.TempDir()
	write(t, home, "data/secondmates.md", "- app - Owns the app (all of it) end to end. (home: /srv/app; scope: x (y); projects: p)\n"+
		"- far - Standby. (host: box; root: /r; home: /r/far; scope: x; projects: p)\n"+
		"- broken - nothing here\n")
	homes, warnings := readHomes(home)
	want := []Home{{Name: MainHome, Path: home}, {Name: "app", Path: "/srv/app"}, {Name: "far", Path: "/r/far", Remote: "box"}}
	if len(homes) != len(want) {
		t.Fatalf("homes = %+v", homes)
	}
	for i := range want {
		if homes[i] != want[i] {
			t.Errorf("home %d = %+v, want %+v", i, homes[i], want[i])
		}
	}
	if len(warnings) != 1 || !strings.Contains(warnings[0], "broken") {
		t.Errorf("warnings = %v", warnings)
	}
}

func TestTailscaleAddress(t *testing.T) {
	answer := func(out string, err error) func() ([]byte, error) {
		return func() ([]byte, error) { return []byte(out), err }
	}
	addr, err := tailscaleAddress(answer("100.92.1.2\n", nil))
	if err != nil || addr.String() != "100.92.1.2" {
		t.Errorf("addr = %v %v", addr, err)
	}
	for _, out := range []string{"", "0.0.0.0", "127.0.0.1", "192.168.1.5", "fd7a::1"} {
		if addr, err := tailscaleAddress(answer(out, nil)); err == nil {
			t.Errorf("%q accepted as %v", out, addr)
		}
	}
	if _, err := tailscaleAddress(answer("100.92.1.2", errors.New("down"))); err == nil {
		t.Error("a failed command must refuse")
	}
}
