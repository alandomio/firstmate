package main

import (
	"strings"
	"testing"
)

// The samples copy the shapes of real decision texts (worker needs-decision
// lines and fm-captain-hold reasons), with made-up content.
func TestParseChoices(t *testing.T) {
	for name, tc := range map[string]struct {
		text        string
		labels      string // labels found, the recommended one starred
		advice      string
		first, last string // text of the first and last option
	}{
		"hold, bare letters": {
			"Cosa: ricaricare il credito.\nPerche ora: il servizio risponde con errore.\nOpzioni: A ricaricare e attivare l'avviso di soglia, riparte; B ricaricare soltanto, puo ripetersi; C non ricaricare, resta fermo.\nRaccomandazione: A.\nDettagli: /x/report.md",
			"A*BC", "Raccomandazione: A.", "ricaricare e attivare l'avviso di soglia, riparte", "non ricaricare, resta fermo.",
		},
		"hold, letters and commas": {
			"Cosa e dove: unire due correzioni.\nOpzioni: A, unire entrambe in una finestra serale; B, solo il riavvio automatico; C, aspettare (nessun intervento).\nRaccomandazione: A.\nLink: https://example.test/mr/1",
			"A*BC", "Raccomandazione: A.", "unire entrambe in una finestra serale", "aspettare (nessun intervento).",
		},
		"hold, letters and full stops": {
			"Cosa: togliere le chiavi dal repository. Opzioni: A, ruotarle e toglierle dai file. B, solo toglierle dai file. C, lasciare tutto.\nRaccomandazione: A.",
			"A*BC", "Raccomandazione: A.", "ruotarle e toglierle dai file", "lasciare tutto.",
		},
		"worker, numbered in parentheses": {
			"Project demo: the worker stopped after sampling. Options: (1) resume - relaunch the worker to write the MR (one short session); (2) drop - close the task. Recommend (1): the measurements are done.",
			"1*2", "Recommend (1): the measurements are done.", "resume - relaunch the worker to write the MR (one short session)", "drop - close the task.",
		},
		"worker, spelled options": {
			"NOT blocking. DECISION on demo: how strict the floor is. Option A: keep strict as shipped - safest. Option B: run 5 consumers by day. Option C: let consumers move. Recommendation: A now, revisit later.",
			"A*BC", "Recommendation: A now, revisit later.", "keep strict as shipped - safest.", "let consumers move.",
		},
		"lowercase in parentheses": {
			"Production: decide key rotation. Options: (a) rotate all keys after the fix; (b) rotate only external keys; (c) no rotation. Recommendation (a), because exposure cannot be ruled out.",
			"a*bc", "Recommendation (a), because exposure cannot be ruled out.", "rotate all keys after the fix", "no rotation.",
		},
		"recommended inside the marker": {
			"Prima di unire. Opzioni: (1, consigliata) unire e applicare; (2) solo la prima ora; (3) rimandare tutto. MR: https://example.test/mr/99",
			"1*23", "", "unire e applicare", "rimandare tutto",
		},
		"recommended inside the text": {
			"Realignment stopped at diff: A accept and proceed (recommended) / B leave the tenant out. Relayed.",
			"A*B", "", "accept and proceed", "leave the tenant out.",
		},
		"bare numbers after a heading": {
			"Domotica: la luce non ha unique_id.\nOpzioni: 1 aggiungere unique_id e riavviare; 2 provare dall'interfaccia; 3 lasciarla senza area.\nRaccomandazione: 1, come modifica separata.",
			"1*23", "Raccomandazione: 1, come modifica separata.", "aggiungere unique_id e riavviare", "lasciarla senza area.",
		},
		"bare lowercase letters, dash separated": {
			"Produzione: 3 interventi di prova su clienti reali - Opzioni: a annullarli, scrittura in produzione; b lasciarli e avvisare il cliente - Raccomando a, dopo il rilascio - Report: /x/report.md",
			"a*b", "Raccomando a, dopo il rilascio", "annullarli, scrittura in produzione", "lasciarli e avvisare il cliente",
		},
		"numbered lines": {
			"Cosa: prova sul telefono.\nOpzioni:\n1. il capitano abbina il tablet\n2. si accetta il rischio\nRaccomandazione: opzione 1 appena possibile.",
			"1*2", "Raccomandazione: opzione 1 appena possibile.", "il capitano abbina il tablet", "si accetta il rischio",
		},
		"unlabelled, or": {
			"Post the drafted reply? Options: approve posting (plain group message) or drop it if already answered (nothing posted). Recommendation: post unless already answered. Draft: /x/draft.html",
			"AB", "Recommendation: post unless already answered.", "approve posting (plain group message)", "drop it if already answered (nothing posted).",
		},
		"unlabelled, semicolons, recommended by words": {
			"Strumenti per le automazioni. Opzioni: installare playwright-cli con la sua skill; aggiungere crawl4ai per lo scraping; nessuna. Raccomandato: playwright-cli, crawl4ai solo se serve. Link: /x/report.md",
			"A*BC", "Raccomandato: playwright-cli, crawl4ai solo se serve.", "installare playwright-cli con la sua skill", "nessuna.",
		},
		"two recommended": {
			"Opzioni: (1) adesso; (2) dopo; (3) mai. Raccomandazione: B o C oggi.",
			"123", "Raccomandazione: B o C oggi.", "adesso", "mai.",
		},
		"two questions with their own lists": {
			"Restano due domande.\n1) Il punto sbagliato. Opzioni: (a) lo corregge il cliente (consigliata); (b) lo correggiamo noi.\n2) Mandare il messaggio, oppure aspettare.\nRaccomandazione: mandare subito il messaggio.",
			"", "", "", "",
		},
		"list inside question one of two": {
			"Two edge cases. (1) Which outcomes print a receipt: option A keep all; option B only closing outcomes; option C only done. Recommendation B, because it is clearer. (2) Document header: the code or the display name. Recommendation: the display name.",
			"", "", "", "",
		},
		"questions under the heading": {
			"Domande e opzioni:\n1) Il telefono è Android o iPhone? Android = gratis.\n2) Restare su Zepp oppure cambiare?",
			"", "", "", "",
		},
		"numbered findings without a heading": {
			"Design proposal done. KEY FINDINGS: (1) only 5 replicas fit; (2) 11 freezes in 15 days; (3) the orchestrator does not scale on CPU.",
			"", "", "", "",
		},
		"decisions are questions": {
			"Piano pronto. Decisioni: (1) release di arrivo: 2026.11 oppure 2026.10; (2) Alexa: restare oppure cambiare; (3) finestra domenica.",
			"", "", "", "",
		},
		"numbered questions, the last with letters": {
			"Photos not sent, three choices for the captain.\n1) Raise the limit now. If yes: sent today.\n2) Shrink photos in the app. If no: it returns.\n3) Wording: A = only the rows; B = also the top indicator; C = rows show the count.\nRecommendation: 1 yes, 2 yes, 3 option B.",
			"", "", "", "",
		},
		"blocker without choices": {
			"Pixel dropped off adb again; cannot take the AFTER shot until it is reconnected.",
			"", "", "", "",
		},
		"prose with or in a long list": {
			"Quattro scelte prima di costruire - dove vive il codice - firstmate consigliato, oppure il backend, oppure il repo Android; dove gira - la workstation, oppure una Lambda.",
			"", "", "", "",
		},
		"question mark inside a url is no question": {
			"Opzioni: (A) logins of its own; (B) keep the copy and use the ?tenant= switch. Recommend A.",
			"A*B", "Recommend A.", "logins of its own", "keep the copy and use the ?tenant= switch.",
		},
	} {
		c := parseChoices(tc.text)
		labels := ""
		for _, o := range c.Options {
			labels += o.Label
			if o.Recommended {
				labels += "*"
			}
		}
		if labels != tc.labels {
			t.Errorf("%s: labels %q, want %q", name, labels, tc.labels)
			continue
		}
		if labels == "" {
			if c.Before != tc.text || c.Recommendation != "" {
				t.Errorf("%s: a text without options must stay whole: %+v", name, c)
			}
			continue
		}
		if c.Recommendation != tc.advice {
			t.Errorf("%s: advice %q, want %q", name, c.Recommendation, tc.advice)
		}
		if first, last := c.Options[0].Text, c.Options[len(c.Options)-1].Text; first != tc.first || last != tc.last {
			t.Errorf("%s: options %q ... %q", name, first, last)
		}
		// The options and the recommendation have their own rows.
		shown := c.Before + "\n" + c.After
		if strings.Contains(shown, tc.last) || tc.advice != "" && strings.Contains(shown, tc.advice) {
			t.Errorf("%s: shown twice: %q", name, shown)
		}
	}
}

