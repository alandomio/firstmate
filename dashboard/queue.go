package main

// The "Serve te" queue: every open captain decision of every local home, built
// from backlog items held for the captain and from the open decision keys that
// bin/fm-classify-lib.sh folds out of the status logs.

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
)

// staleAfter separates old cards from recent ones.
const staleAfter = 7 * 24 * time.Hour

// Decision is one still-open needs-decision or blocked key of a status log.
type Decision struct {
	Home, Task, Key, Verb, Note string
	Project                     string
	Opened                      time.Time
	Gone                        bool // the task has no record left to deliver an answer to
}

// Option is one choice parsed from a card's text.
type Option struct{ Label, Text string }

// Ask is one entry of the queue. ID is stable across reads.
type Ask struct {
	ID, Home, Task, Key string // Key is empty for a backlog hold
	Verb                string // needs-decision, blocked or hold
	Kind                string // backlog kind of a hold
	Code, Title         string
	Project             string
	Question, Context   string
	Options             []Option
	Recommendation      string
	URLs                []string
	Opened              time.Time
	Until               string // deferral date still in the future
	Gone                bool
}

// Hold reports whether the card is a backlog item held for the captain.
func (c Ask) Hold() bool { return c.Verb == "hold" }

// Release reports whether answering must keep the held item open: only a row
// that exists just to carry the question is closed by its answer.
func (c Ask) Release() bool { return c.Hold() && c.Kind != "captain" }

// Version changes whenever the question does, so an answer typed against an
// older text is refused.
func (c Ask) Version() string {
	sum := sha256.Sum256([]byte(c.ID + "\x00" + c.Verb + "\x00" + c.Question + "\x00" + c.Context))
	return hex.EncodeToString(sum[:8])
}

type Queue struct {
	Recent, Old, Deferred []Ask
}

func (q Queue) Total() int { return len(q.Recent) + len(q.Old) + len(q.Deferred) }

func (q Queue) all() []Ask { return slices.Concat(q.Recent, q.Old, q.Deferred) }

var (
	holdStamp = regexp.MustCompile(`(?m)^Captain hold set: (\S+)\n?`)
	relayKey  = regexp.MustCompile(`^captain-hold-(.+)-\d+$`)
	anyURL    = regexp.MustCompile(`https?://[^\s<>"'()\[\]]+`)
)

// buildQueue returns the open cards, newest first. A secondmate relays its own
// holds into the main home's status logs; such a relay is dropped when the
// hold itself is already a card.
func buildQueue(snap *Snapshot, decisions []Decision, now time.Time) Queue {
	today := now.Format(time.DateOnly)
	var cards []Ask
	held := map[string]bool{}
	repo := map[string]string{}
	for _, it := range snap.Items {
		repo[it.Home+"/"+it.ID] = it.Repo
		if it.State == "done" || it.Archived || it.HoldKind != "captain" {
			continue
		}
		held[it.Home+"/"+it.ID] = true
		cards = append(cards, holdCard(it, today))
	}
	for _, d := range decisions {
		if m := relayKey.FindStringSubmatch(d.Key); m != nil && held[d.Task+"/"+m[1]] {
			continue
		}
		c := Ask{
			ID: "s:" + d.Home + ":" + d.Task + ":" + d.Key, Home: d.Home, Task: d.Task, Key: d.Key,
			Verb: d.Verb, Code: d.Task, Question: d.Note, Opened: d.Opened, Gone: d.Gone,
			Project: d.Project,
		}
		if d.Key != "default" {
			c.Code = d.Key
		}
		if p := repo[d.Home+"/"+d.Task]; p != "" {
			c.Project = p
		}
		cards = append(cards, c)
	}
	sort.SliceStable(cards, func(i, j int) bool {
		if !cards[i].Opened.Equal(cards[j].Opened) {
			return cards[i].Opened.After(cards[j].Opened)
		}
		return cards[i].ID < cards[j].ID
	})
	var q Queue
	for _, c := range cards {
		text := c.Question + "\n" + c.Context
		c.Options, c.Recommendation = parseChoices(c.Question)
		if c.Options == nil {
			c.Options, c.Recommendation = parseChoices(c.Context)
		}
		for _, u := range anyURL.FindAllString(text, -1) {
			if u = strings.TrimRight(u, ".,;:"); !slices.Contains(c.URLs, u) && webURL(u) != "" {
				c.URLs = append(c.URLs, u)
			}
		}
		if c.Title == "" {
			c.Title = excerpt(c.Question, 160)
		}
		switch {
		case c.Until != "":
			q.Deferred = append(q.Deferred, c)
		case !c.Opened.IsZero() && now.Sub(c.Opened) > staleAfter:
			q.Old = append(q.Old, c)
		default:
			q.Recent = append(q.Recent, c)
		}
	}
	return q
}

