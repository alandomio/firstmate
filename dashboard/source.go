package main

// Read-only loading of every home: backlog and archive through tasks-axi,
// executions through state/*.meta and bin/fm-crew-state.sh.

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	listFields    = "blocked_by,body,priority,created,closed,held,hold_kind,hold_reason,hold_until,links"
	archiveFields = "blocked_by,body,priority,created,closed,links"
	parallelism   = 8
	foldWidth     = 2 // folds stay few, so ordinary reads keep the other slots
	readTimeout   = 30 * time.Second
	foldTimeout   = 3 * time.Minute // a long status log folds slowly
)

var (
	truncationHint  = regexp.MustCompile(`\n\.\.\. \(truncated, \d+ chars total - use show \S+ --full to see complete text\)$`)
	archiveHeading  = regexp.MustCompile(`(?m)^## Archived.*$`)
	secondmateLine  = regexp.MustCompile(`^- (\S+) `)
	secondmateHome  = regexp.MustCompile(`\((?:host: ([^;)]+); root: [^;)]+; )?home: ([^;)]+); scope:`)
	statusStamp     = regexp.MustCompile(` ?\[(?:at|key)=[^\]]*\]`)
	crewStateReport = regexp.MustCompile(`^state: (\S+)(?: · source: [^·]+)?(?: · (.*))?$`)
)

var (
	processes = make(chan struct{}, parallelism)
	// Backlog reads have their own few slots, so the plan never waits behind
	// the slower execution reads of a busy machine.
	backlogProcesses = make(chan struct{}, 4)
)

// Source loads snapshots from the firstmate homes on this machine.
type Source struct {
	Root string // code root holding bin/
	Home string // main FM_HOME

	mu       sync.Mutex
	cache    map[string]map[string]string // full records of items list truncates
	archived map[string]archiveRead       // last archive read per home
	folds    map[string]foldedLog         // open decisions per status log
}

func (s *Source) Load(ctx context.Context) *Snapshot {
	snap := &Snapshot{Taken: time.Now()}
	homes, warnings := readHomes(s.Home)
	snap.Homes, snap.Warnings = homes, warnings
	loaded := make([]homeData, len(homes))
	var wg sync.WaitGroup
	for i, h := range homes {
		if h.Remote == "" {
			wg.Go(func() { loaded[i] = s.loadHome(ctx, h) })
		}
	}
	wg.Wait()
	if len(homes) > 0 {
		codes, err := readCodes(filepath.Join(homes[0].Path, "data", "question-codes.tsv"))
		if err != nil {
			snap.Warnings = append(snap.Warnings, "codici delle domande non letti: "+err.Error())
		}
		snap.Codes = codes
	}
	for _, d := range loaded {
		snap.Items = append(snap.Items, d.items...)
		snap.Runs = append(snap.Runs, d.runs...)
		snap.Warnings = append(snap.Warnings, d.warnings...)
	}
	return snap
}

type homeData struct {
	items    []Item
	runs     []Run
	warnings []string
}

// loadHome reads one home's three sources side by side.
func (s *Source) loadHome(ctx context.Context, h Home) homeData {
	var d homeData
	if _, err := os.Stat(h.Path); err != nil {
		d.warnings = append(d.warnings, fmt.Sprintf("%s: casa non leggibile (%v)", h.Name, err))
		return d
	}
	var items, archived []Item
	var itemsErr, archiveErr, runsErr error
	var wg sync.WaitGroup
	wg.Go(func() { items, itemsErr = s.backlog(ctx, h) })
	wg.Go(func() { archived, archiveErr = s.archive(ctx, h) })
	wg.Go(func() { d.runs, runsErr = s.runs(ctx, h) })
	wg.Wait()
	d.items = append(items, withoutIDs(archived, items)...)
	for _, e := range []struct {
		what string
		err  error
	}{{"piano non letto", itemsErr}, {"archivio non letto", archiveErr}, {"esecuzioni non lette", runsErr}} {
		if e.err != nil {
			d.warnings = append(d.warnings, fmt.Sprintf("%s: %s: %v", h.Name, e.what, e.err))
		}
	}
	return d
}

