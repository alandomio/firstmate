package main

// A small Markdown renderer for item bodies: headings, paragraphs, lists,
// quotes, fenced code, pipe tables, rules, and inline code, emphasis, links
// and web addresses. Every piece of text is escaped; raw HTML is shown as
// text, and only http(s) addresses become links.

import (
	"html/template"
	"regexp"
	"strings"
)

var (
	mdFence     = regexp.MustCompile("^ {0,3}(`{3,}|~{3,})(.*)$")
	mdHeading   = regexp.MustCompile(`^ {0,3}(#{1,6})(?:[ \t]+(.*?))?(?:[ \t]+#+)?[ \t]*$`)
	mdRule      = regexp.MustCompile(`^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$`)
	mdQuote     = regexp.MustCompile(`^ {0,3}> ?(.*)$`)
	mdItem      = regexp.MustCompile(`^( *)([-*+]|\d{1,9}[.)])(?:[ \t]+(.*))?$`)
	mdSeparator = regexp.MustCompile(`^ *\|? *:?-+:? *(?:\| *:?-+:? *)*\|? *$`)
	mdBareURL   = regexp.MustCompile(`https?://[^\s<>"]+`)
)

// markdown renders text as HTML.
func markdown(text string) template.HTML {
	lines := strings.Split(strings.ReplaceAll(strings.ReplaceAll(text, "\r\n", "\n"), "\t", "    "), "\n")
	var b strings.Builder
	mdBlocks(&b, lines, 0)
	return template.HTML(b.String()) // every text piece went through mdInline or HTMLEscapeString
}

// mdStarts reports whether a line opens a block other than a paragraph.
func mdStarts(line string) bool {
	return mdFence.MatchString(line) || mdHeading.MatchString(line) || mdRule.MatchString(line) ||
		mdQuote.MatchString(line) || mdItem.MatchString(line) && !mdEmptyItem(line)
}

// mdEmptyItem is a marker with nothing after it, such as a lone "-" or "1.",
// which does not interrupt a paragraph.
func mdEmptyItem(line string) bool {
	m := mdItem.FindStringSubmatch(line)
	return m != nil && strings.TrimSpace(m[3]) == ""
}

func mdBlocks(b *strings.Builder, lines []string, depth int) {
	if depth > 12 {
		b.WriteString("<p>" + template.HTMLEscapeString(strings.Join(lines, "\n")) + "</p>")
		return
	}
	for i := 0; i < len(lines); {
		line := lines[i]
		switch {
		case strings.TrimSpace(line) == "":
			i++
		case mdFence.MatchString(line):
			m := mdFence.FindStringSubmatch(line)
			fence := m[1]
			var code []string
			i++
			for i < len(lines) && !strings.HasPrefix(strings.TrimLeft(lines[i], " "), fence) {
				code = append(code, lines[i])
				i++
			}
			i++ // the closing fence, or the end
			b.WriteString("<pre><code>" + template.HTMLEscapeString(strings.Join(code, "\n")) + "</code></pre>")
		case mdHeading.MatchString(line):
			m := mdHeading.FindStringSubmatch(line)
			// The page title is h1, so a body's top level is h2.
			level := min(len(m[1])+1, 6)
			tag := "h" + string(rune('0'+level))
			b.WriteString("<" + tag + ">" + mdInline(m[2], 0) + "</" + tag + ">")
			i++
		case mdRule.MatchString(line):
			b.WriteString("<hr>")
			i++
		case mdQuote.MatchString(line):
			var inner []string
			for i < len(lines) && mdQuote.MatchString(lines[i]) {
				inner = append(inner, mdQuote.FindStringSubmatch(lines[i])[1])
				i++
			}
			b.WriteString("<blockquote>")
			mdBlocks(b, inner, depth+1)
			b.WriteString("</blockquote>")
		case mdItem.MatchString(line) && !mdEmptyItem(line):
			i = mdList(b, lines, i, depth)
		case strings.Contains(line, "|") && i+1 < len(lines) && mdSeparator.MatchString(lines[i+1]) && strings.Contains(lines[i+1], "-"):
			i = mdTable(b, lines, i)
		default:
			var para []string
			for i < len(lines) && strings.TrimSpace(lines[i]) != "" && (len(para) == 0 || !mdStarts(lines[i])) {
				para = append(para, strings.TrimSpace(lines[i]))
				i++
			}
			b.WriteString("<p>")
			for j, l := range para {
				if j > 0 {
					b.WriteString("<br>")
				}
				b.WriteString(mdInline(l, 0))
			}
			b.WriteString("</p>")
		}
	}
}

