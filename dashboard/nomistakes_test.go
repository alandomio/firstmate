package main

import (
	"context"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

const axiRun = `run:
  id: "01AAAAAAAAAAAAAAAAAAAAAAAA"
  branch: fm/x
  status: running
  pr: "https://gitlab.com/o/r/-/merge_requests/8"
  findings: none
  steps[3]{step,status,findings,duration_ms}:
    intent,completed,0,122
    review,fix_review,2,157860
    test,pending,0,0
  active_steps[1]{step,status,active_for}:
    review,fix_review,24m15s
branch_sync:
  state: diverged
`

// fakeNoMistakes puts a no-mistakes on PATH that records its calls. A bare
// `axi status` answers for whatever branch the file "current" holds.
func fakeNoMistakes(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	write(t, dir, "current", axiRun)
	write(t, dir, "named", strings.Replace(axiRun, "run:\n", "current_branch: main\nother_branch_run:\n", 1))
	write(t, dir, "rounds", `{"rounds":[{"round":1,"findings":[{"id":"a"},{"id":"b"}]},{"round":2,"findings":[]}]}`)
	write(t, dir, "no-mistakes", `#!/bin/sh
echo "$*" >> '`+dir+`/calls'
case "$*" in
  'axi status') cat '`+dir+`/current' ;;
  'axi status --run '*) cat '`+dir+`/named' ;;
  'axi rounds '*) cat '`+dir+`/rounds' ;;
  *) exit 2 ;;
esac
`)
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	return dir
}

func TestPipelineReader(t *testing.T) {
	nm := fakeNoMistakes(t)
	home, tree := t.TempDir(), t.TempDir()
	h := Home{Name: MainHome, Path: home}
	write(t, home, "state/x.meta", "kind=ship\nmode=no-mistakes\nbranch=fm/x\nworktree="+tree+"\n")
	s := &Source{}
	read := func() *Pipeline {
		t.Helper()
		p, err := s.Pipeline(context.Background(), h, "x")
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	want := &Pipeline{
		Home: MainHome, Task: "x", RunID: "01AAAAAAAAAAAAAAAAAAAAAAAA", Status: "running",
		PR: "https://gitlab.com/o/r/-/merge_requests/8", Current: "review",
		Steps:  []Step{{"intent", "completed", 0, 0}, {"review", "fix_review", 2, 158 * time.Second}, {"test", "pending", 0, 0}},
		Rounds: []Round{{1, 2}, {2, 0}}, ReviewFindings: 2,
	}
	if got := read(); !reflect.DeepEqual(got, want) {
		t.Errorf("pipeline = %+v", got)
	}

	// The worktree moved to another branch: the id in the status log is read.
	write(t, nm, "current", strings.Replace(axiRun, "fm/x", "fm/other", 1))
	if got := read(); got != nil {
		t.Errorf("another branch's run was attributed: %+v", got)
	}
	write(t, home, "state/x.status", "needs-decision [key=nm-01AAAAAAAAAAAAAAAAAAAAAAAA-review]: gate\n")
	if got := read(); got == nil || got.RunID != want.RunID {
		t.Errorf("run named by the status log = %+v", got)
	}

	write(t, nm, "rounds", "error: no such run")
	if got := read(); got == nil || !got.RoundsUnread {
		t.Errorf("unreadable rounds = %+v", got)
	}

	calls, err := os.ReadFile(filepath.Join(nm, "calls"))
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range strings.Split(strings.TrimSpace(string(calls)), "\n") {
		if !strings.HasPrefix(line, "axi status") && !strings.HasPrefix(line, "axi rounds") {
			t.Errorf("the reader ran %q", line)
		}
	}

	write(t, home, "state/y.meta", "kind=scout\nworktree="+tree+"\n")
	if p, err := s.Pipeline(context.Background(), h, "y"); p != nil || err != nil {
		t.Errorf("a task without a run = %+v %v", p, err)
	}
	if p, err := s.Pipeline(context.Background(), h, "absent"); p != nil || err != nil {
		t.Errorf("a task without a record = %+v %v", p, err)
	}
}

type pipelineLoader struct{ fixedLoader }

func (pipelineLoader) Pipeline(_ context.Context, h Home, task string) (*Pipeline, error) {
	p := parseRun(axiRun)
	p.Home, p.Task, p.Rounds, p.ReviewFindings = h.Name, task, []Round{{1, 2}, {2, 0}}, 2
	return &p.Pipeline, nil
}

func TestTaskPageShowsPipeline(t *testing.T) {
	s, err := NewServer(pipelineLoader{fixedLoader{fixtureSnapshot(testNow)}}, []string{"100.64.0.1"})
	if err != nil {
		t.Fatal(err)
	}
	r := httptest.NewRequest("GET", "/task/principale/SW-3", nil)
	r.Host = "100.64.0.1"
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, r)
	for _, want := range []string{"Verifica no-mistakes", "Passo attuale: <b>review</b>", "Giri di revisione: 2", "2 rilievi in tutto", "attende risposta", "MR !8"} {
		if !strings.Contains(w.Body.String(), want) {
			t.Errorf("missing %q", want)
		}
	}
}
