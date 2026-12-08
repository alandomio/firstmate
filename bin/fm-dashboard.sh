#!/usr/bin/env bash
# fm-dashboard.sh - serve the web dashboard of this firstmate home.
#
# Usage: fm-dashboard.sh [--port <n>]
#        fm-dashboard.sh --help
#
# Builds dashboard/ (Go, standard library only; dashboard/go.mod pins the
# version) into the user cache and runs it in the foreground. Needs `go`,
# `tasks-axi` and `tailscale` on PATH, and `no-mistakes` for the validation
# panel of a task.
#
# It listens on this machine's Tailscale IPv4 address only (`tailscale ip -4`),
# port 8787 unless --port says otherwise, and refuses to start without one.
# There is no login: the tailnet is the access boundary, so anyone on it can
# read the pages, answer an open question and change the plan as the captain.
# Data is read only while someone is looking, at most once a minute; the first
# read after a start takes longest (tens of seconds on a busy machine, minutes
# for the open decisions of long status logs, which Serve te shows when ready).
#
# Pages: /serve-te, /board, /piano, /task/<home>/<id>, and the plan forms
# /piano/nuovo and /task/<home>/<id>/modifica. A Board card opens its task
# page in a dialog over the board. A task page renders the item's text as
# Markdown (headings, lists, quotes, code, pipe tables, emphasis, links), with
# every piece escaped and only http(s) addresses as links; the Jira block of
# bin/fm-jira-backlog.sh is shown apart, unquoted, under a link to the ticket,
# and no form offers it as text to edit: every save writes it back unchanged.
# Labels (the labels key line) show on the task page and on Board cards.
# Board's "In corso" holds only in-flight items with a run
# bin/fm-crew-state.sh reads as working or paused, or cannot read (marked
# "stato non leggibile"); an in-flight item whose runs all read
# as finished, or with no run, and no pull request sits in "Da chiudere".
# It reads $FM_HOME (default: this checkout) through bin/fm-tasks-axi.sh:
# one list of every item, whose bodies are cut at 500 characters, and one
# list --body-keys giving their key lines whole, so the plan costs two reads
# however long the backlog grows; only a captain card is read item by item, in
# full. The done archive is read the same way from a renamed copy and kept
# until the file changes; an archived item cut short is read in full from such
# a copy only when its task page opens. It also reads state/*.meta, state/*.status, the
# open-decision fold of bin/fm-classify-lib.sh, bin/fm-crew-state.sh and `no-mistakes axi
# status|rounds`, plus the local secondmate homes listed in
# data/secondmates.md; remote ones are shown as not reachable. Serve te shows
# the open codes of $FM_HOME/data/question-codes.tsv (bin/fm-question-code.sh).
#
# It has four writes, each a POST that needs the page's same-origin token and
# acts on the first tap, with no confirmation. POST /serve-te/rispondi relays
# an answer:
#   - an open status-log key: bin/fm-send.sh <task> --resolve-key <key>;
#   - a captain hold: bin/fm-captain-hold.sh answer, with --release unless the
#     item's kind is captain, so a held work item is never closed from here;
#   - then, when the card has a code, bin/fm-question-code.sh close <code>
#     in $FM_HOME;
#   - then bin/fm-inbox.sh note in $FM_HOME, naming the code, so firstmate
#     learns of the answer.
# Every answer text opens by saying it came from the dashboard.
# POST /piano/salva creates an epic, story or task (tasks-axi add --mint) or
# edits one (tasks-axi update: title, project, priority, notes, and the parent,
# target, commitment and labels key lines of docs/configuration.md "Dashboard
# plan"); the task page edits title, description, priority, labels, parent and
# target date in place, each form naming its fields in "campi" so the others
# stay as they are. POST /piano/chiudi closes one (tasks-axi done), always through
# bin/fm-tasks-axi.sh in the item's own local home; an edit refuses when the
# item changed since the form was shown, and closing refuses an item in flight,
# with active work, or held for a captain decision. Each change then reaches
# firstmate as a bin/fm-inbox.sh note in $FM_HOME saying it came from the
# dashboard. Items of a remote home are read-only here.
# POST /verifica, the "Chiedi una verifica" button of a task page and of each
# of its runs, only queues a bin/fm-inbox.sh note in $FM_HOME asking firstmate
# to check that task or run; a second tap in the same minute is not queued again.
# A target date is at risk when it is 7 days away or less, or past, while the
# epic or story still has open tasks (or none yet); Piano, the item page and
# Board flag it. It never deletes, merges, dispatches, releases or tears
# anything down.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

case ${1:-} in
  -h|--help)
    awk 'NR == 1 { next } !/^#/ { exit } { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
    exit 0
    ;;
esac

if ! command -v go >/dev/null 2>&1; then
  echo "fm-dashboard: go is not on PATH; install the version pinned in $FM_ROOT/dashboard/go.mod" >&2
  exit 1
fi

# One binary per checkout, outside every home.
key=$(printf '%s' "$FM_ROOT" | cksum | cut -d' ' -f1)
out="${XDG_CACHE_HOME:-$HOME/.cache}/firstmate/dashboard-$key"
mkdir -p "$(dirname "$out")"
(cd "$FM_ROOT/dashboard" && go build -o "$out" .)

exec "$out" --root "$FM_ROOT" --home "$FM_HOME" "$@"
