package main

// Plan editing: the captain creates, edits and closes epics, stories and tasks.
// Every write goes through bin/fm-tasks-axi.sh in the item's own home, and every
// change is then told to firstmate through the main home's note inbox, as an
// answer is (answer.go). Nothing here writes a backlog file itself.

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"
)

const (
	newPath     = "/piano/nuovo"
	savePath    = "/piano/salva"
	closePath   = "/piano/chiudi"
	editTimeout = 90 * time.Second
	titleLimit  = 200
	lineLimit   = 300
	notesLimit  = 20000
	closedNote  = "Chiuso dal capitano dalla dashboard."
)

// writePaths are the only routes that accept a POST.
var writePaths = map[string]bool{answerPath: true, savePath: true, closePath: true, verifyPath: true}

var (
	repoPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._/-]{0,99}$`)
	planID      = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$`)
)

// Change is one write to one home's backlog.
type Change struct {
	Op       string // add, edit, close
	Home     string
	ID       string // "" for add
	Title    string // add, or a new title on edit
	Kind     string // add only
	Repo     string // "" leaves it as it is
	Priority string // "" leaves it as it is
	Body     *string
	Archive  bool   // keep the previous body in the home's note archive
	Event    string // what firstmate is told
	Request  string // one id per submitted form, so a second tap does nothing
}

// Args is the tasks-axi command line of the change, without the body file.
func (c Change) Args() []string {
	var args []string
	switch c.Op {
	case "add":
		args = []string{"add", c.Title, "--mint", "--kind", c.Kind, "--json"}
	case "edit":
		args = []string{"update", c.ID}
		if c.Title != "" {
			args = append(args, "--title", c.Title)
		}
		if c.Kind != "" {
			args = append(args, "--kind", c.Kind)
		}
		if c.Archive && c.Body != nil {
			args = append(args, "--archive-body")
		}
	case "close":
		return []string{"done", c.ID, "--note", closedNote}
	}
	if c.Repo != "" {
		args = append(args, "--repo", c.Repo)
	}
	if c.Priority != "" {
		args = append(args, "--priority", c.Priority)
	}
	return args
}

// WritePlan applies one change and then tells firstmate. id is the item written;
// notified is set when the change landed but firstmate was not told.
func (s *Source) WritePlan(ctx context.Context, snap *Snapshot, c Change) (id string, notified, err error) {
	var home *Home
	for i := range snap.Homes {
		if snap.Homes[i].Name == c.Home && snap.Homes[i].Remote == "" {
			home = &snap.Homes[i]
		}
	}
	if home == nil {
		return "", nil, fmt.Errorf("casa %s non raggiungibile da qui", c.Home)
	}
	args := c.Args()
	if c.Body != nil {
		tmp, err := os.MkdirTemp("", "fm-dashboard-")
		if err != nil {
			return "", nil, err
		}
		defer os.RemoveAll(tmp)
		file := filepath.Join(tmp, "body.md")
		if err := os.WriteFile(file, []byte(*c.Body), 0o600); err != nil {
			return "", nil, err
		}
		args = append(args, "--body-file", file)
	}
	out, err := guardedOut(ctx, home.Path, "", filepath.Join(s.Root, "bin", "fm-tasks-axi.sh"), args...)
	if err != nil {
		return "", nil, err
	}
	id = c.ID
	if c.Op == "add" {
		var res struct {
			Task struct{ ID string } `json:"task"`
		}
		if err := json.Unmarshal([]byte(out), &res); err != nil || res.Task.ID == "" {
			return "", nil, fmt.Errorf("creato, ma l'id assegnato non è leggibile: %s", excerpt(out, 200))
		}
		id = res.Task.ID
	}
	event := strings.ReplaceAll(c.Event, "{id}", id)
	sum := sha256.Sum256([]byte(c.Request + "\x00" + event))
	note := "Dashboard, piano: " + event + "\n"
	main := snap.Homes[0].Path
	if err := guarded(ctx, main, note, filepath.Join(s.Root, "bin", "fm-inbox.sh"), "note", "--request-id", "dashboard-piano-"+hex.EncodeToString(sum[:16]), "-"); err != nil {
		return id, fmt.Errorf("modifica registrata, ma firstmate non è stato avvisato: %w", err), nil
	}
	return id, nil, nil
}

