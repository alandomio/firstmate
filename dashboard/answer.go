package main

// The answer write: relaying the captain's answer through the same guarded
// commands a chat answer uses. Nothing here writes a home's files; the other
// writes, to the plan, are in edit.go.

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"time"
)

const (
	answerPath    = "/serve-te/rispondi"
	answerLimit   = 4000
	answerTimeout = 5 * time.Minute // fm-send folds the whole status log twice
	fromDashboard = "Risposta del capitano (dalla dashboard): "
)

// Answer sends text as the captain's answer to card, closes the card's code in
// the main home's question-code register, then tells that home's firstmate
// through its note inbox. delivered stays true when only those last steps
// failed, so the answer is never sent twice.
func (s *Source) Answer(ctx context.Context, snap *Snapshot, card Ask, text string) (delivered bool, err error) {
	var home *Home
	for i := range snap.Homes {
		if snap.Homes[i].Name == card.Home && snap.Homes[i].Remote == "" {
			home = &snap.Homes[i]
		}
	}
	if home == nil {
		return false, fmt.Errorf("casa %s non raggiungibile", card.Home)
	}
	message := fromDashboard + text
	bin := func(name string) string { return filepath.Join(s.Root, "bin", name) }
	if card.Hold() {
		tmp, err := os.MkdirTemp("", "fm-dashboard-")
		if err != nil {
			return false, err
		}
		defer os.RemoveAll(tmp)
		file := filepath.Join(tmp, "decision.txt")
		if err := os.WriteFile(file, []byte(message+"\n"), 0o600); err != nil {
			return false, err
		}
		args := []string{"answer", card.Task, "--decision-file", file}
		if card.Release() {
			args = append(args, "--release")
		}
		if err := guarded(ctx, home.Path, "", bin("fm-captain-hold.sh"), args...); err != nil {
			return false, err
		}
	} else if err := guarded(ctx, home.Path, "", bin("fm-send.sh"), card.Task, "--resolve-key", card.Key, message); err != nil {
		return false, err
	}

	what := card.Task
	if card.Key != "" {
		what += " [key=" + card.Key + "]"
	}
	if card.Code != "" {
		what = card.Code + " (" + what + ")"
	}
	main := snap.Homes[0].Path
	var missed []string
	if card.Code != "" {
		if err := guarded(ctx, main, "", bin("fm-question-code.sh"), "close", card.Code); err != nil {
			missed = append(missed, fmt.Sprintf("il codice %s non è stato chiuso: %v", card.Code, err))
		}
	}
	sum := sha256.Sum256([]byte(card.ID + "\x00" + card.Version() + "\x00" + message))
	note := fmt.Sprintf("Dashboard, coda Serve te: %s registrata per %s (casa %s).\n%s\n",
		map[bool]string{true: "decisione", false: "risposta"}[card.Hold()], what, card.Home, message)
	if err := guarded(ctx, main, note, bin("fm-inbox.sh"), "note", "--request-id", "dashboard-"+hex.EncodeToString(sum[:16]), "-"); err != nil {
		missed = append(missed, fmt.Sprintf("firstmate non è stato avvisato: %v", err))
	}
	if len(missed) > 0 {
		return true, errors.New("risposta registrata, ma " + strings.Join(missed, "; "))
	}
	return true, nil
}

// guarded runs one guarded command against a home. It does not share the readers'
// process limit, so a slow page load never delays an answer.
func guarded(ctx context.Context, home, stdin, name string, args ...string) error {
	_, err := guardedOut(ctx, home, stdin, name, args...)
	return err
}

// guardedOut is guarded returning the command's standard output.
func guardedOut(ctx context.Context, home, stdin, name string, args ...string) (string, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Dir, cmd.Env = home, homeEnv(home)
	cmd.Stdin = strings.NewReader(stdin)
	cmd.WaitDelay = time.Second
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String() + "\n" + stdout.String())
		if r := []rune(msg); len(r) > 600 {
			msg = "…" + string(r[len(r)-600:])
		}
		return "", fmt.Errorf("%s: %v: %s", filepath.Base(name), err, msg)
	}
	return stdout.String(), nil
}

// Sending is one answer on its way, or its outcome.
type Sending struct {
	Card      Ask
	Text      string
	Running   bool
	Delivered bool
	Err       string
	At        time.Time // when it finished
}

