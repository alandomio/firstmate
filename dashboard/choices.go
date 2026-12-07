package main

// Options parsed out of a decision's free text. The formats are the ones the
// fleet actually writes: worker needs-decision lines and fm-captain-hold
// reasons, in Italian or English, with numbered or lettered choices.

import (
	"regexp"
	"strings"
)

// Option is one choice parsed from a card's text. Title is the short head of
// Text when the text has one, Detail the rest.
type Option struct {
	Label, Text   string
	Title, Detail string
	Consequence   string // a decision card's option only
	Recommended   bool
}

// Choices is what a card's text offers: one list of options, the sentence that
// recommends one of them, and the text around the list.
type Choices struct {
	Options        []Option
	Recommendation string
	// Before and After are the text without the list and the recommendation,
	// so the card does not show the options twice.
	Before, After string
}

var (
	// A heading that opens a list of options.
	choiceCue = regexp.MustCompile(`(?i)\b(?:opzioni|options|scelte|choices)\b\s*:?`)
	// A sentence that recommends one option.
	advice = regexp.MustCompile(`(?i)\b(?:raccomandazione|raccomando|recommendation|recommend)\b|\b(?:raccomandat[ao]|consiglio|consiglio invariato|recommended):`)
	// Where the last option ends when nothing else ends it.
	afterList = regexp.MustCompile(`(?i)\b(?:raccomandazione|raccomando|recommendation|recommend|if nobody decides|se nessuno decide)\b|\b(?:raccomandat[ao]|consiglio|recommended):|(?:[.;]|\s[-–])\s+(?:link|report|rapporto|dettagli|dettaglio|details|mr|pr|draft|bozza|why now|perch[eé]'? ora|in pi[uù]|inoltre|resta anche)\b|\n`)
	// Where the recommendation sentence ends.
	recEnd = regexp.MustCompile(`(?i)\n|\s\(?[2-9]\)\s+(?-i:[A-Z])|(?:[.;]|\s[-–])\s+(?:link|report|rapporto|dettagli|dettaglio|details|mr|draft|bozza|if nobody|se nessuno|resta anche|steps|passi|full card)\b`)
	// A question mark that ends a sentence, not one inside a URL.
	asks       = regexp.MustCompile(`\?(?:\s|$)`)
	trailingOr = regexp.MustCompile(`(?i)[,;]?\s+(?:or|oppure)$|^(?:or|oppure)\s+`)
	// "(consigliata)" and the like inside an option.
	recommendedMark = regexp.MustCompile(`(?i)\s*\((?:consigliat[ao]|raccomandat[ao]|recommended)\)|\s*-\s*(?:consigliat[ao]|recommended)\b`)
	// A recommendation heading, as one per question writes it.
	adviceHeading = regexp.MustCompile(`(?i)(?:^|[.\n]\s*)(?:raccomandazione|recommendation)\s*:`)
	// The list sits inside question (1) of several.
	firstQuestion = regexp.MustCompile(`(?:^|\s)\(?1\)\s`)
	nextQuestion  = regexp.MustCompile(`(?:^|\s)\(?2\)\s`)
	// Two numbered questions opening sentences or lines.
	question = regexp.MustCompile(`(?m)(?:^|[.?:] )\s*(?:Q\d+\b|[1-9]\) )`)
)

// A marker family: how one option is introduced. The first submatch is the
// label; an optional second one marks the option as recommended.
type family struct {
	re *regexp.Regexp
	// bare letters and numbers that open sentences elsewhere: they count only
	// right after an options heading, never in free prose.
	needsCue bool
	// a list without a heading ends with the sentence that holds it
	oneSentence bool
}