// planText is an item body split into the key lines the form edits and the rest.
type planText struct {
	Notes                      string
	Parent, Target, Commitment string
	Labels                     string // comma-separated, as splitLabels reads them
	targetLine                 string // the target as written, kept while its date is unchanged
	jira                       string // the Jira block, kept out of the notes and written back as is
	fromJira                   string // the keys whose effective line sits in the Jira block
}

var editedKeys = []string{"parent", "target", "commitment", "labels"}

// splitBody takes out the effective (last) line of each edited key; every other
// line, earlier quoted key lines and tickets included, stays in the notes. An
// empty key line, which clears an earlier one, and a target with no date stay
// in the notes as written. The Jira block stays out of the notes whole: a key
// whose effective line sits in it keeps that line there, and an empty key line
// after it, which clears the block's, is taken out to be written back.
func splitBody(body string) planText {
	lines := strings.Split(strings.ReplaceAll(body, "\r\n", "\n"), "\n")
	start, end, block := jiraSpan(lines)
	inBlock := func(i int) bool { return block && start <= i && i <= end }
	last := map[string]int{}
	for i, line := range lines {
		if m := keyLine.FindStringSubmatch(line); m != nil {
			last[strings.ToLower(m[1])] = i
		}
	}
	var t planText
	if block {
		t.jira = strings.Join(lines[start:end+1], "\n")
	}
	drop := map[int]bool{}
	for _, key := range editedKeys {
		i, ok := last[key]
		if !ok {
			continue
		}
		value := strings.TrimSpace(keyLine.FindStringSubmatch(lines[i])[2])
		if value == "" && block && i > end && slices.ContainsFunc(lines[start:end+1], func(l string) bool {
			m := keyLine.FindStringSubmatch(l)
			return m != nil && strings.EqualFold(m[1], key)
		}) {
			drop[i] = true
			continue
		}
		switch key {
		case "parent":
			if t.Parent = strings.Trim(value, "`"); t.Parent == "" {
				continue
			}
		case "target":
			if _, err := time.Parse(time.DateOnly, isoPrefix.FindString(value)); err != nil {
				continue
			}
			t.Target = isoPrefix.FindString(value)
			t.targetLine = value
		case "commitment":
			if value == "" {
				continue
			}
			t.Commitment = value
		case "labels":
			if t.Labels = strings.Join(splitLabels(value), ", "); t.Labels == "" {
				continue
			}
		}
		if inBlock(i) {
			t.fromJira += key + " "
		} else {
			drop[i] = true
		}
	}
	var rest []string
	for i, line := range lines {
		if !drop[i] && !inBlock(i) {
			rest = append(rest, line)
		}
	}
	t.Notes = strings.TrimSpace(strings.Join(rest, "\n"))
	return t
}

// joinBody writes the notes, the Jira block as it was, and the key lines after
// them. A key cleared from was whose name is still quoted in the notes, or that
// the Jira block sets, gets an empty line, so the quote or the block does not
// win; a key the Jira block sets and the form left unchanged gets no line.
func joinBody(t, was planText) string {
	has := func(text, key string) bool {
		for _, line := range strings.Split(text, "\n") {
			if m := keyLine.FindStringSubmatch(line); m != nil && strings.EqualFold(m[1], key) {
				return true
			}
		}
		return false
	}
	lines := []string{}
	if t.Notes != "" {
		lines = append(lines, t.Notes)
	}
	if t.jira != "" {
		if len(lines) > 0 {
			lines = append(lines, "")
		}
		lines = append(lines, t.jira)
	}
	target := t.Target
	if target != "" && isoPrefix.FindString(t.targetLine) == target {
		target = t.targetLine
	}
	for _, kv := range [][4]string{{"parent", t.Parent, was.Parent, t.Parent}, {"target", target, was.Target, t.Target}, {"commitment", t.Commitment, was.Commitment, t.Commitment}, {"labels", t.Labels, was.Labels, t.Labels}} {
		switch {
		case kv[1] != "" && kv[3] == kv[2] && slices.Contains(strings.Fields(was.fromJira), kv[0]):
		case kv[1] != "":
			lines = append(lines, kv[0]+": "+kv[1])
		case has(t.jira, kv[0]) || kv[2] != "" && has(t.Notes, kv[0]):
			lines = append(lines, kv[0]+":")
		}
	}
	return strings.Join(lines, "\n")
}

