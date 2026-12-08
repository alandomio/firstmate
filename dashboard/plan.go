package main

// The plan hierarchy: key lines in item bodies, owned by docs/configuration.md
// "Dashboard plan". Parsing here is deliberately tolerant.

import (
	"fmt"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"
)

// riskDays is how close a target date must be, with work still open, to flag it.
const riskDays = 7

// planKeys are the key line names; bin/fm-tasks-axi.sh list --body-keys reads
// them whole for every item.
var planKeys = []string{"parent", "target", "commitment", "tickets", "labels"}

var (
	keyLine   = regexp.MustCompile(`(?i)^(` + strings.Join(planKeys, "|") + `)[ \t]*:(.*)$`)
	isoPrefix = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}`)
)

// Keys are the plan fields carried by an item body.
type Keys struct {
	Parent     string
	Target     time.Time // zero when absent or not a date
	Commitment string
	Tickets    string
	Labels     []string
}

// parseKeys reads key lines that start at column one; the last of each wins.
func parseKeys(body string) (Keys, string) {
	var k Keys
	var rest []string
	for _, line := range strings.Split(strings.ReplaceAll(body, "\r\n", "\n"), "\n") {
		m := keyLine.FindStringSubmatch(line)
		if m == nil {
			rest = append(rest, line)
			continue
		}
		value := strings.TrimSpace(m[2])
		switch strings.ToLower(m[1]) {
		case "parent":
			k.Parent = strings.Trim(value, "`")
		case "target":
			k.Target = time.Time{}
			if d, err := time.ParseInLocation(time.DateOnly, isoPrefix.FindString(value), time.Local); err == nil {
				k.Target = d
			}
		case "commitment":
			k.Commitment = value
		case "tickets":
			k.Tickets = value
		case "labels":
			k.Labels = splitLabels(value)
		}
	}
	return k, strings.TrimSpace(strings.Join(rest, "\n"))
}

// splitLabels reads a labels value: comma-separated, blanks trimmed, each
// label once, in the order written.
func splitLabels(value string) []string {
	var out []string
	for _, l := range strings.Split(value, ",") {
		if l = strings.TrimSpace(l); l != "" && !slices.Contains(out, l) {
			out = append(out, l)
		}
	}
	return out
}

// Node is an item placed in the plan.
type Node struct {
	Item
	Keys     Keys
	Children []*Node
}

func (n *Node) Level() string {
	switch n.Kind {
	case "epic", "story":
		return n.Kind
	}
	return "task"
}

// Progress counts the tasks at and below the node.
func (n *Node) Progress() (done, total int) {
	n.walk(map[*Node]bool{}, func(c *Node) {
		if c.Level() == "task" {
			total++
			if c.State == "done" {
				done++
			}
		}
	})
	return done, total
}

func (n *Node) walk(seen map[*Node]bool, fn func(*Node)) {
	if seen[n] {
		return
	}
	seen[n] = true
	fn(n)
	for _, c := range n.Children {
		c.walk(seen, fn)
	}
}

// Open reports whether the node or anything below it is not done.
func (n *Node) Open() bool {
	open := false
	n.walk(map[*Node]bool{}, func(c *Node) { open = open || c.State != "done" })
	return open
}

// daysLeft is the number of whole days from today to the target date.
func daysLeft(target, now time.Time) int {
	day := func(t time.Time) time.Time {
		y, m, d := t.Date()
		return time.Date(y, m, d, 0, 0, 0, 0, time.UTC)
	}
	return int(day(target).Sub(day(now)).Hours() / 24)
}

// Risk explains why the target date is at risk, or returns "".
func (n *Node) Risk(now time.Time) string {
	if n.Keys.Target.IsZero() || n.State == "done" {
		return ""
	}
	days := daysLeft(n.Keys.Target, now)
	done, total := n.Progress()
	open := total - done
	if days > riskDays || (total > 0 && open == 0) {
		return ""
	}
	var when string
	switch {
	case days < -1:
		when = fmt.Sprintf("data passata da %d giorni", -days)
	case days == -1:
		when = "data passata ieri"
	case days == 0:
		when = "la data è oggi"
	case days == 1:
		when = "1 giorno alla data"
	default:
		when = fmt.Sprintf("%d giorni alla data", days)
	}
	switch open {
	case 0:
		return "nessun task nel piano, " + when
	case 1:
		return "1 task aperto, " + when
	}
	return fmt.Sprintf("%d task aperti, %s", open, when)
}

// Plan is the epic > story > task forest plus what cannot be placed.
type Plan struct {
	Epics   []*Node
	Loose   []*Node // stories and tasks whose parent is absent or unknown
	Closed  []*Node // finished epics, loose items and parentless items
	Roadmap []*Node // open items with a target date, soonest first
	nodes   []*Node
}

func isPlanItem(kind string, k Keys) bool {
	return kind == "epic" || kind == "story" || k.Parent != ""
}

// findNode resolves an id, preferring the given home.
func findNode(byID map[string][]*Node, id, home string) *Node {
	for _, n := range byID[id] {
		if n.Home == home {
			return n
		}
	}
	if len(byID[id]) > 0 {
		return byID[id][0]
	}
	return nil
}

func buildPlan(items []Item) *Plan {
	p := &Plan{}
	byID := map[string][]*Node{}
	for _, it := range items {
		keys, _ := parseKeys(it.keyBody())
		if !isPlanItem(it.Kind, keys) {
			if it.State == "done" {
				p.Closed = append(p.Closed, &Node{Item: it, Keys: keys})
			}
			continue
		}
		n := &Node{Item: it, Keys: keys}
		p.nodes = append(p.nodes, n)
		byID[it.ID] = append(byID[it.ID], n)
	}
	for _, n := range p.nodes {
		var parent *Node
		if n.Keys.Parent != "" {
			parent = findNode(byID, n.Keys.Parent, n.Home)
		}
		// Only a higher level can be a parent, which also rules out cycles.
		switch {
		case n.Level() == "epic":
			p.Epics = append(p.Epics, n)
		case parent != nil && (parent.Level() == "epic" || parent.Level() == "story" && n.Level() == "task"):
			parent.Children = append(parent.Children, n)
		default:
			p.Loose = append(p.Loose, n)
		}
	}
	order := func(list []*Node) {
		sort.SliceStable(list, func(i, j int) bool { return list[i].ID < list[j].ID })
	}
	for _, n := range p.nodes {
		order(n.Children)
		if !n.Keys.Target.IsZero() && n.State != "done" {
			p.Roadmap = append(p.Roadmap, n)
		}
	}
	var closedEpics, closedLoose []*Node
	p.Epics, closedEpics = splitOpen(p.Epics)
	p.Loose, closedLoose = splitOpen(p.Loose)
	p.Closed = append(append(closedEpics, closedLoose...), p.Closed...)
	order(p.Epics)
	order(p.Loose)
	sort.SliceStable(p.Closed, func(i, j int) bool {
		a, b := p.Closed[i], p.Closed[j]
		if a.Closed != b.Closed {
			return a.Closed > b.Closed
		}
		return a.ID < b.ID
	})
	sort.SliceStable(p.Roadmap, func(i, j int) bool {
		a, b := p.Roadmap[i], p.Roadmap[j]
		if !a.Keys.Target.Equal(b.Keys.Target) {
			return a.Keys.Target.Before(b.Keys.Target)
		}
		return a.ID < b.ID
	})
	return p
}

func splitOpen(list []*Node) (open, closed []*Node) {
	for _, n := range list {
		if n.Open() {
			open = append(open, n)
		} else {
			closed = append(closed, n)
		}
	}
	return open, closed
}