var families = []family{
	// Option A: / Opzione 2 - / option (b)
	{regexp.MustCompile(`\b(?:[Oo]pzione|[Oo]ption|OPZIONE|OPTION)\s+\(?([1-9]|[A-Ha-h])\)?(?:\s*[:,.)]|\s+-)?\s`), false, false},
	// (A) / (1) / (a) / (1, consigliata)
	{regexp.MustCompile(`\(([1-9]|[A-Ha-h])(,\s*(?:consigliat[ao]|raccomandat[ao]|recommended))?\)[:,.]?\s`), true, false},
	// 1) / A) / a) after a separator
	{regexp.MustCompile(`(?:^|[\s;:,.(/])([1-9]|[A-Ha-h])\)\s`), true, false},
	// 1. / A. at the start of a line
	{regexp.MustCompile(`(?m)^\s*(?:[-*]\s*)?([1-9]|[A-H])[.:]\s`), true, false},
	// A testo / A, testo / A: testo / A - testo after a heading or separator
	{regexp.MustCompile(`(?:^|[:;.]\s*|\s/\s*|\n\s*)([A-H])(?:[,:.)]|\s+-)?\s+`), true, false},
	// A testo / B testo, a list written on one line without a heading
	{regexp.MustCompile(`(?:[:;]\s+|\s/\s+)([A-H])\s`), false, true},
	// 1 testo; 2 testo / a testo; b testo after a heading or a semicolon
	{regexp.MustCompile(`(?:^|[:;]\s*|\n\s*)([1-9]|[a-h])\s+`), true, false},
}

// parseChoices finds one unambiguous list of options and its recommendation.
// It returns no options when the text holds none, several lists or several
// questions: one button would then close questions it does not answer, so such
// a card is answered in free text.
func parseChoices(text string) Choices {
	none := Choices{Before: text}
	if several(text) {
		return none
	}
	cueStart, from := -1, 0
	if loc := choiceCue.FindStringIndex(text); loc != nil {
		cueStart, from = loc[0], loc[1]
	}
	// The recommendation that follows the list bounds it; one that precedes it
	// ("Recommend (1): ...") still names the choice.
	advStart := -1
	if loc := advice.FindStringIndex(text[from:]); loc != nil {
		advStart = from + loc[0]
	} else if loc := advice.FindStringIndex(text); loc != nil {
		advStart = loc[0]
	}
	limit := len(text)
	if advStart >= from {
		limit = advStart
	}
	items := marked(text, cueStart, from, limit)
	if items == nil && cueStart >= 0 && strings.HasSuffix(text[:from], ":") {
		items = alternatives(text, from, limit)
	}
	if items == nil {
		return none
	}
	var c Choices
	listStart, listEnd := items[0].start, items[len(items)-1].end
	if cueStart >= 0 && cueStart < listStart && strings.TrimSpace(text[from:max(from, listStart)]) == "" {
		listStart = cueStart
	}
	for _, it := range items {
		body := strings.TrimSpace(text[it.body:it.end])
		body = strings.TrimSpace(strings.TrimRight(body, ",;-– "))
		body = strings.TrimSpace(trailingOr.ReplaceAllString(body, ""))
		o := Option{Label: it.label, Recommended: it.recommended}
		if recommendedMark.MatchString(body) {
			o.Recommended = true
			body = strings.TrimSpace(recommendedMark.ReplaceAllString(body, ""))
		}
		body = strings.TrimLeft(body, ":,.-– ")
		if body == "" || asks.MatchString(body) {
			// An empty choice, or a list of questions rather than of choices.
			return none
		}
		o.Text = body
		o.Title, o.Detail = splitHead(body)
		c.Options = append(c.Options, o)
	}
	advEnd := -1
	if advStart >= 0 {
		rec := text[advStart:]
		if loc := recEnd.FindStringIndex(rec); loc != nil {
			rec = rec[:loc[0]+1]
		}
		advEnd = advStart + len(rec)
		c.Recommendation = strings.TrimSpace(strings.TrimRight(strings.TrimSpace(rec), "-–;("))
		recommend(c.Options, c.Recommendation)
	}
	// The text around the list, without the recommendation shown on its own.
	before, rest := text[:listStart], text[listEnd:]
	switch {
	case advStart >= 0 && advEnd <= listStart:
		before = text[:advStart] + text[advEnd:listStart]
	case advStart >= listEnd:
		rest = text[listEnd:advStart] + text[advEnd:]
	}
	// A second labelled list around this one belongs to another question.
	if marked(before, -1, 0, len(before)) != nil || marked(rest, -1, 0, len(rest)) != nil ||
		firstQuestion.MatchString(before) && nextQuestion.MatchString(rest) {
		return none
	}
	c.Before = strings.TrimSpace(before)
	c.After = strings.TrimSpace(strings.TrimLeft(strings.TrimSpace(rest), ".;-– "))
	return c
}