// version names what an edit form was built from.
func version(it Item) string {
	sum := sha256.Sum256([]byte(it.Title + "\x00" + it.Repo + "\x00" + it.Priority + "\x00" + it.Body))
	return hex.EncodeToString(sum[:8])
}

// levelOf is the plan level of an existing item.
func levelOf(it Item) string {
	return (&Node{Item: it}).Level()
}

var levelNames = map[string]string{"epic": "epic", "story": "storia", "task": "task"}

// parentLevel is the level a parent must have; "" means none.
func parentLevel(level string) string {
	switch level {
	case "story":
		return "epic"
	case "task":
		return "story"
	}
	return ""
}

type editView struct {
	New        bool
	Level      string
	LevelName  string
	Home, ID   string
	Title      string
	Repo       string
	Priority   string
	Text       planText
	Version    string
	Request    string
	Token      string
	Homes      []string
	Parents    []*Node
	Projects   []string
	Err        string
	CanTarget  bool
	FixedRepo  bool // a project already set cannot be cleared, only changed
	FixedPrio  bool
	ParentNeed bool
}

func (s *Server) editForm(snap *Snapshot, v editView) editView {
	v.Token, v.LevelName, v.CanTarget = s.token, levelNames[v.Level], v.Level != "task"
	v.ParentNeed = v.Level != "epic"
	if v.Request == "" {
		v.Request, _ = newToken()
	}
	for _, h := range snap.Homes {
		if h.Remote == "" {
			v.Homes = append(v.Homes, h.Name)
		}
	}
	seen := map[string]bool{}
	for _, it := range snap.Items {
		if it.Repo != "" {
			seen[it.Repo] = true
		}
	}
	v.Projects = slices.Sorted(func(yield func(string) bool) {
		for p := range seen {
			if !yield(p) {
				return
			}
		}
	})
	if want := parentLevel(v.Level); want != "" {
		for _, n := range buildPlan(snap.Items).nodes {
			if n.Level() == want && n.State != "done" && !(n.Home == v.Home && n.ID == v.ID) {
				v.Parents = append(v.Parents, n)
			}
		}
		sort.SliceStable(v.Parents, func(i, j int) bool { return v.Parents[i].ID < v.Parents[j].ID })
	}
	return v
}

func (s *Server) renderEdit(w http.ResponseWriter, r *http.Request, snap *Snapshot, v editView, code int) {
	title := "Modifica " + v.ID
	if v.New {
		title = "Nuova " + levelNames[v.Level]
		if v.Level == "task" {
			title = "Nuovo task"
		}
	}
	p := s.newPage(snap, r, "piano", title)
	p.Static = true
	p.Data = s.editForm(snap, v)
	if code != http.StatusOK {
		w.WriteHeader(code)
	}
	s.render(w, "edit", p)
}

// newItem shows the empty form of a level, under the parent named by ?sotto=home/id.
func (s *Server) newItem(w http.ResponseWriter, r *http.Request) {
	snap := s.snapshot()
	q := r.URL.Query()
	level := q.Get("livello")
	if levelNames[level] == "" {
		level = "epic"
	}
	v := editView{New: true, Level: level, Home: MainHome, Repo: q.Get("progetto")}
	if home, id, ok := strings.Cut(q.Get("sotto"), "/"); ok {
		for _, n := range buildPlan(snap.Items).nodes {
			if n.Home == home && n.ID == id {
				v.Text.Parent, v.Home = id, home
				if v.Repo == "" {
					v.Repo = n.Repo
				}
			}
		}
	}
	s.renderEdit(w, r, snap, v, http.StatusOK)
}

