package main

// tasks-axi prints TOON for `list` and `show` and offers no JSON for reads, so
// this file decodes the two shapes the dashboard reads: a `tasks[N]{cols}:`
// table and a `task:` object.

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

var (
	tableHeader = regexp.MustCompile(`^tasks\[(\d+)\]\{([^}]*)\}:$`)
	countLine   = regexp.MustCompile(`(?m)^count: (\d+)`)
)

// parseTable returns one map per row of a `tasks-axi list` output.
// A row count that does not match the header is an error, never a short list.
func parseTable(out string) ([]map[string]string, error) {
	lines := strings.Split(out, "\n")
	for i, line := range lines {
		m := tableHeader.FindStringSubmatch(line)
		if m == nil {
			continue
		}
		want, err := strconv.Atoi(m[1])
		if err != nil {
			return nil, err
		}
		cols := strings.Split(m[2], ",")
		rows := make([]map[string]string, 0, want)
		for _, raw := range lines[i+1:] {
			if !strings.HasPrefix(raw, "  ") {
				break
			}
			values, err := splitRow(raw[2:])
			if err != nil {
				return nil, err
			}
			if len(values) != len(cols) {
				return nil, fmt.Errorf("row has %d values for %d columns", len(values), len(cols))
			}
			row := make(map[string]string, len(cols))
			for j, c := range cols {
				row[c] = values[j]
			}
			rows = append(rows, row)
		}
		if len(rows) != want {
			return nil, fmt.Errorf("expected %d rows, read %d", want, len(rows))
		}
		return rows, nil
	}
	if m := countLine.FindStringSubmatch(out); m != nil && m[1] == "0" {
		return nil, nil
	}
	return nil, errors.New("unrecognised tasks-axi list output")
}

// parseObject returns the fields of a `tasks-axi show` output.
func parseObject(out string) (map[string]string, error) {
	lines := strings.Split(out, "\n")
	for i, line := range lines {
		if line != "task:" {
			continue
		}
		obj := map[string]string{}
		for _, raw := range lines[i+1:] {
			if !strings.HasPrefix(raw, "  ") {
				break
			}
			key, value, ok := strings.Cut(raw[2:], ": ")
			if !ok {
				continue
			}
			v, rest, err := readValue(value, false)
			if err != nil || rest != "" {
				return nil, fmt.Errorf("field %s: unreadable value", key)
			}
			obj[key] = v
		}
		return obj, nil
	}
	return nil, errors.New("unrecognised tasks-axi show output")
}

func splitRow(s string) ([]string, error) {
	var values []string
	for {
		v, rest, err := readValue(s, true)
		if err != nil {
			return nil, err
		}
		values = append(values, v)
		if rest == "" {
			return values, nil
		}
		if rest[0] != ',' {
			return nil, errors.New("missing delimiter between values")
		}
		s = rest[1:]
	}
}

// readValue reads one quoted or bare value and returns what follows it.
func readValue(s string, delimited bool) (string, string, error) {
	if !strings.HasPrefix(s, `"`) {
		if delimited {
			if i := strings.IndexByte(s, ','); i >= 0 {
				return s[:i], s[i:], nil
			}
		}
		return s, "", nil
	}
	var b strings.Builder
	for i := 1; i < len(s); i++ {
		switch c := s[i]; c {
		case '"':
			return b.String(), s[i+1:], nil
		case '\\':
			i++
			if i >= len(s) {
				return "", "", errors.New("unterminated escape")
			}
			switch s[i] {
			case 'n':
				b.WriteByte('\n')
			case 'r':
				b.WriteByte('\r')
			case 't':
				b.WriteByte('\t')
			case 'u':
				if i+4 >= len(s) {
					return "", "", errors.New("short unicode escape")
				}
				n, err := strconv.ParseUint(s[i+1:i+5], 16, 32)
				if err != nil {
					return "", "", err
				}
				b.WriteRune(rune(n))
				i += 4
			default:
				b.WriteByte(s[i])
			}
		default:
			b.WriteByte(c)
		}
	}
	return "", "", errors.New("unterminated quoted value")
}