func TestParseChoicesKeepsTheTextAround(t *testing.T) {
	c := parseChoices("Cosa: ricaricare.\nOpzioni: A si; B no.\nRaccomandazione: A.\nDettagli: /x/report.md")
	if c.Before != "Cosa: ricaricare." || c.After != "Dettagli: /x/report.md" {
		t.Errorf("before %q after %q", c.Before, c.After)
	}
}

func TestSplitHead(t *testing.T) {
	long := "create a dedicated user on the tenant, link the operator to it, and release an app version with the new screens: it is a production change"
	if title, detail := splitHead(long); title != "create a dedicated user on the tenant" || !strings.HasPrefix(detail, "link the operator") {
		t.Errorf("split = %q / %q", title, detail)
	}
	if title, detail := splitHead("leave it"); title != "leave it" || detail != "" {
		t.Errorf("short = %q / %q", title, detail)
	}
}

func TestProse(t *testing.T) {
	got := string(prose("Cosa: unire <b>. Perché ora: scade. Link: https://example.test/mr/1.\n\nSeconda riga"))
	want := `<p>Cosa: unire &lt;b&gt;.<br>Perché ora: scade.<br>Link: <a href="https://example.test/mr/1" target="_blank" rel="noopener">https://example.test/mr/1</a>.</p><p>Seconda riga</p>`
	if got != want {
		t.Errorf("prose =\n%s\nwant\n%s", got, want)
	}
	if got := string(prose("Due domande. 1) prima; 2) seconda.")); !strings.Contains(got, "<br>1) prima;<br>2) seconda.") {
		t.Errorf("numbered = %s", got)
	}
}