// editable returns the item a form may change, or why not.
func editable(snap *Snapshot, home, id string) (Item, error) {
	for _, h := range snap.Homes {
		if h.Name == home && h.Remote != "" {
			return Item{}, errors.New("questa casa è su un'altra macchina: il suo piano si modifica in chat")
		}
	}
	for _, it := range snap.Items {
		if it.Home == home && it.ID == id && !it.Archived {
			if it.State == "done" {
				return it, errors.New("elemento già chiuso")
			}
			return it, nil
		}
	}
	return Item{}, errors.New("elemento non trovato nel piano")
}

func (s *Server) editItem(w http.ResponseWriter, r *http.Request) {
	snap := s.snapshot()
	it, err := editable(snap, r.PathValue("home"), r.PathValue("id"))
	if err != nil {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	full, err := s.loader.FullItem(r.Context(), snap, it)
	if err != nil {
		http.Error(w, "testo completo non letto, la modifica non è sicura: "+err.Error(), http.StatusBadGateway)
		return
	}
	v := editView{Level: levelOf(full), Home: full.Home, ID: full.ID, Title: full.Title, Repo: full.Repo,
		Priority: full.Priority, Text: splitBody(full.Body), Version: version(full)}
	v.FixedRepo, v.FixedPrio = full.Repo != "", full.Priority != ""
	s.renderEdit(w, r, snap, v, http.StatusOK)
}

// formText reads one single-line field.
func formText(r *http.Request, name, label string, limit int) (string, error) {
	v := strings.TrimSpace(r.PostFormValue(name))
	switch {
	case strings.ContainsAny(v, "\r\n"):
		return "", fmt.Errorf("%s: una riga sola", label)
	case len([]rune(v)) > limit:
		return "", fmt.Errorf("%s: al massimo %d caratteri", label, limit)
	}
	return v, nil
}

// formFields are the fields a form may name in "campi" to change only those.
var formFields = []string{"titolo", "note", "progetto", "priorita", "sotto", "data", "impegno", "etichette"}

// readForm validates a posted form into v, starting from what the page showed.
// v holds the item's current fields, so its current parent is kept as is, and
// a form of the task page that names its fields in "campi" leaves the others
// as they are.
func readForm(r *http.Request, snap *Snapshot, v *editView) error {
	was := v.Text
	want := func(string) bool { return true }
	if campi := r.PostFormValue("campi"); campi != "" && !v.New {
		named := map[string]bool{}
		for _, f := range strings.Split(campi, ",") {
			if !slices.Contains(formFields, f) {
				return fmt.Errorf("campo %q sconosciuto", f)
			}
			named[f] = true
		}
		want = func(f string) bool { return named[f] }
	}
	var err error
	if want("titolo") {
		if v.Title, err = formText(r, "titolo", "titolo", titleLimit); err != nil {
			return err
		}
	}
	if v.Title == "" {
		return errors.New("scrivi un titolo")
	}
	if strings.HasPrefix(v.Title, "-") {
		return errors.New("il titolo non può iniziare con un trattino")
	}
	if want("note") {
		v.Text.Notes = strings.TrimSpace(strings.ReplaceAll(r.PostFormValue("note"), "\r\n", "\n"))
	}
	if len(v.Text.Notes) > notesLimit {
		return fmt.Errorf("note: al massimo %d caratteri", notesLimit)
	}
	if want("progetto") {
		if v.Repo, err = formText(r, "progetto", "progetto", 100); err != nil {
			return err
		}
	}
	if v.Repo != "" && !repoPattern.MatchString(v.Repo) {
		return errors.New("progetto: solo lettere, cifre e . _ / -")
	}
	if want("priorita") {
		v.Priority = r.PostFormValue("priorita")
	}
	if v.Priority != "" && !slices.Contains([]string{"0", "1", "2", "3", "4"}, v.Priority) {
		return errors.New("priorità non valida")
	}
	if want("etichette") {
		if v.Text.Labels, err = formLabels(r.PostFormValue("etichette") + "," + r.PostFormValue("aggiungi")); err != nil {
			return err
		}
	}
	if want("sotto") {
		if v.Text.Parent, err = formText(r, "sotto", "elemento padre", 100); err != nil {
			return err
		}
	}
	if v.Text.Parent != "" && v.Text.Parent != was.Parent {
		want := parentLevel(v.Level)
		ok := false
		for _, n := range buildPlan(snap.Items).nodes {
			ok = ok || n.ID == v.Text.Parent && n.Level() == want && !(n.Home == v.Home && n.ID == v.ID)
		}
		if want == "" || !ok || !planID.MatchString(v.Text.Parent) {
			return fmt.Errorf("elemento padre %q non trovato tra le %s del piano", v.Text.Parent, map[string]string{"epic": "epic", "story": "storie"}[want])
		}
	} else if v.New && v.Level != "epic" {
		return fmt.Errorf("scegli sotto quale %s va", levelNames[parentLevel(v.Level)])
	}
	if v.Level != "task" {
		if want("data") {
			if v.Text.Target = strings.TrimSpace(r.PostFormValue("data")); v.Text.Target != "" {
				if _, err := time.Parse(time.DateOnly, v.Text.Target); err != nil {
					return errors.New("data obiettivo non valida (AAAA-MM-GG)")
				}
			}
		}
		if want("impegno") {
			if v.Text.Commitment, err = formText(r, "impegno", "impegno", lineLimit); err != nil {
				return err
			}
		}
	}
	return nil
}

const (
	labelLimit  = 50 // characters of one label
	labelsLimit = 30 // labels on one item
)

// formLabels reads labels separated by commas; blanks inside one become dashes,
// as a Jira label has none.
func formLabels(value string) (string, error) {
	if strings.ContainsAny(value, "\r\n") {
		return "", errors.New("etichette: una riga sola")
	}
	var labels []string
	for _, l := range strings.Split(value, ",") {
		l = strings.Join(strings.Fields(l), "-")
		switch {
		case l == "", slices.Contains(labels, l):
			continue
		case len([]rune(l)) > labelLimit:
			return "", fmt.Errorf("etichetta %q: al massimo %d caratteri", l, labelLimit)
		}
		labels = append(labels, l)
	}
	if len(labels) > labelsLimit {
		return "", fmt.Errorf("etichette: al massimo %d", labelsLimit)
	}
	return strings.Join(labels, ", "), nil
}

// describe lists the fields of a change for firstmate.
func describe(v editView) string {
	var parts []string
	if v.Repo != "" {
		parts = append(parts, "progetto "+v.Repo)
	}
	if v.Priority != "" {
		parts = append(parts, "priorità P"+v.Priority)
	}
	if v.Text.Parent != "" {
		parts = append(parts, "sotto "+v.Text.Parent)
	}
	if v.Text.Target != "" {
		parts = append(parts, "data obiettivo "+v.Text.Target)
	}
	if v.Text.Commitment != "" {
		parts = append(parts, "impegno: "+v.Text.Commitment)
	}
	if v.Text.Labels != "" {
		parts = append(parts, "etichette "+v.Text.Labels)
	}
	return strings.Join(parts, ", ")
}

// save creates or edits one item.
func (s *Server) save(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 64<<10)
	if err := r.ParseForm(); err != nil {
		http.Error(w, "richiesta non leggibile", http.StatusBadRequest)
		return
	}
	if !s.sameOrigin(r) {
		http.Error(w, "richiesta rifiutata: ricarica la pagina e riprova", http.StatusForbidden)
		return
	}
	request := r.PostFormValue("richiesta")
	if where, ok := s.claim(request); ok {
		http.Redirect(w, r, where, http.StatusSeeOther)
		return
	}
	defer s.release(request)
	snap := s.snapshot()
	v := editView{Home: r.PostFormValue("casa"), ID: r.PostFormValue("id"), Request: request}
	var c Change
	if v.ID == "" {
		v.New, v.Level = true, r.PostFormValue("livello")
		if levelNames[v.Level] == "" {
			http.Error(w, "livello non valido", http.StatusBadRequest)
			return
		}
		local := false
		for _, h := range snap.Homes {
			local = local || h.Name == v.Home && h.Remote == ""
		}
		if !local {
			http.Error(w, "casa non raggiungibile da qui", http.StatusBadRequest)
			return
		}
		if err := readForm(r, snap, &v); err != nil {
			v.Err = err.Error()
			s.renderEdit(w, r, snap, v, http.StatusBadRequest)
			return
		}
		c = Change{Op: "add", Home: v.Home, Title: v.Title, Kind: v.Level, Repo: v.Repo, Priority: v.Priority}
		// tasks-axi refuses an empty --body-file, so an item with no text gets none.
		if body := joinBody(v.Text, planText{}); body != "" {
			c.Body = &body
		}
		c.Event = fmt.Sprintf("il capitano ha creato %s {id} «%s» nella casa %s", levelNames[v.Level], v.Title, v.Home)
		if d := describe(v); d != "" {
			c.Event += " (" + d + ")"
		}
		if v.Text.Notes != "" {
			c.Event += ", con note"
		}
		c.Event += "."
	} else {
		it, err := editable(snap, v.Home, v.ID)
		if err != nil {
			http.Error(w, err.Error(), http.StatusConflict)
			return
		}
		full, err := s.loader.FullItem(r.Context(), snap, it)
		if err != nil {
			http.Error(w, "testo completo non letto, nulla è stato modificato: "+err.Error(), http.StatusBadGateway)
			return
		}
		v.Level, v.FixedRepo, v.FixedPrio = levelOf(full), full.Repo != "", full.Priority != ""
		if r.PostFormValue("versione") != version(full) {
			v.Version, v.Title, v.Repo, v.Priority, v.Text = version(full), full.Title, full.Repo, full.Priority, splitBody(full.Body)
			v.Err = "nel frattempo l'elemento è cambiato: nulla è stato salvato, qui sotto c'è la versione attuale"
			s.renderEdit(w, r, snap, v, http.StatusConflict)
			return
		}
		was := splitBody(full.Body)
		v.Version, v.Text = version(full), was
		v.Title, v.Repo, v.Priority = full.Title, full.Repo, full.Priority
		if err := readForm(r, snap, &v); err != nil {
			v.Err = err.Error()
			s.renderEdit(w, r, snap, v, http.StatusBadRequest)
			return
		}
		c = Change{Op: "edit", Home: v.Home, ID: v.ID}
		var what []string
		if v.Title != full.Title {
			c.Title = v.Title
			what = append(what, "titolo «"+v.Title+"»")
		}
		if v.Repo != full.Repo {
			if v.Repo == "" {
				v.Err = "il progetto non si può togliere, solo cambiare"
				s.renderEdit(w, r, snap, v, http.StatusBadRequest)
				return
			}
			c.Repo = v.Repo
			what = append(what, "progetto "+v.Repo)
		}
		if v.Priority != full.Priority {
			if v.Priority == "" {
				v.Err = "la priorità non si può togliere, solo cambiare"
				s.renderEdit(w, r, snap, v, http.StatusBadRequest)
				return
			}
			c.Priority = v.Priority
			what = append(what, "priorità P"+v.Priority)
		}
		// An existing item joins the plan as a task by gaining a parent.
		if v.Level == "task" && v.Text.Parent != "" && was.Parent == "" && full.Kind == "" {
			c.Kind = "task"
		}
		for _, f := range []struct{ label, old, now string }{
			{"elemento padre", was.Parent, v.Text.Parent}, {"data obiettivo", was.Target, v.Text.Target},
			{"impegno", was.Commitment, v.Text.Commitment}, {"etichette", was.Labels, v.Text.Labels},
		} {
			switch {
			case f.old == f.now:
			case f.now == "" && f.label == "etichette":
				what = append(what, "etichette tolte")
			case f.now == "":
				what = append(what, f.label+" tolto")
			default:
				what = append(what, f.label+" "+f.now)
			}
		}
		if v.Text.Notes != was.Notes {
			what = append(what, "note")
			c.Archive = true
		}
		if v.Text != was {
			body := joinBody(v.Text, was)
			c.Body = &body
		}
		if len(what) == 0 && c.Kind == "" {
			http.Redirect(w, r, taskHref(v.Home, v.ID), http.StatusSeeOther)
			return
		}
		c.Event = fmt.Sprintf("il capitano ha modificato %s {id} «%s» nella casa %s: %s.", levelNames[v.Level], v.Title, v.Home, strings.Join(what, ", "))
	}
	c.Request = request
	ctx, cancel := context.WithTimeout(context.Background(), editTimeout)
	defer cancel()
	id, notified, err := s.loader.WritePlan(ctx, snap, c)
	log.Printf("plan %s %s/%s: err=%v notified=%v", c.Op, c.Home, id, err, notified)
	if err != nil {
		v.Err = "non salvato: " + err.Error()
		s.renderEdit(w, r, snap, v, http.StatusBadGateway)
		return
	}
	s.recordChange(c, id, notified)
	http.Redirect(w, r, taskHref(c.Home, id), http.StatusSeeOther)
}

