package main

import (
	"sort"
	"strings"
	"time"
)

// columnCap is how many cards a column shows before "show all".
const columnCap = 20

// Column keys, in display order.
const (
	colReady   = "pronti"
	colActive  = "corso"
	colWaiting = "attesa"
	colReview  = "revisione"
	colBlocked = "bloccati"
	colToClose = "dachiudere"
	colClosed  = "chiusi"
)

var columnTitles = []struct{ Key, Title string }{
	{colReady, "Pronti"}, {colActive, "In corso"}, {colWaiting, "In attesa di risposta"},
	{colReview, "In revisione"}, {colBlocked, "Bloccati"}, {colToClose, "Da chiudere"}, {colClosed, "Chiusi oggi"},
}

type Card struct {
	Item
	Runs []Run
	Risk *Node // the epic or story whose target date this card puts at risk
}

type Column struct {
	Key, Title string
	Total      int
	Cards      []Card
}

type Board struct {
	Columns  []Column
	Strip    []Run   // runs with no backlog item
	Offboard []Card  // runs whose item is not on the board
	Risky    []*Node // epics and stories whose target date is at risk
}

// column decides where an item sits; "" keeps it off the board.
func column(it Item, runs []Run, today string) string {
	if it.Kind == "epic" || it.Kind == "story" {
		return ""
	}
	if it.State == "done" {
		if it.Closed == today {
			return colClosed
		}
		return ""
	}
	has := func(states ...string) bool {
		for _, r := range runs {
			for _, s := range states {
				if r.State == s {
					return true
				}
			}
		}
		return false
	}
	review := false
	for _, r := range runs {
		review = review || r.PR != "" && r.State != "working"
	}
	switch {
	case it.Held && it.HoldKind == "captain", has("parked"):
		return colWaiting
	case len(it.BlockedBy) > 0, it.Held, has("blocked", "failed"):
		return colBlocked
	case it.State == "in_flight" && review:
		return colReview
	case it.State == "in_flight" && (has("working", "paused") || unreadable(runs)):
		return colActive
	case it.State == "in_flight":
		// Dispatched, and every run reads as finished, or there is none.
		return colToClose
	}
	return colReady
}

// unreadable reports a run whose state bin/fm-crew-state.sh could not read.
func unreadable(runs []Run) bool {
	for _, r := range runs {
		switch r.State {
		case "working", "parked", "done", "blocked", "paused", "failed":
		default:
			return true
		}
	}
	return false
}

// Unreadable reports a run on the card whose state could not be read.
func (c Card) Unreadable() bool { return unreadable(c.Runs) }

// buildBoard places items and attaches each run to the item sharing its id.
// A non-empty project keeps only that project's items and runs; expanded names
// the one column shown without the cap.
func buildBoard(snap *Snapshot, project, expanded string, now time.Time) Board {
	type key struct{ home, id string }
	index := map[key]int{}
	byID := map[string]int{}
	for i, it := range snap.Items {
		index[key{it.Home, it.ID}] = i
		if _, ok := byID[it.ID]; !ok || !it.Archived {
			byID[it.ID] = i
		}
	}
	attached := map[int][]Run{}
	var orphans []Run
	for _, r := range snap.Runs {
		i, ok := index[key{r.Home, r.ID}]
		if !ok {
			i, ok = byID[r.ID]
		}
		if ok {
			attached[i] = append(attached[i], r)
		} else if project == "" || r.Project == project {
			orphans = append(orphans, r)
		}
	}
	today := now.Format(time.DateOnly)
	cards := map[string][]Card{}
	b := Board{Strip: orphans}
	for i, it := range snap.Items {
		if project != "" && it.Repo != project {
			continue
		}
		col := column(it, attached[i], today)
		if col == "" {
			if len(attached[i]) > 0 {
				b.Offboard = append(b.Offboard, Card{Item: it, Runs: attached[i]})
			}
			continue
		}
		cards[col] = append(cards[col], Card{Item: it, Runs: attached[i]})
	}
	for _, c := range columnTitles {
		list := cards[c.Key]
		sort.SliceStable(list, func(i, j int) bool {
			a, z := list[i], list[j]
			if (len(a.Runs) > 0) != (len(z.Runs) > 0) {
				return len(a.Runs) > 0
			}
			if p, q := priorityRank(a.Priority), priorityRank(z.Priority); p != q {
				return p < q
			}
			return a.Created > z.Created
		})
		col := Column{Key: c.Key, Title: c.Title, Total: len(list), Cards: list}
		if c.Key != expanded {
			// Cards with a run are never hidden by the cap.
			n := columnCap
			for n < len(list) && len(list[n].Runs) > 0 {
				n++
			}
			col.Cards = list[:min(n, len(list))]
		}
		b.Columns = append(b.Columns, col)
	}
	return b
}

func priorityRank(p string) string {
	if p == "" {
		return "~"
	}
	return strings.Repeat("0", max(0, 3-len(p))) + p
}

// projects lists the distinct projects of the open and closed-today items.
func projects(snap *Snapshot, now time.Time) []string {
	seen := map[string]bool{}
	today := now.Format(time.DateOnly)
	for _, it := range snap.Items {
		if it.Repo != "" && (it.State != "done" || it.Closed == today) {
			seen[it.Repo] = true
		}
	}
	out := make([]string, 0, len(seen))
	for p := range seen {
		out = append(out, p)
	}
	sort.Strings(out)
	return out
}

// markRisk lists the epics and stories at risk, soonest first, and tags each
// open card below one of them with the nearest such ancestor.
func markRisk(b *Board, items []Item, project string, now time.Time) {
	plan := buildPlan(items)
	type key struct{ home, id string }
	under := map[key]*Node{}
	for _, n := range plan.Roadmap {
		if n.Risk(now) == "" || n.Level() == "task" {
			continue
		}
		match := project == ""
		n.walk(map[*Node]bool{}, func(c *Node) { match = match || c.Repo == project })
		if match {
			b.Risky = append(b.Risky, n)
		}
		// The nearest at-risk ancestor wins: a story over its epic, in either order.
		n.walk(map[*Node]bool{}, func(c *Node) {
			if prev := under[key{c.Home, c.ID}]; c != n && (prev == nil || prev.Level() == "epic") {
				under[key{c.Home, c.ID}] = n
			}
		})
	}
	for i := range b.Columns {
		for j := range b.Columns[i].Cards {
			c := &b.Columns[i].Cards[j]
			if c.State != "done" {
				c.Risk = under[key{c.Home, c.ID}]
			}
		}
	}
}