// item is where one option sits in the text.
type item struct {
	label       string
	start, body int // where its marker and its text begin
	end         int
	recommended bool
}

// marked finds a list whose options carry labels.
func marked(text string, cueStart, from, limit int) []item {
	for _, f := range families {
		if f.needsCue && cueStart < 0 {
			continue
		}
		var found [][]int
		for _, m := range f.re.FindAllStringSubmatchIndex(text[:limit], -1) {
			if m[2] >= from {
				found = append(found, m)
			}
		}
		found = listRun(text, found)
		if found == nil {
			continue
		}
		// The list must start right under its heading: a bare "A" in prose is
		// no option.
		if f.needsCue && strings.TrimSpace(text[from:max(from, found[0][0])]) != "" && !lineStart(text, found[0][0]) {
			continue
		}
		items := make([]item, len(found))
		for i, m := range found {
			end := limit
			if i+1 < len(found) {
				end = found[i+1][0]
			} else if loc := afterList.FindStringIndex(text[m[1]:end]); loc != nil {
				end = m[1] + loc[0]
			}
			if f.oneSentence && i+1 == len(found) {
				if n := strings.Index(text[m[1]:end], ". "); n >= 0 {
					end = m[1] + n + 1
				}
			}
			items[i] = item{label: text[m[2]:m[3]], start: m[0], body: m[1], end: end, recommended: len(m) > 4 && m[4] >= 0}
		}
		return items
	}
	return nil
}

var (
	semicolon = regexp.MustCompile(`;\s+`)
	orWord    = regexp.MustCompile(`,?\s+(?:oppure|or)\s+`)
)

// alternatives reads "Opzioni: X; Y; Z." and "Options: X or Y" as options A, B,
// C. Only the text right after the heading counts, and only short parts: a
// longer stretch is prose that happens to contain "or".
func alternatives(text string, from, limit int) []item {
	end := limit
	if loc := afterList.FindStringIndex(text[from:limit]); loc != nil {
		end = from + loc[0]
	}
	region := text[from:end]
	cuts := topLevel(region, semicolon)
	if len(cuts) == 0 {
		cuts = topLevel(region, orWord)
	}
	if len(cuts) == 0 || len(cuts) > 4 {
		return nil
	}
	var items []item
	start := 0
	for i := 0; i <= len(cuts); i++ {
		stop, next := len(region), len(region)
		if i < len(cuts) {
			stop, next = cuts[i][0], cuts[i][1]
		}
		part := region[start:stop]
		if strings.TrimSpace(part) == "" || len([]rune(part)) > 240 {
			return nil
		}
		items = append(items, item{label: string(rune('A' + i)), start: from + start, body: from + start, end: from + stop})
		start = next
	}
	return items
}

// topLevel returns the matches of sep that are outside parentheses.
func topLevel(s string, sep *regexp.Regexp) [][]int {
	var out [][]int
	for _, loc := range sep.FindAllStringIndex(s, -1) {
		if strings.Count(s[:loc[0]], "(") == strings.Count(s[:loc[0]], ")") {
			out = append(out, loc)
		}
	}
	return out
}