func withoutIDs(items, drop []Item) []Item {
	seen := map[string]bool{}
	for _, it := range drop {
		seen[it.ID] = true
	}
	var out []Item
	for _, it := range items {
		if !seen[it.ID] {
			seen[it.ID] = true
			out = append(out, it)
		}
	}
	return out
}

// readHomes returns the main home plus those registered in data/secondmates.md.
func readHomes(mainHome string) ([]Home, []string) {
	homes := []Home{{Name: MainHome, Path: mainHome}}
	raw, err := os.ReadFile(filepath.Join(mainHome, "data", "secondmates.md"))
	if errors.Is(err, fs.ErrNotExist) {
		return homes, nil
	}
	if err != nil {
		return homes, []string{fmt.Sprintf("elenco dei secondi ufficiali non letto: %v", err)}
	}
	var warnings []string
	for _, line := range strings.Split(string(raw), "\n") {
		name := secondmateLine.FindStringSubmatch(line)
		if name == nil {
			continue
		}
		m := secondmateHome.FindStringSubmatch(line)
		if m == nil {
			warnings = append(warnings, name[1]+": casa non indicata in secondmates.md")
			continue
		}
		homes = append(homes, Home{Name: name[1], Path: strings.TrimSpace(m[2]), Remote: m[1]})
	}
	return homes, warnings
}

// homeEnv addresses one home and drops overrides that would redirect the read.
func homeEnv(home string) []string {
	var env []string
	for _, kv := range os.Environ() {
		key, _, _ := strings.Cut(kv, "=")
		switch {
		case key == "FM_HOME", key == "TASKS_AXI_FILE", key == "TASKS_AXI_BACKEND",
			strings.HasPrefix(key, "FM_") && strings.HasSuffix(key, "_OVERRIDE"):
			continue
		}
		env = append(env, kv)
	}
	return append(env, "FM_HOME="+home, "FM_CREW_STATE_NO_FORGE=1")
}

func run(ctx context.Context, dir string, env []string, name string, args ...string) (string, error) {
	return runFor(ctx, readTimeout, dir, env, name, args...)
}

func runFor(ctx context.Context, limit time.Duration, dir string, env []string, name string, args ...string) (string, error) {
	return runIn(processes, ctx, limit, dir, env, name, args...)
}

// readBacklog runs one tasks-axi read of a backlog.
func readBacklog(ctx context.Context, dir string, env []string, name string, args ...string) (string, error) {
	return runIn(backlogProcesses, ctx, readTimeout, dir, env, name, args...)
}

func runIn(slots chan struct{}, ctx context.Context, limit time.Duration, dir string, env []string, name string, args ...string) (string, error) {
	// One shared limit, so concurrent homes do not multiply the process count.
	select {
	case slots <- struct{}{}:
	case <-ctx.Done():
		return "", ctx.Err()
	}
	defer func() { <-slots }()
	ctx, cancel := context.WithTimeout(ctx, limit)
	defer cancel()
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Dir, cmd.Env = dir, env
	cmd.WaitDelay = time.Second
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String() + stdout.String())
		if len(msg) > 200 {
			msg = msg[:200]
		}
		return "", fmt.Errorf("%s: %v: %s", filepath.Base(name), err, msg)
	}
	return stdout.String(), nil
}

// reader runs one tasks-axi read against one backlog file.
type reader struct {
	// cacheKey names a full record; "" means it must always be read again.
	cacheKey func(row map[string]string) string
	call     func(ctx context.Context, args ...string) (string, error)
}

func fileVersion(path string) (string, error) {
	info, err := os.Stat(path)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("%s:%d:%d", path, info.ModTime().UnixNano(), info.Size()), nil
}

func (s *Source) backlog(ctx context.Context, h Home) ([]Item, error) {
	// A non-markdown backend has no backlog.md; its records are then never cached.
	version, err := fileVersion(filepath.Join(h.Path, "data", "backlog.md"))
	if err != nil {
		version = ""
	}
	key := func(row map[string]string) string {
		if version == "" {
			return ""
		}
		return version + "\x00" + row["id"]
	}
	wrapper := filepath.Join(s.Root, "bin", "fm-tasks-axi.sh")
	return s.read(ctx, h.Name, false, listFields, reader{cacheKey: key, call: func(ctx context.Context, args ...string) (string, error) {
		return readBacklog(ctx, h.Path, homeEnv(h.Path), wrapper, args...)
	}})
}

