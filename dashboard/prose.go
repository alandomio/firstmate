package main

// Decision texts arrive as one long line; prose lays them out as short
// paragraphs with clickable links, so a card reads like the approved mockup.

import (
	"html/template"
	"regexp"
	"strings"
)

var (
	// A labelled part that a worker writes inline: "Perché ora: ...".
	inlineLabel = regexp.MustCompile(`(?i)([.;!?])\s+((?:cosa e dove|cosa si decide|cosa|che cosa|perch[eé]'? (?:ora|adesso)|why now|what and where|what|contesto|context|se nessuno decide|if nobody decides|dettagli|details|link|report|rapporto|domande(?: e opzioni)?|questions|decisioni|nota|note)\b[^.:\n]{0,24}:)`)
	// A numbered question that a worker writes inline: ". 2) ..." or "; (2) ...".
	inlineNumber = regexp.MustCompile(`([.;:?])\s+(\(?[1-9]\)\s)`)
)

// prose renders text as escaped HTML paragraphs with clickable web links.
func prose(text string) template.HTML {
	text = strings.TrimSpace(strings.ReplaceAll(text, "\r\n", "\n"))
	text = inlineLabel.ReplaceAllString(text, "$1\n$2")
	if len(inlineNumber.FindAllString(text, 2)) > 1 {
		text = inlineNumber.ReplaceAllString(text, "$1\n$2")
	}
	var b strings.Builder
	for _, para := range regexp.MustCompile(`\n\s*\n`).Split(text, -1) {
		if para = strings.TrimSpace(para); para == "" {
			continue
		}
		b.WriteString("<p>")
		for i, line := range strings.Split(para, "\n") {
			if i > 0 {
				b.WriteString("<br>")
			}
			b.WriteString(linkify(strings.TrimSpace(line)))
		}
		b.WriteString("</p>")
	}
	return template.HTML(b.String()) // every piece went through linkify, which escapes it
}

// linkify escapes s and turns its web URLs into links.
func linkify(s string) string {
	var b strings.Builder
	last := 0
	for _, loc := range anyURL.FindAllStringIndex(s, -1) {
		u := strings.TrimRight(s[loc[0]:loc[1]], ".,;:")
		end := loc[0] + len(u)
		b.WriteString(template.HTMLEscapeString(s[last:loc[0]]))
		if webURL(u) == "" {
			b.WriteString(template.HTMLEscapeString(u))
		} else {
			b.WriteString(`<a href="` + template.HTMLEscapeString(u) + `" target="_blank" rel="noopener">` + template.HTMLEscapeString(u) + `</a>`)
		}
		last = end
	}
	b.WriteString(template.HTMLEscapeString(s[last:]))
	return b.String()
}
