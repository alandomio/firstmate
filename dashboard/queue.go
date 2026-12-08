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

// Ask is one entry of the queue. ID is stable across reads.
type Ask struct {
	ID, Home, Task, Key string // Key is empty for a backlog hold
	Verb                string // needs-decision, blocked or hold
	Kind                string // backlog kind of a hold
	Code, Title         string // Code is the captain-facing code (Q12), empty when none was assigned
	Project             string
	Question, Context   string
	Options             []Option
	Recommendation      string
	// ShownQuestion and ShownContext are the texts as the card shows them:
	// without the options and recommendation, which have their own rows.
	ShownQuestion, ShownContext string
	// Decision is the strict decision card the question carries, if any; its
	// fields then replace everything parsed from free text.
	Decision *DecisionCard
	cardRaw  string
	URLs     []string
	// Advice is the recommendation as the card shows it: "Consiglio A: ...".
	Advice Advice
	// Ticket is a tracker key the question names, shown as the link to the task.
	Ticket string
	Opened time.Time
	Until  string // deferral date still in the future
	Gone   bool
}

// Advice is a recommendation split into the option it names and its reason.
type Advice struct{ Label, Text string }

// Urgent reports whether waiting costs something today.
func (c Ask) Urgent() bool { return c.Decision != nil && c.Decision.Urgent }

// Captain reports whether the card is a decision for the captain, rather than
// a worker's block or request relayed from its status log: a hold, a decision
// card, or a question firstmate gave a code in the register.
func (c Ask) Captain() bool { return c.Hold() || c.Decision != nil || c.Code != "" }

// Name is how a notice refers to the card: its code, else its title.
func (c Ask) Name() string {
	if c.Code != "" {
		return c.Code
	}
	return excerpt(c.Title, 60)
}

// Hold reports whether the card is a backlog item held for the captain.
func (c Ask) Hold() bool { return c.Verb == "hold" }

// Release reports whether answering must keep the held item open: only a row
// that exists just to carry the question is closed by its answer.
func (c Ask) Release() bool { return c.Hold() && c.Kind != "captain" }

// Version changes whenever the question does, so an answer typed against an
// older text is refused.
func (c Ask) Version() string {
	sum := sha256.Sum256([]byte(c.ID + "\x00" + c.Verb + "\x00" + c.Question + "\x00" + c.Context + "\x00" + c.cardRaw))
	return hex.EncodeToString(sum[:8])
}

type Queue struct {
	Recent, Old, Deferred []Ask
}

func (q Queue) Total() int { return len(q.Recent) + len(q.Old) + len(q.Deferred) }

func (q Queue) all() []Ask { return slices.Concat(q.Recent, q.Old, q.Deferred) }

