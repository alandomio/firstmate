#!/usr/bin/env bash
# fm-question-code.sh - the register of the captain's question codes (Q1, Q2...).
#
# Every question firstmate asks the captain carries one code, shared by chat
# and the dashboard. Codes are never renumbered or reused: the next code is
# the highest one in the register plus one.
#
# Usage:
#   fm-question-code.sh assign --task <id> [--key <key>] [--project <p>] --title <text>
#       print the open code of that task and key, or record and print the next one
#   fm-question-code.sh record <Qn> --task <id> [--key <key>] [--project <p>] --title <text> [--closed]
#       record a code already used in chat; refuses a code already in the register
#   fm-question-code.sh close <Qn>            mark the question answered or dropped
#   fm-question-code.sh lookup --task <id> [--key <key>]   print the open code, if any
#   fm-question-code.sh list [--open]         print the register
#   fm-question-code.sh path                  print the register's path
#   fm-question-code.sh --help
#
# --task is the backlog id of a held task or the task id of a worker's status
# log; --key is the decision key of that log's needs-decision line, empty for a
# hold. The register is $FM_HOME/data/question-codes.tsv (FM_DATA_OVERRIDE
# replaces $FM_HOME/data), one tab-separated row per code with the header
# code, task, key, project, title, asked_at, closed_at (UTC, ISO 8601). Tabs
# and line breaks in values become spaces. Exit 1 on a refusal, 2 on a usage
# error.
set -euo pipefail

usage() { sed -n '2,25s/^# \{0,1\}//p' "$0"; }
die() { echo "fm-question-code: $*" >&2; exit 1; }
usage_error() { echo "fm-question-code: $*" >&2; usage >&2; exit 2; }

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FM_HOME="${FM_HOME:-$(dirname "$SCRIPT_DIR")}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
REGISTER="$DATA/question-codes.tsv"
LOCK="$REGISTER.lock"
HEADER=$'code\ttask\tkey\tproject\ttitle\tasked_at\tclosed_at'

clean() { printf '%s' "$1" | tr '\t\r\n' '   '; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

lock() {
  mkdir -p "$DATA"
  local tries=0
  until mkdir "$LOCK" 2>/dev/null; do
    tries=$((tries + 1))
    [ "$tries" -lt 100 ] || die "register locked: remove $LOCK if no other fm-question-code.sh is running"
    sleep 0.1
  done
  trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT
  [ -s "$REGISTER" ] || printf '%s\n' "$HEADER" > "$REGISTER"
}

# open_code <task> <key>: the code of the open row of that task and key.
open_code() {
  [ -f "$REGISTER" ] || return 0
  awk -F'\t' -v t="$1" -v k="$2" 'NR > 1 && $2 == t && $3 == k && $7 == "" { c = $1 } END { if (c != "") print c }' "$REGISTER"
}

has_code() {
  [ -f "$REGISTER" ] && awk -F'\t' -v c="$1" 'NR > 1 && $1 == c { found = 1 } END { exit !found }' "$REGISTER"
}

next_code() {
  local last=0
  [ -f "$REGISTER" ] && last=$(awk -F'\t' 'NR > 1 && $1 ~ /^Q[0-9]+$/ { n = substr($1, 2) + 0; if (n > m) m = n } END { print m + 0 }' "$REGISTER")
  echo "Q$((last + 1))"
}

append() {  # <code> <task> <key> <project> <title> <closed_at>
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$(clean "$2")" "$(clean "$3")" "$(clean "$4")" "$(clean "$5")" "$(now)" "$6" >> "$REGISTER"
}

TASK="" KEY="" PROJECT="" TITLE="" CLOSED=0 OPEN_ONLY=0 POS=()
parse() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --task) [ $# -ge 2 ] || usage_error "--task needs a value"; TASK=$2; shift 2 ;;
      --key) [ $# -ge 2 ] || usage_error "--key needs a value"; KEY=$2; shift 2 ;;
      --project) [ $# -ge 2 ] || usage_error "--project needs a value"; PROJECT=$2; shift 2 ;;
      --title) [ $# -ge 2 ] || usage_error "--title needs a value"; TITLE=$2; shift 2 ;;
      --closed) CLOSED=1; shift ;;
      --open) OPEN_ONLY=1; shift ;;
      -*) usage_error "unknown option $1" ;;
      *) POS+=("$1"); shift ;;
    esac
  done
}

valid_code() { [[ "$1" =~ ^Q[1-9][0-9]*$ ]] || usage_error "a code looks like Q12, not '$1'"; }

cmd=${1:-}
[ $# -gt 0 ] && shift
case "$cmd" in
  -h|--help|help) usage ;;
  path) echo "$REGISTER" ;;
  assign)
    parse "$@"
    [ -n "$TASK" ] || usage_error "assign needs --task"
    [ -n "$TITLE" ] || usage_error "assign needs --title"
    [ ${#POS[@]} -eq 0 ] || usage_error "assign takes no code: the register picks the next one"
    lock
    code=$(open_code "$TASK" "$KEY")
    if [ -z "$code" ]; then
      code=$(next_code)
      append "$code" "$TASK" "$KEY" "$PROJECT" "$TITLE" ""
    fi
    echo "$code"
    ;;
  record)
    parse "$@"
    [ ${#POS[@]} -eq 1 ] || usage_error "record needs one code"
    valid_code "${POS[0]}"
    [ -n "$TASK" ] || usage_error "record needs --task"
    [ -n "$TITLE" ] || usage_error "record needs --title"
    lock
    has_code "${POS[0]}" && die "${POS[0]} is already in the register: codes are never reused"
    closed=""
    [ "$CLOSED" -eq 0 ] || closed=$(now)
    append "${POS[0]}" "$TASK" "$KEY" "$PROJECT" "$TITLE" "$closed"
    echo "${POS[0]}"
    ;;
  close)
    parse "$@"
    [ ${#POS[@]} -eq 1 ] || usage_error "close needs one code"
    valid_code "${POS[0]}"
    lock
    has_code "${POS[0]}" || die "${POS[0]} is not in the register"
    tmp=$(mktemp "$REGISTER.XXXXXX")
    awk -F'\t' -v OFS='\t' -v c="${POS[0]}" -v at="$(now)" 'NR > 1 && $1 == c && $7 == "" { $7 = at } { print }' "$REGISTER" > "$tmp"
    mv "$tmp" "$REGISTER"
    ;;
  lookup)
    parse "$@"
    [ -n "$TASK" ] || usage_error "lookup needs --task"
    open_code "$TASK" "$KEY"
    ;;
  list)
    parse "$@"
    [ -f "$REGISTER" ] || exit 0
    if [ "$OPEN_ONLY" -eq 1 ]; then
      awk -F'\t' 'NR == 1 || $7 == ""' "$REGISTER"
    else
      cat "$REGISTER"
    fi
    ;;
  "") usage_error "missing command" ;;
  *) usage_error "unknown command $cmd" ;;
esac
