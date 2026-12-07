package main

// The strict decision card (docs/decision-card.md): a captain call written as
// named fields, which the Serve te page renders without parsing prose.
// bin/fm-decision-card.sh is the validator that owns every limit; this reader
// only checks the structure it renders, and a card it cannot read falls back to
// the free text the decision also carries.

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

const cardFormat = "fm-decision-card/v1"

// DecisionCard is one v1 decision card.
type DecisionCard struct {
	Format      string           `json:"format"`
	Code        string           `json:"code,omitempty"`
	Project     string           `json:"project"`
	Question    string           `json:"question"`
	Context     string           `json:"context"`
	Options     []DecisionOption `json:"options"`
	Recommended string           `json:"recommended"`
	Reason      string           `json:"reason"`
	Links       []string         `json:"links"`
	Urgent      bool             `json:"urgent"`
}

// DecisionOption is one option of a card.
type DecisionOption struct {
	ID          string `json:"id"`
	Label       string `json:"label"`
	Text        string `json:"text"`
	Consequence string `json:"consequence"`
}

// parseCard reads a card and checks the structure the page relies on.
func parseCard(raw []byte) (*DecisionCard, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	var c DecisionCard
	if err := dec.Decode(&c); err != nil {
		return nil, err
	}
	switch {
	case c.Format != cardFormat:
		return nil, errors.New("format is not " + cardFormat)
	case strings.TrimSpace(c.Question) == "":
		return nil, errors.New("no question")
	case len(c.Options) < 2 || len(c.Options) > 4:
		return nil, errors.New("not 2 to 4 options")
	}
	for i, o := range c.Options {
		if o.ID != string(rune('A'+i)) || strings.TrimSpace(o.Label) == "" {
			return nil, errors.New("options are not A, B, C, D with labels")
		}
	}
	if !slices.ContainsFunc(c.Options, func(o DecisionOption) bool { return o.ID == c.Recommended }) {
		return nil, errors.New("the recommended option does not exist")
	}
	return &c, nil
}

var (
	// The card line bin/fm-captain-hold.sh writes into a held task's body.
	holdCardLine = regexp.MustCompile(`(?m)^Decision card: (\{.*\})$`)
	// The card a worker's needs-decision line points at.
	statusCardRef = regexp.MustCompile(`(?:^|\s)card=(\S+\.json)\b`)
)

// cardLimit bounds a card file read from a status line.
const cardLimit = 64 << 10

// holdBodyCard returns the newest card stored in a held task's body.
func holdBodyCard(body string) *DecisionCard {
	m := holdCardLine.FindStringSubmatch(body)
	if m == nil {
		return nil
	}
	c, err := parseCard([]byte(m[1]))
	if err != nil {
		return nil
	}
	return c
}

// statusCard reads the card a needs-decision line names. Only a regular file
// under the data directory of a local home is read.
func statusCard(note string, homes []Home) (*DecisionCard, []byte) {
	m := statusCardRef.FindStringSubmatch(note)
	if m == nil || !filepath.IsAbs(m[1]) {
		return nil, nil
	}
	path := filepath.Clean(m[1])
	inside := slices.ContainsFunc(homes, func(h Home) bool {
		return h.Remote == "" && strings.HasPrefix(path, filepath.Join(h.Path, "data")+string(filepath.Separator))
	})
	if !inside {
		return nil, nil
	}
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() > cardLimit {
		return nil, nil
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, nil
	}
	c, err := parseCard(raw)
	if err != nil {
		return nil, nil
	}
	return c, raw
}

// applyCard fills a queue entry from its card.
func applyCard(a *Ask, c *DecisionCard) {
	a.Decision = c
	a.Title = c.Question
	if a.Code == "" {
		a.Code = c.Code // the register's code, set before, wins
	}
	if a.Project == "" {
		a.Project = c.Project
	}
	a.Options = nil
	for _, o := range c.Options {
		a.Options = append(a.Options, Option{
			Label: o.ID, Text: o.Text, Title: o.Label, Detail: o.Text, Consequence: o.Consequence,
			Recommended: o.ID == c.Recommended,
		})
	}
	a.Recommendation = "Consiglio " + c.Recommended + ": " + c.Reason
	// The question is the card's title; only the context is shown below it.
	a.ShownQuestion, a.ShownContext = "", c.Context
	a.URLs = nil
	for _, u := range c.Links {
		if webURL(u) != "" && !slices.Contains(a.URLs, u) {
			a.URLs = append(a.URLs, u)
		}
	}
}