// archive reads done items pruned from the backlog. tasks-axi cannot list the
// archive's own section headings, so it reads a temporary copy in which only
// those headings are renamed, as a markdown backlog of its own through
// bin/fm-tasks-axi.sh; tasks-axi still does all of the parsing. Archived
// records do not change, so a read is kept until the archive file changes.
func (s *Source) archive(ctx context.Context, h Home) ([]Item, error) {
	path := filepath.Join(h.Path, "data", "done-archive.md")
	version, err := fileVersion(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	s.mu.Lock()
	kept, ok := s.archived[h.Name]
	s.mu.Unlock()
	if ok && kept.version == version {
		return kept.items, nil
	}
	tmp, env, err := archiveCopy(h.Path)
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(tmp)
	wrapper := filepath.Join(s.Root, "bin", "fm-tasks-axi.sh")
	items, err := s.read(ctx, h.Name, true, archiveFields, reader{cacheKey: func(map[string]string) string { return "" }, call: func(ctx context.Context, args ...string) (string, error) {
		return readBacklog(ctx, tmp, env, wrapper, args...)
	}})
	if err == nil {
		s.mu.Lock()
		if s.archived == nil {
			s.archived = map[string]archiveRead{}
		}
		s.archived[h.Name] = archiveRead{version, items}
		s.mu.Unlock()
	}
	return items, err
}

// archiveCopy writes the home's archive, its section headings renamed, as the
// backlog of a temporary directory, and returns that directory and the
// environment that reads it through bin/fm-tasks-axi.sh.
func archiveCopy(home string) (string, []string, error) {
	raw, err := os.ReadFile(filepath.Join(home, "data", "done-archive.md"))
	if err != nil {
		return "", nil, err
	}
	tmp, err := os.MkdirTemp("", "fm-dashboard-")
	if err != nil {
		return "", nil, err
	}
	data := filepath.Join(tmp, "data")
	if err := os.Mkdir(data, 0o700); err == nil {
		err = os.WriteFile(filepath.Join(data, "backlog.md"), archiveHeading.ReplaceAll(raw, []byte("## Done")), 0o600)
	}
	if err != nil {
		os.RemoveAll(tmp)
		return "", nil, err
	}
	return tmp, append(homeEnv(home), "FM_DATA_OVERRIDE="+data, "TASKS_AXI_BACKEND=markdown"), nil
}

type archiveRead struct {
	version string
	items   []Item
}

// read lists one file. A body list cut short keeps its excerpt, and its key
// lines, which may sit past the cut, come whole from one more list that
// carries only the key lines of every body. A captain card is read in full,
// because it shows its whole title and text; so is any cut body whose key
// lines that list could not give.
func (s *Source) read(ctx context.Context, home string, archived bool, fields string, r reader) ([]Item, error) {
	out, err := r.call(ctx, "list", "--fields", fields)
	if err != nil {
		return nil, err
	}
	rows, err := parseTable(out)
	if err != nil {
		return nil, err
	}
	var keys map[string]string
	if slices.ContainsFunc(rows, func(row map[string]string) bool { return truncationHint.MatchString(row["body"]) }) {
		if keys, err = keyBodies(ctx, r); err != nil {
			log.Printf("%s: key lines not listed, reading cut items one by one: %v", home, err)
		}
	}
	items := make([]Item, len(rows))
	errs := make([]error, len(rows))
	forEach(parallelism, len(rows), func(i int) {
		row := rows[i]
		captain := row["hold_kind"] == "captain"
		cutTitle := captain && truncationHint.MatchString(row["title"])
		cutBody := truncationHint.MatchString(row["body"])
		keyText, listed := keys[row["id"]]
		if cutTitle || cutBody && (captain || !listed) {
			full, err := s.full(ctx, r, row)
			if err != nil {
				errs[i] = err
			} else {
				row["body"], cutBody = full["body"], false
				if cutTitle {
					row["title"] = full["title"]
				}
			}
		}
		items[i] = itemFrom(home, archived, row)
		if cutBody {
			items[i].Body = truncationHint.ReplaceAllString(row["body"], "…")
			items[i].Cut, items[i].KeyText = true, keyText
			if !listed {
				items[i].KeyText = items[i].Body // the best this read has
			}
		}
	})
	return items, errors.Join(errs...)
}

// keyBodies maps each id to the key lines of its body, through
// bin/fm-tasks-axi.sh list --body-keys. An id whose key lines are themselves
// cut is left out, so it is read in full.
func keyBodies(ctx context.Context, r reader) (map[string]string, error) {
	out, err := r.call(ctx, "list", "--fields", "body", "--body-keys", strings.Join(planKeys, ","))
	if err != nil {
		return nil, err
	}
	rows, err := parseTable(out)
	if err != nil {
		return nil, err
	}
	keys := map[string]string{}
	for _, row := range rows {
		if !truncationHint.MatchString(row["body"]) {
			keys[row["id"]] = row["body"]
		}
	}
	return keys, nil
}

func (s *Source) full(ctx context.Context, r reader, row map[string]string) (map[string]string, error) {
	key := r.cacheKey(row)
	s.mu.Lock()
	cached := s.cache[key]
	s.mu.Unlock()
	if cached != nil && key != "" {
		return cached, nil
	}
	out, err := r.call(ctx, "show", row["id"], "--full")
	if err != nil {
		return nil, err
	}
	obj, err := parseObject(out)
	if err != nil {
		return nil, err
	}
	if key == "" {
		return obj, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cache == nil || len(s.cache) > 5000 {
		s.cache = map[string]map[string]string{}
	}
	s.cache[key] = obj
	return obj, nil
}

// FullItem returns the item with its untruncated title and body. An archived
// item is read again only when its body was cut, from a renamed archive copy.
func (s *Source) FullItem(ctx context.Context, snap *Snapshot, it Item) (Item, error) {
	for _, h := range snap.Homes {
		if h.Name != it.Home || h.Remote != "" || it.Archived && !it.Cut {
			continue
		}
		dir, env := h.Path, homeEnv(h.Path)
		if it.Archived {
			tmp, archiveEnv, err := archiveCopy(h.Path)
			if err != nil {
				return it, err
			}
			defer os.RemoveAll(tmp)
			dir, env = tmp, archiveEnv
		}
		wrapper := filepath.Join(s.Root, "bin", "fm-tasks-axi.sh")
		out, err := readBacklog(ctx, dir, env, wrapper, "show", it.ID, "--full")
		if err != nil {
			return it, err
		}
		obj, err := parseObject(out)
		if err != nil {
			return it, err
		}
		it.Title, it.Body = cleanTitle(obj["title"], it.Links), obj["body"]
		it.Cut, it.KeyText = false, ""
	}
	return it, nil
}

func itemFrom(home string, archived bool, row map[string]string) Item {
	val := func(k string) string {
		switch v := row[k]; v {
		case "-", "none":
			return ""
		default:
			return v
		}
	}
	it := Item{
		Home: home, Archived: archived,
		ID: row["id"], State: row["state"], Kind: val("kind"), Repo: repoName(val("repo")),
		Title:    truncationHint.ReplaceAllString(row["title"], "…"),
		Priority: val("priority"), Created: val("created"), Closed: val("closed"),
		Held: row["held"] == "yes", HoldKind: val("hold_kind"),
		HoldReason: val("hold_reason"), HoldUntil: val("hold_until"),
		Body: row["body"],
	}
	if v := val("blocked_by"); v != "" {
		it.BlockedBy = strings.Split(v, ",")
	}
	if v := val("links"); v != "" {
		for _, part := range strings.Split(v, ",") {
			if kind, url, ok := strings.Cut(part, ":"); ok {
				it.Links = append(it.Links, Link{kind, url})
			}
		}
	}
	it.Title = cleanTitle(it.Title, it.Links)
	return it
}

// cleanTitle drops the completion links tasks-axi repeats inside a title.
func cleanTitle(title string, links []Link) string {
	for _, l := range links {
		title = strings.TrimSpace(strings.ReplaceAll(title, " "+l.URL, ""))
	}
	return title
}

// repoName shortens a repo recorded as an absolute checkout path.
func repoName(repo string) string {
	if filepath.IsAbs(repo) {
		return filepath.Base(repo)
	}
	return repo
}

func forEach(width, n int, fn func(int)) {
	var wg sync.WaitGroup
	slots := make(chan struct{}, width)
	for i := range n {
		slots <- struct{}{}
		wg.Go(func() {
			defer func() { <-slots }()
			fn(i)
		})
	}
	wg.Wait()
}

// runs lists the ordinary executions of a home. Secondmates are persistent
// agents, not executions, and remote ones live on another machine.
func (s *Source) runs(ctx context.Context, h Home) ([]Run, error) {
	metas, err := filepath.Glob(filepath.Join(h.Path, "state", "*.meta"))
	if err != nil {
		return nil, err
	}
	sort.Strings(metas)
	var runs []Run
	var errs []error
	for _, path := range metas {
		raw, err := os.ReadFile(path)
		if errors.Is(err, fs.ErrNotExist) {
			continue // cleaned up between listing and reading
		}
		if err != nil {
			errs = append(errs, err)
			continue
		}
		meta := parseMeta(string(raw))
		if meta["kind"] == "secondmate" || meta["remote_host"] != "" {
			continue
		}
		r := Run{
			Home: h.Name, ID: strings.TrimSuffix(filepath.Base(path), ".meta"),
			Kind: meta["kind"], Harness: meta["harness"], Model: meta["model"], PR: meta["pr"],
			Started: spawnTime(meta["spawn_gen"]),
		}
		if p := meta["project"]; p != "" {
			r.Project = filepath.Base(p)
		}
		r.Note = lastStatus(strings.TrimSuffix(path, ".meta") + ".status")
		runs = append(runs, r)
	}
	script := filepath.Join(s.Root, "bin", "fm-crew-state.sh")
	env := homeEnv(h.Path)
	forEach(parallelism, len(runs), func(i int) {
		runs[i].State = "unknown"
		out, err := run(ctx, h.Path, env, script, runs[i].ID)
		if err != nil {
			runs[i].Detail = "stato non leggibile"
			return
		}
		if m := crewStateReport.FindStringSubmatch(strings.TrimSpace(out)); m != nil {
			runs[i].State, runs[i].Detail = m[1], m[2]
		}
	})
	return runs, errors.Join(errs...)
}

func parseMeta(raw string) map[string]string {
	meta := map[string]string{}
	for _, line := range strings.Split(raw, "\n") {
		if k, v, ok := strings.Cut(line, "="); ok {
			meta[k] = v // the last value wins, as in the shell readers
		}
	}
	return meta
}

// spawnTime reads the epoch that opens a spawn generation such as s1796466532.1.2.
func spawnTime(gen string) time.Time {
	head, _, _ := strings.Cut(strings.TrimPrefix(gen, "s"), ".")
	n, err := strconv.ParseInt(head, 10, 64)
	if err != nil || n <= 0 {
		return time.Time{}
	}
	return time.Unix(n, 0)
}

// lastStatus returns the last line of a status log without its stamps.
func lastStatus(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	const tail = 4096
	if info, err := f.Stat(); err == nil && info.Size() > tail {
		if _, err := f.Seek(-tail, 2); err != nil {
			return ""
		}
	}
	var buf bytes.Buffer
	if _, err := buf.ReadFrom(f); err != nil {
		return ""
	}
	lines := strings.Split(strings.TrimRight(buf.String(), "\n"), "\n")
	line := statusStamp.ReplaceAllString(lines[len(lines)-1], "")
	line = strings.ToValidUTF8(line, "")
	if r := []rune(line); len(r) > 240 {
		line = string(r[:240]) + "…"
	}
	return line
}

// readCodes returns the open rows of the question-code register. A missing
// register means no code has been assigned yet.
func readCodes(path string) ([]QuestionCode, error) {
	raw, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out []QuestionCode
	for i, line := range strings.Split(string(raw), "\n") {
		f := strings.Split(line, "\t")
		if i == 0 || len(f) < 7 || f[6] != "" || !questionCode.MatchString(f[0]) {
			continue
		}
		out = append(out, QuestionCode{Code: f[0], Task: f[1], Key: f[2]})
	}
	return out, nil
}
