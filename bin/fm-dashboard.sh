#!/usr/bin/env bash
# fm-dashboard.sh - serve the read-only web dashboard of this firstmate home.
#
# Usage: fm-dashboard.sh [--port <n>]
#        fm-dashboard.sh --help
#
# Builds dashboard/ (Go, standard library only; dashboard/go.mod pins the
# version) into the user cache and runs it in the foreground. Needs `go`,
# `tasks-axi` and `tailscale` on PATH.
#
# It listens on this machine's Tailscale IPv4 address only (`tailscale ip -4`),
# port 8787 unless --port says otherwise, and refuses to start without one.
# There is no login: the tailnet is the access boundary.
# Data is read only while someone is looking, at most once a minute; the first
# read after a start takes longest (tens of seconds on a busy machine).
#
# Pages: /board, /piano, /task/<home>/<id>. It writes nothing in any home.
# It reads $FM_HOME (default: this checkout) through bin/fm-tasks-axi.sh,
# tasks-axi, state/*.meta, state/*.status and bin/fm-crew-state.sh, plus the
# local secondmate homes listed in data/secondmates.md; remote ones are shown
# as not reachable.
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
