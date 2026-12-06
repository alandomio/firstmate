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
# read the pages and answer an open question as the captain.
# Data is read only while someone is looking, at most once a minute; the first
# read after a start takes longest (tens of seconds on a busy machine, minutes
# for the open decisions of long status logs, which Serve te shows when ready).
#
# Pages: /serve-te, /board, /piano, /task/<home>/<id>.
# It reads $FM_HOME (default: this checkout) through bin/fm-tasks-axi.sh,
# tasks-axi, state/*.meta, state/*.status, the open-decision fold of
# bin/fm-classify-lib.sh, bin/fm-crew-state.sh and `no-mistakes axi
# status|rounds`, plus the local secondmate homes listed in
# data/secondmates.md; remote ones are shown as not reachable.
#
# Its one write is POST /serve-te/rispondi, which needs the page's same-origin
# token and relays an answer on the first tap, with no confirmation:
#   - an open status-log key: bin/fm-send.sh <task> --resolve-key <key>;
#   - a captain hold: bin/fm-captain-hold.sh answer, with --release unless the
#     item's kind is captain, so a held work item is never closed from here;
#   - then bin/fm-inbox.sh note in $FM_HOME, so firstmate learns of the answer.
# Every answer text opens by saying it came from the dashboard. "Not relevant
# any more" is sent through the same commands as an answer saying so.
# It never merges, releases or tears anything down.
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