func holdCard(it Item, today string) Ask {
	c := Ask{
		ID: "h:" + it.Home + ":" + it.ID, Home: it.Home, Task: it.ID, Verb: "hold", Kind: it.Kind,
		Code: it.ID, Title: it.Title, Project: it.Repo,
		Question: it.HoldReason, Context: strings.TrimSpace(holdStamp.ReplaceAllString(it.Body, "")),
	}
	for _, l := range it.Links {
		c.Context = strings.TrimSpace(c.Context + "\n" + l.URL)
	}
	if c.Question == "" {
		c.Question = it.Title
	}
	if m := holdStamp.FindStringSubmatch(it.Body); m != nil {
		c.Opened, _ = time.Parse(time.RFC3339, m[1])
	}
	if c.Opened.IsZero() {
		c.Opened, _ = time.ParseInLocation(time.DateOnly, it.Created, time.Local)
	}
	if it.HoldUntil > today {
		c.Until = it.HoldUntil
	}
	return c
}

func excerpt(s string, n int) string {
	s = strings.Join(strings.Fields(s), " ")
	if r := []rune(s); len(r) > n {
		return string(r[:n]) + "…"
	}
	return s
}

var (
	numbered  = regexp.MustCompile(`\(([1-9]|[A-Ha-h])\)\s`)
	spelled   = regexp.MustCompile(`\b(?:Opzione|Option|opzione|option) ([1-9]|[A-H])\s*[:)-]\s`)
	choiceCue = regexp.MustCompile(`(?i)\b(opzioni|options|scelte)\b`)
	advice    = regexp.MustCompile(`(?i)\b(raccomandazione|raccomando|raccomandata:|consiglio:|recommendation|recommended:)`)
	question  = regexp.MustCompile(`(?m)(?:^|[.?] )\s*(?:Q\d+\b|[1-9]\) )`)
	afterList = regexp.MustCompile(`(?i)\b(raccomandazione|raccomando|consiglio:|recommendation|link:|report:|rapporto:|if nobody decides|se nessuno decide)`)
)

// parseChoices finds one unambiguous list of options and the recommendation.
// It returns no options when the text holds none, several lists or several
// questions: one button would then close questions it does not answer, so such
// a card is answered in free text.
func parseChoices(text string) ([]Option, string) {
	if several(text) {
		return nil, ""
	}
	var recommendation string
	if loc := advice.FindStringIndex(text); loc != nil {
		recommendation = text[loc[0]:]
		for _, end := range []string{" Link:", " Report:", " Rapporto:", "\n\n"} {
			recommendation, _, _ = strings.Cut(recommendation, end)
		}
		recommendation = strings.TrimSpace(recommendation)
	}
	marks := spelled.FindAllStringSubmatchIndex(text, -1)
	if !sequence(text, marks) {
		cue := choiceCue.FindStringIndex(text)
		if cue == nil {
			return nil, recommendation
		}
		marks = nil
		for _, m := range numbered.FindAllStringSubmatchIndex(text, -1) {
			if m[0] >= cue[1] {
				marks = append(marks, m)
			}
		}
		// Anything after the recommendation refers to the options, it adds none.
		if loc := advice.FindStringIndex(text[cue[1]:]); loc != nil {
			marks = slices.DeleteFunc(marks, func(m []int) bool { return m[0] >= cue[1]+loc[0] })
		}
		if !sequence(text, marks) {
			return nil, recommendation
		}
	}
	options := make([]Option, len(marks))
	for i, m := range marks {
		end := len(text)
		if i+1 < len(marks) {
			end = marks[i+1][0]
		}
		body := text[m[1]:end]
		if loc := afterList.FindStringIndex(body); loc != nil {
			body = body[:loc[0]]
		}
		body, _, _ = strings.Cut(body, "\n\n")
		options[i] = Option{Label: text[m[2]:m[3]], Text: strings.Trim(strings.TrimSpace(body), ",;")}
		if options[i].Text == "" {
			return nil, recommendation
		}
	}
	return options, recommendation
}

// several reports whether the text asks more than one thing: two option or
// recommendation headings, or two numbered questions opening sentences.
func several(text string) bool {
	if len(choiceCue.FindAllString(text, 2)) > 1 || len(advice.FindAllString(text, 2)) > 1 {
		return true
	}
	// A numbered list right under an options heading is the options themselves.
	head := text
	if cue := choiceCue.FindStringIndex(text); cue != nil {
		head = text[:cue[0]]
	}
	return len(question.FindAllString(head, 2)) > 1
}

// sequence reports whether the markers read 1, 2, 3 or A, B, C, at least two.
func sequence(text string, marks [][]int) bool {
	if len(marks) < 2 {
		return false
	}
	first := text[marks[0][2]]
	if first != '1' && first != 'A' && first != 'a' {
		return false
	}
	for i, m := range marks {
		if text[m[2]] != first+byte(i) {
			return false
		}
	}
	return true
}