// mdList renders the list starting at lines[i] and returns the next line.
func mdList(b *strings.Builder, lines []string, i, depth int) int {
	first := mdItem.FindStringSubmatch(lines[i])
	indent := len(first[1])
	ordered := first[2][0] >= '0' && first[2][0] <= '9'
	tag := "ul"
	if ordered {
		tag = "ol"
		if n := strings.TrimRight(first[2], ".)"); n != "1" {
			b.WriteString(`<ol start="` + template.HTMLEscapeString(strings.TrimLeft(n, "0")) + `">`)
		} else {
			b.WriteString("<ol>")
		}
	} else {
		b.WriteString("<ul>")
	}
	for i < len(lines) {
		m := mdItem.FindStringSubmatch(lines[i])
		if m == nil || len(m[1]) != indent || (m[2][0] >= '0' && m[2][0] <= '9') != ordered {
			break
		}
		// Lines indented past the marker belong to this item.
		content := indent + len(m[2]) + 1
		item := []string{m[3]}
		i++
		for i < len(lines) {
			l := lines[i]
			if strings.TrimSpace(l) == "" {
				// A blank line stays in the item only when indented text follows.
				if i+1 < len(lines) && leadingSpaces(lines[i+1]) >= content {
					item = append(item, "")
					i++
					continue
				}
				break
			}
			switch spaces := leadingSpaces(l); {
			case spaces >= content:
				item = append(item, l[content:])
			case spaces > indent:
				// A nested marker or a continuation indented less than the text.
				item = append(item, strings.TrimLeft(l, " "))
			}
			if leadingSpaces(l) <= indent {
				break
			}
			i++
		}
		b.WriteString("<li>")
		switch {
		case slicesHasBlank(item):
			mdBlocks(b, item, depth+1) // a loose item holds paragraphs
		case mdHasBlock(item[1:]):
			b.WriteString(mdInline(strings.TrimSpace(item[0]), 0))
			mdBlocks(b, item[1:], depth+1)
		default:
			for j, l := range item {
				if j > 0 {
					b.WriteString("<br>")
				}
				b.WriteString(mdInline(strings.TrimSpace(l), 0))
			}
		}
		b.WriteString("</li>")
		for i < len(lines) && strings.TrimSpace(lines[i]) == "" && i+1 < len(lines) {
			next := mdItem.FindStringSubmatch(lines[i+1])
			if next == nil || len(next[1]) != indent {
				break
			}
			i++
		}
	}
	b.WriteString("</" + tag + ">")
	return i
}

func slicesHasBlank(lines []string) bool {
	for _, l := range lines {
		if strings.TrimSpace(l) == "" {
			return true
		}
	}
	return false
}

func mdHasBlock(lines []string) bool {
	for _, l := range lines {
		if mdStarts(l) {
			return true
		}
	}
	return false
}

func leadingSpaces(s string) int {
	return len(s) - len(strings.TrimLeft(s, " "))
}

// mdTable renders a pipe table whose header is lines[i] and returns the next line.
func mdTable(b *strings.Builder, lines []string, i int) int {
	cells := func(line string) []string {
		line = strings.TrimSpace(line)
		line = strings.TrimPrefix(line, "|")
		if strings.HasSuffix(line, "|") && !strings.HasSuffix(line, `\|`) {
			line = line[:len(line)-1]
		}
		var out []string
		var cur strings.Builder
		for j := 0; j < len(line); j++ {
			switch {
			case line[j] == '\\' && j+1 < len(line) && line[j+1] == '|':
				cur.WriteByte('|')
				j++
			case line[j] == '|':
				out = append(out, strings.TrimSpace(cur.String()))
				cur.Reset()
			default:
				cur.WriteByte(line[j])
			}
		}
		return append(out, strings.TrimSpace(cur.String()))
	}
	var align []string
	for _, c := range cells(lines[i+1]) {
		switch {
		case strings.HasPrefix(c, ":") && strings.HasSuffix(c, ":"):
			align = append(align, "center")
		case strings.HasSuffix(c, ":"):
			align = append(align, "right")
		default:
			align = append(align, "")
		}
	}
	row := func(tag string, cs []string) {
		b.WriteString("<tr>")
		for j := range align {
			c := ""
			if j < len(cs) {
				c = cs[j]
			}
			if align[j] != "" {
				b.WriteString("<" + tag + ` class="al-` + align[j] + `">`)
			} else {
				b.WriteString("<" + tag + ">")
			}
			b.WriteString(mdInline(c, 0) + "</" + tag + ">")
		}
		b.WriteString("</tr>")
	}
	b.WriteString(`<div class="tabella"><table><thead>`)
	row("th", cells(lines[i]))
	b.WriteString("</thead><tbody>")
	for i += 2; i < len(lines) && strings.TrimSpace(lines[i]) != "" && strings.Contains(lines[i], "|"); i++ {
		row("td", cells(lines[i]))
	}
	b.WriteString("</tbody></table></div>")
	return i
}

