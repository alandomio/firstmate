package main

// Read-only view of a task's validation run, through the no-mistakes CLI:
// `axi status` for the run and its steps, `axi rounds` for the review rounds.

import (
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// Step is one pipeline step of a run.
type Step struct {
	Name, Status string
	Findings     int
	Duration     time.Duration
}

// Round is one review round and the number of findings it reported.
type Round struct{ Number, Findings int }

// Pipeline is the validation run of one task.
type Pipeline struct {
	Home, Task     string
	RunID, Status  string
	PR             string
	Current        string // the step the run is on, "" once it has finished
	Steps          []Step
	Rounds         []Round
	RoundsUnread   bool
	ReviewFindings int
}

var (
	runIDMention = regexp.MustCompile(`\b(?:nm-|run[ =])(01[0-9A-Z]{24})\b`)
	stepsHeader  = regexp.MustCompile(`^  steps\[\d+\]\{([^}]*)\}:$`)
)

// Pipeline returns the run of the task recorded in home, or nil when the task
// has none. The run is the one of the task's branch in its worktree; once the
// worktree has moved on, the last run id its status log names.
func (s *Source) Pipeline(ctx context.Context, home Home, task string) (*Pipeline, error) {
	raw, err := os.ReadFile(filepath.Join(home.Path, "state", task+".meta"))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	meta := parseMeta(string(raw))
	if meta["remote_host"] != "" || meta["kind"] == "secondmate" {
		return nil, nil
	}
	status, err := os.ReadFile(filepath.Join(home.Path, "state", task+".status"))
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	var mentioned string
	if all := runIDMention.FindAllStringSubmatch(string(status), -1); all != nil {
		mentioned = all[len(all)-1][1]
	}
	dir := meta["worktree"]
	if info, err := os.Stat(dir); dir == "" || err != nil || !info.IsDir() {
		dir = meta["project"]
	}
	if dir == "" || meta["mode"] != "no-mistakes" && mentioned == "" {
		return nil, nil
	}
	env := homeEnv(home.Path)
	nm := func(args ...string) (string, error) {
		return runFor(ctx, 20*time.Second, dir, env, "no-mistakes", args...)
	}

	out, err := nm("axi", "status")
	if err != nil {
		return nil, err
	}
	p := parseRun(out)
	if p == nil || meta["branch"] != "" && p.branch != meta["branch"] {
		if mentioned == "" {
			return nil, nil
		}
		if out, err = nm("axi", "status", "--run", mentioned); err != nil {
			return nil, err
		}
		if p = parseRun(out); p == nil {
			return nil, errors.New("risposta di no-mistakes non riconosciuta")
		}
	}
	v := &p.Pipeline
	v.Home, v.Task = home.Name, task
	if v.PR == "" {
		v.PR = meta["pr"]
	}
	out, err = nm("axi", "rounds", "--run", v.RunID, "--step", "review", "--json")
	if err == nil {
		v.Rounds, err = parseRounds(out)
	}
	v.RoundsUnread = err != nil
	for _, r := range v.Rounds {
		v.ReviewFindings += r.Findings
	}
	return v, nil
}

type parsedRun struct {
	Pipeline
	branch string
}

// parseRun reads the run block of `axi status`, which is headed other_branch_run
// when the run asked for belongs to another branch. It returns nil without one.
func parseRun(out string) *parsedRun {
	var p parsedRun
	var inRun bool
	var cols []string
	for _, line := range strings.Split(out, "\n") {
		if !strings.HasPrefix(line, " ") {
			inRun = line == "run:" || line == "other_branch_run:"
			cols = nil
			continue
		}
		if !inRun {
			continue
		}
		if strings.HasPrefix(line, "    ") {
			if cols == nil {
				continue
			}
			values, err := splitRow(line[4:])
			if err != nil || len(values) != len(cols) {
				continue
			}
			var step Step
			for i, c := range cols {
				switch c {
				case "step":
					step.Name = values[i]
				case "status":
					step.Status = values[i]
				case "findings":
					step.Findings, _ = strconv.Atoi(values[i])
				case "duration_ms":
					ms, _ := strconv.Atoi(values[i])
					step.Duration = (time.Duration(ms) * time.Millisecond).Round(time.Second)
				}
			}
			p.Steps = append(p.Steps, step)
			continue
		}
		cols = nil
		if m := stepsHeader.FindStringSubmatch(line); m != nil {
			cols = strings.Split(m[1], ",")
			continue
		}
		key, value, ok := strings.Cut(strings.TrimSpace(line), ": ")
		if !ok {
			continue
		}
		value, _, err := readValue(value, false)
		if err != nil {
			continue
		}
		switch key {
		case "id":
			p.RunID = value
		case "branch":
			p.branch = value
		case "status":
			p.Status = value
		case "pr":
			p.PR = value
		}
	}
	if p.RunID == "" {
		return nil
	}
	for _, step := range p.Steps {
		if step.Status != "completed" && step.Status != "skipped" && step.Status != "pending" {
			p.Current = step.Name
			break
		}
	}
	return &p
}

func parseRounds(out string) ([]Round, error) {
	var doc struct {
		Rounds []struct {
			Round    int               `json:"round"`
			Findings []json.RawMessage `json:"findings"`
		} `json:"rounds"`
	}
	if err := json.Unmarshal([]byte(out), &doc); err != nil {
		return nil, err
	}
	rounds := make([]Round, len(doc.Rounds))
	for i, r := range doc.Rounds {
		rounds[i] = Round{r.Round, len(r.Findings)}
	}
	return rounds, nil
}