// openFold prints the open decisions of one status log. The fold itself belongs
// to bin/fm-classify-lib.sh.
const openFold = `. "$1/bin/fm-classify-lib.sh" && status_open_decisions "$2"`

// parentChannel names the status file of a home that is its outbound channel to
// a parent and so holds none of its own decisions.
const parentChannel = `. "$1/bin/fm-classify-lib.sh" && status_scan_parent_channel_exclude "$2"`

type foldedLog struct {
	version   string
	decisions []Decision
}

// Decisions reads the open decision keys of every local home. A log is folded
// again only when it or its task record changed, because folding a long one
// takes tens of seconds.
func (s *Source) Decisions(ctx context.Context, homes []Home) ([]Decision, []string) {
	type log struct {
		home Home
		path string
	}
	var logs []log
	var warnings []string
	for _, h := range homes {
		if h.Remote != "" {
			continue
		}
		state := filepath.Join(h.Path, "state")
		paths, err := filepath.Glob(filepath.Join(state, "*.status"))
		if err != nil || len(paths) == 0 {
			continue
		}
		excluded, err := runFor(ctx, foldTimeout, h.Path, homeEnv(h.Path), "bash", "-c", parentChannel, "_", s.Root, state)
		if err != nil {
			warnings = append(warnings, h.Name+": decisioni aperte non lette: "+err.Error())
			continue
		}
		for _, p := range paths {
			info, err := os.Lstat(p)
			if err == nil && info.Mode().IsRegular() && p != strings.TrimSpace(excluded) {
				logs = append(logs, log{h, p})
			}
		}
	}
	found := make([][]Decision, len(logs))
	errs := make([]error, len(logs))
	forEach(foldWidth, len(logs), func(i int) {
		found[i], errs[i] = s.foldLog(ctx, logs[i].home, logs[i].path)
	})
	var out []Decision
	for i := range logs {
		out = append(out, found[i]...)
		if errs[i] != nil {
			warnings = append(warnings, logs[i].home.Name+": decisioni di "+filepath.Base(logs[i].path)+" non lette: "+errs[i].Error())
		}
	}
	return out, warnings
}

func (s *Source) foldLog(ctx context.Context, h Home, path string) ([]Decision, error) {
	version, err := fileVersion(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	metaPath := strings.TrimSuffix(path, ".status") + ".meta"
	metaVersion, _ := fileVersion(metaPath)
	version += "\x00" + metaVersion
	s.mu.Lock()
	cached, ok := s.folds[path]
	s.mu.Unlock()
	if ok && cached.version == version {
		return cached.decisions, nil
	}
	out, err := runFor(ctx, foldTimeout, h.Path, homeEnv(h.Path), "bash", "-c", openFold, "_", s.Root, path)
	if err != nil {
		return nil, err
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	metaRaw, metaErr := os.ReadFile(metaPath)
	meta := parseMeta(string(metaRaw))
	task := strings.TrimSuffix(filepath.Base(path), ".status")
	project := ""
	switch {
	case meta["kind"] == "secondmate":
		project = task
	case meta["project"] != "":
		project = filepath.Base(meta["project"])
	}
	var decisions []Decision
	for _, line := range strings.Split(out, "\n") {
		fields := strings.SplitN(line, "\t", 3)
		if len(fields) != 3 {
			continue
		}
		d := Decision{Home: h.Name, Task: task, Key: fields[0], Verb: fields[1], Note: fields[2], Project: project, Gone: metaErr != nil}
		d.Opened = openedAt(string(raw), d.Key)
		decisions = append(decisions, d)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.folds == nil {
		s.folds = map[string]foldedLog{}
	}
	s.folds[path] = foldedLog{version, decisions}
	return decisions, nil
}

var (
	atStamp  = regexp.MustCompile(`\[at=(\d+)\]`)
	keyStamp = regexp.MustCompile(`\[key=([^\]]*)\]`)
	openVerb = regexp.MustCompile(`^\s*(needs-decision|blocked)\b`)
)

// openedAt dates a key the fold reported open, from the last line that opened
// it. It decides nothing about what is open.
func openedAt(log, key string) time.Time {
	var at time.Time
	for _, line := range strings.Split(log, "\n") {
		if !openVerb.MatchString(line) {
			continue
		}
		got := "default"
		if m := keyStamp.FindStringSubmatch(line); m != nil {
			got = m[1]
		}
		if got != key {
			continue
		}
		at = time.Time{}
		if m := atStamp.FindStringSubmatch(line); m != nil {
			if n, err := strconv.ParseInt(m[1], 10, 64); err == nil {
				at = time.Unix(n, 0)
			}
		}
	}
	return at
}