func newToken() (string, error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

// sameOrigin accepts a POST only from a page this server generated.
func (s *Server) sameOrigin(r *http.Request) bool {
	if site := r.Header.Get("Sec-Fetch-Site"); site != "" && site != "same-origin" {
		return false
	}
	if origin := r.Header.Get("Origin"); origin != "" {
		u, err := url.Parse(origin)
		if err != nil || u.Scheme != "http" || !strings.EqualFold(u.Host, r.Host) {
			return false
		}
	}
	return subtle.ConstantTimeCompare([]byte(r.PostFormValue("csrf")), []byte(s.token)) == 1
}

// answerText reads the chosen action of the posted form.
func answerText(r *http.Request, c Ask) (string, error) {
	switch action := r.PostFormValue("azione"); {
	case action == "testo":
		text := strings.TrimSpace(strings.ReplaceAll(r.PostFormValue("testo"), "\r\n", "\n"))
		if text == "" {
			return "", errors.New("scrivi una risposta prima di inviare")
		}
		if len(text) > answerLimit {
			return "", fmt.Errorf("risposta troppo lunga: al massimo %d caratteri", answerLimit)
		}
		return text, nil
	default:
		label, ok := strings.CutPrefix(action, "opzione-")
		i := slices.IndexFunc(c.Options, func(o Option) bool { return o.Label == label })
		if !ok || i < 0 {
			return "", errors.New("scelta non riconosciuta")
		}
		if c.Decision != nil {
			// A card's option is named by its id and label.
			return "opzione " + label + " · " + c.Options[i].Title, nil
		}
		text := "opzione " + label + ": " + excerpt(c.Options[i].Text, 1500)
		return text, nil
	}
}

// answer is the one POST endpoint. It checks the request, starts the send and
// returns at once; the page shows the outcome.
func (s *Server) answer(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 64<<10)
	if err := r.ParseForm(); err != nil {
		http.Error(w, "richiesta non leggibile", http.StatusBadRequest)
		return
	}
	if !s.sameOrigin(r) {
		http.Error(w, "richiesta rifiutata: ricarica la pagina Serve te e riprova", http.StatusForbidden)
		return
	}
	id := r.PostFormValue("id")
	snap := s.snapshot()
	var card *Ask
	for _, c := range s.queue(snap).all() {
		if c.ID == id {
			card = &c
			break
		}
	}
	switch {
	case card == nil || card.Version() != r.PostFormValue("versione"):
		http.Error(w, "la domanda è cambiata o è già chiusa: nulla è stato inviato, ricarica la pagina", http.StatusConflict)
		return
	case card.Gone:
		http.Error(w, "il lavoratore di questa domanda non c'è più: rispondi in chat", http.StatusConflict)
		return
	}
	text, err := answerText(r, *card)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	s.send(snap, *card, text)
	http.Redirect(w, r, "/serve-te", http.StatusSeeOther)
}

// unread reports whether job's answer was delivered after the last read of its
// source began, so that read cannot yet show the question closed. Call it with
// mu held.
func (s *Server) unread(job *Sending, snapTaken time.Time) bool {
	read := s.foldedFrom
	if job.Card.Hold() {
		read = snapTaken
	}
	return job.Delivered && !read.After(job.At)
}

// send starts one answer unless that question is already on its way.
func (s *Server) send(snap *Snapshot, card Ask, text string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if prev := s.sent[card.ID]; prev != nil && (prev.Running || s.unread(prev, snap.Taken) && prev.Card.Version() == card.Version()) {
		return
	}
	job := &Sending{Card: card, Text: text, Running: true}
	s.sent[card.ID] = job
	s.sends.Add(1)
	go func() {
		defer s.sends.Done()
		// Not the request context: a closed phone must not cut a send in half.
		ctx, cancel := context.WithTimeout(context.Background(), answerTimeout)
		defer cancel()
		delivered, err := s.loader.Answer(ctx, snap, card, text)
		log.Printf("answer to %s: delivered=%t err=%v", card.ID, delivered, err)
		s.mu.Lock()
		defer s.mu.Unlock()
		job.Running, job.Delivered, job.At = false, delivered, s.now()
		if err != nil {
			job.Err = err.Error()
		}
		if delivered {
			// Reread both sources at the next view.
			s.readAt, s.foldedAt = s.readAt.Add(-freshFor), time.Time{}
		}
	}()
}

// outcomes applies what has been sent from here to a queue: a delivered card
// leaves it until a later read shows whether it is still open. It also returns
// the delivered answers and the sends still worth showing.
func (s *Server) outcomes(q Queue, snapTaken time.Time) (Queue, []Sending, map[string]Sending) {
	s.mu.Lock()
	defer s.mu.Unlock()
	state := map[string]Sending{}
	hidden := map[string]string{} // card id to the version answered
	var done []Sending
	for id, job := range s.sent {
		if job.Delivered {
			done = append(done, *job)
		}
		if s.unread(job, snapTaken) {
			hidden[id] = job.Card.Version()
		}
		if job.Running || job.Err != "" {
			state[id] = *job
		}
	}
	keep := func(list []Ask) []Ask {
		return slices.DeleteFunc(list, func(c Ask) bool { return hidden[c.ID] == c.Version() })
	}
	q.Recent, q.Old, q.Deferred = keep(q.Recent), keep(q.Old), keep(q.Deferred)
	sort.Slice(done, func(i, j int) bool { return done[i].At.After(done[j].At) })
	return q, done, state
}
