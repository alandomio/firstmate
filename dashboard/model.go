package main

import "time"

// Item is one backlog entry of one home.
type Item struct {
	Home       string
	ID         string
	Title      string
	State      string // queued, in_flight, done
	Kind       string
	Repo       string
	Priority   string
	Created    string
	Closed     string
	BlockedBy  []string
	Held       bool
	HoldKind   string
	HoldReason string
	HoldUntil  string
	Links      []Link
	Body       string
	Archived   bool
}

// Link is a pr or report reference stored on an item.
type Link struct{ Kind, URL string }

// Run is one execution recorded in a home's state directory.
type Run struct {
	Home    string
	ID      string
	Kind    string
	Project string
	Harness string
	Model   string
	PR      string
	Started time.Time
	State   string // as reported by bin/fm-crew-state.sh
	Detail  string
	Note    string // last status line
}

// Home is one firstmate home the dashboard reads.
type Home struct {
	Name   string
	Path   string
	Remote string // host name; set means not readable in this version
}

// Snapshot is everything one page render needs.
type Snapshot struct {
	Taken    time.Time
	Homes    []Home
	Items    []Item
	Runs     []Run
	Codes    []QuestionCode // open rows of the main home's question-code register
	Warnings []string
}

// QuestionCode is one open row of data/question-codes.tsv, which
// bin/fm-question-code.sh owns: the captain's code for one question.
type QuestionCode struct{ Code, Task, Key string }

// MainHome is the name of the home the dashboard was started from.
const MainHome = "principale"