// recommend marks the option the recommendation names. Two marked options name
// no single choice, so then none stays marked.
func recommend(options []Option, rec string) {
	label := recommendedLabel(rec)
	for i := range options {
		if label != "" && strings.EqualFold(options[i].Label, label) {
			options[i].Recommended = true
		}
	}
	if label == "" {
		// "Raccomandato: playwright-cli" names an option by its words.
		if loc := advice.FindStringIndex(rec); loc != nil {
			head := strings.TrimLeft(rec[loc[1]:], " :")
			head, _, _ = strings.Cut(head, ",")
			head = strings.TrimRight(strings.TrimSpace(head), ".;")
			var hits []int
			for i, o := range options {
				if len(head) >= 4 && strings.Contains(strings.ToLower(o.Text), strings.ToLower(head)) {
					hits = append(hits, i)
				}
			}
			if len(hits) == 1 {
				options[hits[0]].Recommended = true
			}
		}
	}
	n := 0
	for _, o := range options {
		if o.Recommended {
			n++
		}
	}
	if n > 1 {
		for i := range options {
			options[i].Recommended = false
		}
	}
}

// listRun keeps marks that read 1, 2, 3 or A, B, C from the first one, at least
// two. A list that restarts ends the run.
func listRun(text string, marks [][]int) [][]int {
	if len(marks) < 2 {
		return nil
	}
	first := text[marks[0][2]]
	if first != '1' && first != 'A' && first != 'a' {
		return nil
	}
	out := [][]int{marks[0]}
	for _, m := range marks[1:] {
		switch text[m[2]] {
		case first + byte(len(out)):
			out = append(out, m)
		case first:
			return nil // a second list
		}
	}
	if len(out) < 2 {
		return nil
	}
	return out
}

func lineStart(text string, at int) bool {
	i := strings.LastIndexByte(text[:at], '\n')
	return strings.TrimSpace(text[i+1:at]) == ""
}

var labelRef = regexp.MustCompile(`(?i)(?:option|opzione|scelta|la|the)?\s*\(?\b([1-9]|[a-h])\b\)?`)

// recommendedLabel reads the option a recommendation names, from its first few
// words: "Raccomandazione: A.", "Recommend (1)", "Raccomando la (1)".
func recommendedLabel(rec string) string {
	loc := advice.FindStringIndex(rec)
	if loc == nil {
		return ""
	}
	head := rec[loc[1]:]
	if len(head) > 24 {
		head = head[:24]
	}
	head = strings.TrimLeft(head, " :-–")
	m := labelRef.FindStringSubmatchIndex(head)
	if m == nil || strings.TrimSpace(strings.Trim(head[:m[0]], ":,")) != "" {
		return ""
	}
	// "A" is also a word: it names an option only when a separator follows.
	after := head[m[1]:]
	if after != "" && !strings.ContainsAny(after[:1], ".,;:) \n") {
		return ""
	}
	return head[m[2]:m[3]]
}

var headSep = regexp.MustCompile(`:\s|\s[-–—]\s|;\s|,\s|\.\s`)

// splitHead cuts an option into a short title and its explanation.
func splitHead(text string) (string, string) {
	if len([]rune(text)) <= 90 {
		return text, ""
	}
	for _, loc := range headSep.FindAllStringIndex(text, -1) {
		head := strings.TrimSpace(text[:loc[0]])
		if n := len([]rune(head)); n >= 3 && n <= 90 && strings.Count(head, "(") == strings.Count(head, ")") {
			return head, strings.TrimSpace(text[loc[1]:])
		}
		if len([]rune(head)) > 90 {
			break
		}
	}
	return "", text
}

// several reports whether the text asks more than one thing: two option or
// recommendation headings, or two numbered questions opening sentences.
func several(text string) bool {
	if len(choiceCue.FindAllString(text, 2)) > 1 || len(adviceHeading.FindAllString(text, 2)) > 1 {
		return true
	}
	// A numbered list right under an options heading is the options themselves.
	head := text
	if cue := choiceCue.FindStringIndex(text); cue != nil && strings.HasSuffix(text[:cue[1]], ":") {
		head = text[:cue[0]]
	}
	return len(question.FindAllString(head, 2)) > 1
}