var (
	holdStamp = regexp.MustCompile(`(?m)^Captain hold set: (\S+)\n?`)
	// Bookkeeping lines a hold body carries for firstmate, not for the captain.
	internalLine = regexp.MustCompile(`(?mi)^[ \t]*(?:captain hold origin|origin|lavoratore|worker|task|captain hold set)[ \t]*:.*$`)
	// A line whose whole value is a local path the browser cannot open.
	pathLine = regexp.MustCompile(`(?m)^[ \t]*(?:[\p{L} ]{1,24}:[ \t]*)?(?:/(?:home|tmp|Users|root|var)/\S+[ \t]*)+$`)
	// A local path inside a sentence; the card keeps only its file name.
	localPath = regexp.MustCompile(`(?:^|[\s(])(/(?:home|tmp|Users|root|var)/\S*?([^/\s]+?))[.,;:)]?(?:\s|$)`)
	// A captain-facing question code; task ids and decision keys are never shown.
	questionCode = regexp.MustCompile(`^Q[0-9]+$`)
	// A tracker key such as GOP-970 or SW-104.
	ticketKey = regexp.MustCompile(`\b([A-Z]{2}[A-Z0-9]{0,8})-[0-9]{1,6}\b`)
	blankRun  = regexp.MustCompile(`\n{3,}`)
	// The heading a free-text recommendation opens with.
	adviceLead = regexp.MustCompile(`(?i)^\s*(?:raccomandazione|raccomando|recommendation|recommend(?:ed)?|raccomandat[ao]|consiglio(?: invariato)?)\s*:?\s*`)
	relayKey   = regexp.MustCompile(`^captain-hold-(.+)-\d+$`)
	anyURL     = regexp.MustCompile(`https?://[^\s<>"'()\[\]]+`)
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
		c := holdCard(it, today)
		if card := holdBodyCard(it.Body); card != nil {
			c.Decision, c.cardRaw = card, holdCardLine.FindStringSubmatch(it.Body)[1]
		}
		cards = append(cards, c)
	}
	for _, d := range decisions {
		if m := relayKey.FindStringSubmatch(d.Key); m != nil && held[d.Task+"/"+m[1]] {
			continue
		}
		c := Ask{
			ID: "s:" + d.Home + ":" + d.Task + ":" + d.Key, Home: d.Home, Task: d.Task, Key: d.Key,
			Verb: d.Verb, Question: d.Note, Opened: d.Opened, Gone: d.Gone,
			Project: d.Project,
		}
		if p := repo[d.Home+"/"+d.Task]; p != "" {
			c.Project = p
		}
		if card, raw := statusCard(d.Note, snap.Homes); card != nil {
			c.Decision, c.cardRaw = card, string(raw)
		}
		cards = append(cards, c)
	}
	// The register is the only source of a card's code: the one the captain
	// also sees in chat.
	codes := map[string]string{}
	for _, qc := range snap.Codes {
		codes[qc.Task+"\x00"+qc.Key] = qc.Code
	}
	for i := range cards {
		cards[i].Code = codes[cards[i].Task+"\x00"+cards[i].Key]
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
		c.ShownQuestion, c.ShownContext = c.Question, c.Context
		if c.Decision != nil {
			applyCard(&c, c.Decision)
		} else if ch := parseChoices(c.Question); ch.Options != nil {
			c.Options, c.Recommendation = ch.Options, ch.Recommendation
			c.ShownQuestion = strings.TrimSpace(ch.Before + "\n\n" + ch.After)
		} else if ch := parseChoices(c.Context); ch.Options != nil {
			c.Options, c.Recommendation = ch.Options, ch.Recommendation
			c.ShownContext = strings.TrimSpace(ch.Before + "\n\n" + ch.After)
		}
		for _, u := range anyURL.FindAllString(text, -1) {
			if u = strings.TrimRight(u, ".,;:"); c.Decision == nil && !slices.Contains(c.URLs, u) && webURL(u) != "" {
				c.URLs = append(c.URLs, u)
			}
		}
		c.ShownQuestion, c.ShownContext = tidy(c.ShownQuestion), tidy(c.ShownContext)
		if c.Title == "" {
			c.Title = excerpt(tidy(c.Question), 160)
		}
		c.Advice = advise(c)
		c.Ticket = ticket(c.Title + "\n" + c.Question)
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

// standards are names shaped like a tracker key that are not one: UTF-8,
// SHA-256, ISO-8601.
var standards = map[string]bool{
	"AES": true, "CVE": true, "ECMA": true, "GMT": true, "HTTP": true, "IEC": true, "IEEE": true,
	"ISO": true, "MD": true, "RFC": true, "RSA": true, "SHA": true, "SSL": true, "TLS": true,
	"UTC": true, "UTF": true,
}

// ticket returns the first tracker key in s that is not a standard's name.
func ticket(s string) string {
	for _, m := range ticketKey.FindAllStringSubmatch(s, -1) {
		if !standards[m[1]] {
			return m[0]
		}
	}
	return ""
}

func holdCard(it Item, today string) Ask {
	c := Ask{
		ID: "h:" + it.Home + ":" + it.ID, Home: it.Home, Task: it.ID, Verb: "hold", Kind: it.Kind,
		Title: it.Title, Project: it.Repo,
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

// tidy drops what a card's text carries for firstmate rather than for the
// captain: bookkeeping lines and local paths.
func tidy(s string) string {
	s = internalLine.ReplaceAllString(s, "")
	s = pathLine.ReplaceAllString(s, "")
	s = localPath.ReplaceAllStringFunc(s, func(m string) string {
		sub := localPath.FindStringSubmatch(m)
		return strings.Replace(m, sub[1], sub[2], 1)
	})
	s = blankRun.ReplaceAllString(s, "\n\n")
	return strings.TrimSpace(s)
}

// advise splits the recommendation into the option it names and its reason, so
// every card reads "Consiglio A: ..." whatever the worker wrote.
func advise(c Ask) Advice {
	if c.Decision != nil {
		return Advice{c.Decision.Recommended, c.Decision.Reason}
	}
	text := strings.TrimSpace(c.Recommendation)
	if text == "" {
		return Advice{}
	}
	text = adviceLead.ReplaceAllString(text, "")
	var a Advice
	for _, o := range c.Options {
		if !o.Recommended {
			continue
		}
		a.Label = o.Label
		lead := regexp.MustCompile(`(?i)^(?:(?:la|l'|option|opzione)\s*)*\(?` + regexp.QuoteMeta(o.Label) + `\)?(?:[.,:;]\s*|\s+|$)`)
		text = lead.ReplaceAllString(text, "")
	}
	a.Text = strings.TrimSpace(strings.TrimRight(strings.TrimSpace(text), "."))
	if a.Text != "" {
		a.Text = tidy(text)
	}
	return a
}
