package main

// The verification request: the captain asks firstmate, from a task page, to
// check one task or one of its runs. It only queues a note in the main home's
// inbox; firstmate does the checking in its own conversation.

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"log"
	"net/http"
	"path/filepath"
	"slices"
	"time"
)

const (
	verifyPath    = "/verifica"
	verifyTimeout = 30 * time.Second
)

// Verification names what the captain wants checked: a task, and optionally
// one of its runs. A run carries its task's id, so RunHome, the home that
// recorded it, tells the runs of one task apart.
type Verification struct {
	Home, ID, Title, RunHome string
}

// key identifies the request on the page that offers it.
func (v Verification) key() string { return v.Home + "\x00" + v.ID + "\x00" + v.RunHome }

// Verify queues the request as a note in the main home's inbox. A second tap
// within the same minute reuses the request id, so it is not queued twice.
func (s *Source) Verify(ctx context.Context, snap *Snapshot, v Verification, at time.Time) error {
	what := fmt.Sprintf("del task %s «%s» (casa %s)", v.ID, v.Title, v.Home)
	if v.RunHome != "" {
		what = fmt.Sprintf("dell'esecuzione del task %s «%s» registrata nella casa %s", v.ID, v.Title, v.RunHome)
	}
	note := fmt.Sprintf("Dashboard: il capitano chiede una verifica %s.\n"+
		"Controlla lo stato reale del lavoro e riferisci l'esito in questa conversazione.\n", what)
	sum := sha256.Sum256([]byte(v.key() + "\x00" + at.Format("200601021504")))
	return guarded(ctx, snap.Homes[0].Path, note, filepath.Join(s.Root, "bin", "fm-inbox.sh"),
		"note", "--request-id", "dashboard-verifica-"+hex.EncodeToString(sum[:16]), "-")
}

// verify is the POST behind "Chiedi una verifica". It answers with the page the
// form came from, which then shows when the request was sent.
func (s *Server) verify(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 16<<10)
	if err := r.ParseForm(); err != nil {
		http.Error(w, "richiesta non leggibile", http.StatusBadRequest)
		return
	}
	if !s.sameOrigin(r) {
		http.Error(w, "richiesta rifiutata: ricarica la pagina e riprova", http.StatusForbidden)
		return
	}
	snap := s.snapshot()
	v := Verification{Home: r.PostFormValue("casa"), ID: r.PostFormValue("id"), RunHome: r.PostFormValue("esecuzione")}
	var found *Item
	for i := range snap.Items {
		if snap.Items[i].Home == v.Home && snap.Items[i].ID == v.ID {
			found = &snap.Items[i]
			break
		}
	}
	if found == nil {
		http.Error(w, "task non trovato: nessuna verifica chiesta", http.StatusNotFound)
		return
	}
	v.Title = found.Title
	if v.RunHome != "" {
		if !slices.ContainsFunc(runsOf(snap, *found), func(run Run) bool { return run.Home == v.RunHome }) {
			http.Error(w, "esecuzione non trovata: nessuna verifica chiesta", http.StatusNotFound)
			return
		}
	}
	// Not the request context: a closed phone must not cut the note in half.
	ctx, cancel := context.WithTimeout(context.Background(), verifyTimeout)
	defer cancel()
	now := s.now()
	if err := s.loader.Verify(ctx, snap, v, now); err != nil {
		log.Printf("verify %s/%s run=%s: %v", v.Home, v.ID, v.RunHome, err)
		http.Error(w, "verifica non chiesta, firstmate non è stato avvisato: "+err.Error(), http.StatusBadGateway)
		return
	}
	s.mu.Lock()
	s.verified[v.key()] = now
	s.mu.Unlock()
	http.Redirect(w, r, taskHref(v.Home, v.ID), http.StatusSeeOther)
}

// verifiedAt is when this server last sent the request for v, or zero.
func (s *Server) verifiedAt(v Verification) time.Time {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.verified[v.key()]
}