// closeItem closes an open item that no work is running on.
func (s *Server) closeItem(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 64<<10)
	if err := r.ParseForm(); err != nil {
		http.Error(w, "richiesta non leggibile", http.StatusBadRequest)
		return
	}
	if !s.sameOrigin(r) {
		http.Error(w, "richiesta rifiutata: ricarica la pagina e riprova", http.StatusForbidden)
		return
	}
	snap := s.refresh(true)
	home, id := r.PostFormValue("casa"), r.PostFormValue("id")
	it, err := editable(snap, home, id)
	if err == nil {
		err = closable(it, runsOf(snap, it))
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusConflict)
		return
	}
	request := "chiudi\x00" + home + "\x00" + id
	if _, busy := s.claim(request); busy {
		http.Redirect(w, r, taskHref(home, id), http.StatusSeeOther)
		return
	}
	defer s.release(request)
	c := Change{Op: "close", Home: home, ID: id, Request: request,
		Event: fmt.Sprintf("il capitano ha chiuso %s {id} «%s» nella casa %s.", levelNames[levelOf(it)], it.Title, home)}
	ctx, cancel := context.WithTimeout(context.Background(), editTimeout)
	defer cancel()
	_, notified, err := s.loader.WritePlan(ctx, snap, c)
	log.Printf("plan close %s/%s: err=%v notified=%v", home, id, err, notified)
	if err != nil {
		http.Error(w, "non chiuso: "+err.Error(), http.StatusBadGateway)
		return
	}
	s.recordChange(c, id, notified)
	http.Redirect(w, r, taskHref(home, id), http.StatusSeeOther)
}

