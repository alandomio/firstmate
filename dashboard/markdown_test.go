package main

import (
	"strings"
	"testing"
)

func TestMarkdown(t *testing.T) {
	src := strings.Join([]string{
		"## Obiettivo",
		"Una **Identità** per _persona_, `codice <b>`, snake_case_name e ~~vecchio~~.",
		"Seconda riga con https://example.com/a_b_c. e [link](https://example.com/x) e [male](javascript:alert(1)).",
		"",
		"* uno",
		"* due con `x`",
		"  * annidato",
		"",
		"3. terzo",
		"4. quarto",
		"",
		"| Fatto | Valore |",
		"| --- | ---: |",
		"| Righe `users` | 436 |",
		"| a \\| b | **0** |",
		"",
		"> citato",
		"> - in elenco",
		"",
		"```",
		"<script>alert(1)</script>",
		"```",
		"",
		"---",
		"<img src=x onerror=alert(1)>",
	}, "\n")
	got := string(markdown(src))
	for _, want := range []string{
		"<h3>Obiettivo</h3>",
		"<strong>Identità</strong>", "<em>persona</em>", "<code>codice &lt;b&gt;</code>", "snake_case_name", "<del>vecchio</del>",
		"<br>Seconda riga",
		`<a href="https://example.com/a_b_c" target="_blank" rel="noopener">https://example.com/a_b_c</a>.`,
		`<a href="https://example.com/x" target="_blank" rel="noopener">link</a>`,
		"male (javascript:alert(1))",
		"<ul><li>uno</li><li>due con <code>x</code><ul><li>annidato</li></ul></li></ul>",
		`<ol start="3"><li>terzo</li><li>quarto</li></ol>`,
		"<th>Fatto</th>", `<th class="al-right">Valore</th>`, "<td>Righe <code>users</code></td>", "<td>a | b</td>", `<td class="al-right"><strong>0</strong></td>`,
		"<blockquote><p>citato</p><ul><li>in elenco</li></ul></blockquote>",
		"<pre><code>&lt;script&gt;alert(1)&lt;/script&gt;</code></pre>",
		"<hr>",
		"&lt;img src=x onerror=alert(1)&gt;",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("missing %q in\n%s", want, got)
		}
	}
	if strings.Contains(got, "<script") || strings.Contains(got, "<img") || strings.Contains(got, `href="javascript`) {
		t.Errorf("raw HTML or a script link got through:\n%s", got)
	}
}

func TestDescriptionSplitsTheJiraBlock(t *testing.T) {
	body := "Nota di firstmate.\njira-sync: GOP-1 · Epic · In corso · aperto · https://example.atlassian.net/browse/GOP-1\n> ## Obiettivo\n>\n> * punto\njira-sync: fine GOP-1\nNota dopo."
	notes, jira := description(body)
	if jira == nil || jira.Key != "GOP-1" || jira.Type != "Epic" || jira.Status != "In corso" || jira.URL != "https://example.atlassian.net/browse/GOP-1" {
		t.Fatalf("jira = %+v", jira)
	}
	if string(jira.Text) != "<h3>Obiettivo</h3><ul><li>punto</li></ul>" {
		t.Errorf("jira text = %s", jira.Text)
	}
	if string(notes) != "<p>Nota di firstmate.<br>Nota dopo.</p>" {
		t.Errorf("notes = %s", notes)
	}
	// An unclosed block is shown as written.
	if _, jira := description("jira-sync: GOP-1 · Epic\n> testo"); jira != nil {
		t.Error("an unclosed block must not be split")
	}
}
