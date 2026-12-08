package main

// Loads fixture homes through the real tasks-axi, so a change in its output
// format fails here. Only fm-crew-state.sh is replaced.

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func write(t *testing.T, root, name, content string) {
	t.Helper()
	path := filepath.Join(root, name)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o755); err != nil {
		t.Fatal(err)
	}
}

// tree returns every file under dir with its content, to prove nothing changed.
func tree(t *testing.T, dir string) map[string]string {
	t.Helper()
	files := map[string]string{}
	err := filepath.Walk(dir, func(path string, info os.FileInfo, err error) error {
		if err != nil || info.IsDir() {
			return err
		}
		raw, err := os.ReadFile(path)
		files[path] = string(raw)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return files
}

func TestLoadFixtureHomes(t *testing.T) {
	if _, err := exec.LookPath("tasks-axi"); err != nil {
		if os.Getenv("CI") != "" {
			t.Fatal("tasks-axi must be installed in CI")
		}
		t.Skip("tasks-axi is not installed")
	}
	root, home, mate := t.TempDir(), t.TempDir(), t.TempDir()
	if err := os.CopyFS(filepath.Join(root, "bin"), os.DirFS("../bin")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "bin", "fm-crew-state.sh"),
		[]byte("#!/bin/sh\necho \"state: working · source: pane · fixture $1\"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	write(t, home, "data/backlog.md", fixture(t, "backlog.fixture"))
	write(t, home, "data/done-archive.md", fixture(t, "done-archive.fixture"))
	write(t, home, "data/secondmates.md", "- app - App. (home: "+mate+"; scope: app; projects: app)\n"+
		"- far - Far. (host: box; root: /r; home: /r/far; scope: x; projects: p)\n")
	write(t, home, "state/SW-6.meta", "kind=ship\nharness=claude\nmodel=sonnet\nproject=/x/demo\npr=https://github.com/example/demo/pull/8\nspawn_gen=s1796466532.1.2\n")
	write(t, home, "state/SW-6.status", "working [at=1796466700]: avvio\ndone [at=1796466800] [key=a]: MR pronta\n")
	write(t, home, "state/app.meta", "kind=secondmate\nhome="+mate+"\n")
	write(t, home, "state/far.meta", "kind=ship\nremote_host=box\n")
	write(t, mate, "data/backlog.md", fixture(t, "mate-backlog.fixture"))
	write(t, mate, "state/AN-1.meta", "kind=ship\nharness=codex\n")
	// An inherited override must not redirect the read to another backlog.
	t.Setenv("FM_DATA_OVERRIDE", filepath.Join(mate, "data"))
	before := []map[string]string{tree(t, home), tree(t, mate)}

	source := &Source{Root: root, Home: home}
	snap := source.Load(context.Background())
	if len(snap.Warnings) != 0 {
		t.Fatalf("warnings: %v", snap.Warnings)
	}
	items := map[string]Item{}
	for _, it := range snap.Items {
		items[it.Home+"/"+it.ID] = it
	}
	if len(items) != 11 {
		t.Errorf("items = %d: %v", len(items), items)
	}
	// A cut body keeps its excerpt, and its key lines past the cut are read whole.
	long := items[MainHome+"/SW-3"]
	if !long.Cut || strings.Contains(long.Body, "truncated") || !strings.HasSuffix(long.Body, "…") {
		t.Errorf("a cut body must stay an excerpt without the hint: %+v", long)
	}
	if got := long.Labels(); strings.Join(got, ",") != "alpha,beta" {
		t.Errorf("labels past the cut = %q", got)
	}
	if k, _ := parseKeys(long.keyBody()); k.Parent != "SW-2" || k.Tickets != "T-1, T-2" {
		t.Errorf("key lines = %+v", k)
	}
	// A captain card shows its whole text.
	if held := items[MainHome+"/SW-5"]; held.Cut || !strings.HasSuffix(held.Body, "fine del contesto") {
		t.Errorf("a captain card must be read in full: %+v", held)
	}
	if old := items[MainHome+"/SW-9"]; !old.Archived || old.State != "done" || old.Closed != "2026-11-01" || old.Body != "parent: SW-2" {
		t.Errorf("archived item = %+v", old)
	}
	// A cut archived body stays an excerpt in the list, and its page reads it whole.
	archived := items[MainHome+"/SW-10"]
	if !archived.Archived || !archived.Cut || !strings.HasSuffix(archived.Body, "…") {
		t.Errorf("a cut archived body must stay an excerpt in the list: %+v", archived)
	}
	if full, err := source.FullItem(context.Background(), snap, archived); err != nil || full.Cut || !strings.HasSuffix(full.Body, "> fine della descrizione\njira-sync: fine GOP-1") {
		t.Errorf("an archived item's page must read its whole body: %+v %v", full, err)
	}
	if got := items[MainHome+"/SW-8"].Title; got != "Chiuso oggi" {
		t.Errorf("a completion link must not stay in the title: %q", got)
	}
	if held := items[MainHome+"/SW-5"]; !held.Held || held.HoldKind != "captain" || held.HoldReason != "serve una risposta" {
		t.Errorf("held item = %+v", held)
	}
	if items["app/AN-1"].State != "in_flight" {
		t.Errorf("secondmate item = %+v", items["app/AN-1"])
	}
	full, err := source.FullItem(context.Background(), snap, long)
	if err != nil || !strings.HasSuffix(full.Title, "troncato nella lista") || full.Cut || !strings.HasSuffix(full.Body, "labels: alpha, beta, alpha") {
		t.Errorf("full item = %q %v", full.Title, err)
	}
	if full, err := source.FullItem(context.Background(), snap, items[MainHome+"/SW-8"]); err != nil || full.Title != "Chiuso oggi" {
		t.Errorf("a completion link must not stay in the full title: %q %v", full.Title, err)
	}
	if len(snap.Runs) != 2 {
		t.Fatalf("runs = %+v", snap.Runs)
	}
	r := snap.Runs[0]
	if r.ID != "SW-6" || r.State != "working" || r.Detail != "fixture SW-6" || r.Note != "done: MR pronta" || r.Project != "demo" || r.Started.Unix() != 1796466532 {
		t.Errorf("run = %+v", r)
	}
	for i, dir := range []string{home, mate} {
		after := tree(t, dir)
		if len(after) != len(before[i]) {
			t.Errorf("%s: files added or removed", dir)
		}
		for path, content := range before[i] {
			if after[path] != content {
				t.Errorf("%s changed", path)
			}
		}
	}
}