// closable refuses items whose closing belongs to their own lifecycle.
func closable(it Item, runs []Run) error {
	switch {
	case it.State == "in_flight":
		return errors.New("è in corso: si chiude quando il lavoro finisce, oppure in chat")
	case it.Held && it.HoldKind == "captain":
		return errors.New("aspetta una tua decisione: rispondi da Serve te")
	}
	for _, run := range runs {
		if run.State == "working" || run.State == "parked" || run.State == "paused" {
			return errors.New("c'è un lavoro attivo su questo elemento: si chiude in chat")
		}
	}
	return nil
}

func taskHref(home, id string) string {
	return "/task/" + url.PathEscape(home) + "/" + url.PathEscape(id)
}

// Edited is a plan change made from here that firstmate was not told of.
type Edited struct {
	Home, ID, Event, Err string
}

// recordChange keeps a change firstmate missed for the pages and forces the
// next view to reread.
func (s *Server) recordChange(c Change, id string, notified error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if notified != nil {
		e := Edited{Home: c.Home, ID: id, Event: strings.ReplaceAll(c.Event, "{id}", id), Err: notified.Error()}
		s.edited = append([]Edited{e}, s.edited...)
		if len(s.edited) > 20 {
			s.edited = s.edited[:20]
		}
	}
	if c.Request != "" && c.Op != "close" {
		s.requests[c.Request] = taskHref(c.Home, id)
	}
	s.readAt = time.Time{}
}

// claim marks a submitted form as being saved. When the same form was already
// sent, it returns where that went instead, so a second tap saves nothing more.
func (s *Server) claim(request string) (string, bool) {
	if request == "" {
		return "", false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if where, ok := s.requests[request]; ok {
		if where == "" {
			where = "/piano" // still being saved
		}
		return where, true
	}
	if len(s.requests) > 1000 {
		s.requests = map[string]string{}
	}
	s.requests[request] = ""
	return "", false
}

// release forgets a form whose save did not happen, so it can be sent again.
func (s *Server) release(request string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.requests[request] == "" {
		delete(s.requests, request)
	}
}

func (s *Server) editedList() []Edited {
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.Clone(s.edited)
}