// mdInline renders one line of inline Markdown, escaping everything else.
func mdInline(s string, depth int) string {
	if depth > 8 {
		return template.HTMLEscapeString(s)
	}
	var b strings.Builder
	text := 0 // start of the pending plain text
	flush := func(to int) {
		b.WriteString(linkify(s[text:to]))
	}
	for i := 0; i < len(s); {
		c := s[i]
		switch {
		case c == '\\' && i+1 < len(s) && strings.IndexByte("\\`*_{}[]()#+-.!|~<>", s[i+1]) >= 0:
			flush(i)
			b.WriteString(template.HTMLEscapeString(s[i+1 : i+2]))
			i += 2
			text = i
			continue
		case c == '`':
			run := i
			for run < len(s) && s[run] == '`' {
				run++
			}
			ticks := s[i:run]
			if end := strings.Index(s[run:], ticks); end >= 0 {
				flush(i)
				code := s[run : run+end]
				if strings.HasPrefix(code, " ") && strings.HasSuffix(code, " ") && strings.TrimSpace(code) != "" {
					code = code[1 : len(code)-1]
				}
				b.WriteString("<code>" + template.HTMLEscapeString(code) + "</code>")
				i = run + end + len(ticks)
				text = i
				continue
			}
			i = run
			continue
		case c == '[':
			if label, url, n, ok := mdLink(s[i:]); ok {
				flush(i)
				if webURL(url) != "" {
					b.WriteString(`<a href="` + template.HTMLEscapeString(url) + `" target="_blank" rel="noopener">` + mdInline(label, depth+1) + `</a>`)
				} else {
					b.WriteString(mdInline(label, depth+1) + " (" + template.HTMLEscapeString(url) + ")")
				}
				i += n
				text = i
				continue
			}
		case c == '<':
			if end := strings.IndexByte(s[i:], '>'); end > 0 && webURL(s[i+1:i+end]) != "" && !strings.ContainsAny(s[i+1:i+end], " \t") {
				flush(i)
				u := s[i+1 : i+end]
				b.WriteString(`<a href="` + template.HTMLEscapeString(u) + `" target="_blank" rel="noopener">` + template.HTMLEscapeString(u) + `</a>`)
				i += end + 1
				text = i
				continue
			}
		case c == 'h' && mdBareURL.MatchString(s[i:]) && mdBareURL.FindStringIndex(s[i:])[0] == 0:
			// Left to linkify with the plain text, so it is not read as emphasis.
			loc := mdBareURL.FindStringIndex(s[i:])
			i += loc[1]
			continue
		case c == '*' || c == '_' || c == '~':
			if tag, inner, n, ok := mdEmphasis(s, i); ok {
				flush(i)
				b.WriteString("<" + tag + ">" + mdInline(inner, depth+1) + "</" + tag + ">")
				i += n
				text = i
				continue
			}
		}
		i++
	}
	flush(len(s))
	return b.String()
}

// mdLink reads "[label](url)" at the start of s.
func mdLink(s string) (label, url string, n int, ok bool) {
	depth := 0
	for j := 0; j < len(s); j++ {
		switch s[j] {
		case '\\':
			j++
		case '[':
			depth++
		case ']':
			depth--
			if depth == 0 {
				if j+1 >= len(s) || s[j+1] != '(' {
					return "", "", 0, false
				}
				end := strings.IndexByte(s[j+2:], ')')
				if end < 0 {
					return "", "", 0, false
				}
				target := strings.TrimSpace(s[j+2 : j+2+end])
				if sp := strings.IndexAny(target, " \t"); sp >= 0 {
					target = target[:sp] // drop a "title"
				}
				target = strings.TrimSuffix(strings.TrimPrefix(target, "<"), ">")
				return s[1:j], target, j + 3 + end, target != ""
			}
		}
	}
	return "", "", 0, false
}

// mdEmphasis reads **strong**, __strong__, *em*, _em_ or ~~del~~ at s[i].
func mdEmphasis(s string, i int) (tag, inner string, n int, ok bool) {
	c := s[i]
	run := 1
	if i+1 < len(s) && s[i+1] == c {
		run = 2
	}
	if c == '~' && run != 2 {
		return "", "", 0, false
	}
	delim := s[i : i+run]
	open := i + run
	if open >= len(s) || s[open] == ' ' || s[open] == c {
		return "", "", 0, false
	}
	// An underscore inside a word, as in snake_case, is text.
	if c == '_' && i > 0 && isWordByte(s[i-1]) {
		return "", "", 0, false
	}
	for j := open + 1; j+run <= len(s); j++ {
		if s[j-1] == '\\' || s[j:j+run] != delim || s[j-1] == ' ' {
			continue
		}
		if j+run < len(s) && s[j+run] == c {
			continue
		}
		if c == '_' && j+run < len(s) && isWordByte(s[j+run]) {
			continue
		}
		tag = map[int]string{1: "em", 2: "strong"}[run]
		if c == '~' {
			tag = "del"
		}
		return tag, s[open:j], j + run - i, true
	}
	return "", "", 0, false
}

func isWordByte(c byte) bool {
	return c == '_' || c >= '0' && c <= '9' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= 0x80
}
