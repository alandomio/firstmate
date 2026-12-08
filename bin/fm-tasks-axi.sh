#!/usr/bin/env bash
# fm-tasks-axi.sh - run tasks-axi against THIS home's backlog from any working directory.
#
# Usage: fm-tasks-axi.sh [<tasks-axi command> [args...]]
#        fm-tasks-axi.sh --help
#
# Every routine firstmate backlog read or mutation goes through this command
# rather than a bare `tasks-axi`; `fm-tasks-axi.sh <command> --help` prints
# tasks-axi's own help. Arguments reach tasks-axi as given, apart from one
# rewrite that keeps file arguments meaning what the caller meant: a relative
# value of `--to` or any `--*-file` flag (`--body-file`, `--relation-file`, ...)
# is made absolute against the caller's working directory, because tasks-axi
# starts from the backlog root instead. `--report` stays as given: tasks-axi
# stores it verbatim as a link, which lifecycle transitions record relative to
# that same root.
#
# `show` (including `view`) and `list` decode stored captain-hold reasons
# through bin/fm-hold-reason-lib.sh, which owns the field-only decoding contract.
# Decoded reasons use quoted strings so embedded line breaks remain intact.
#
# `list --body-keys <name,...>` reads every body as only its key lines: the
# body lines that start, at the body's first column, with one of the names (any
# case) followed by optional blanks and a colon, as the key lines of
# docs/configuration.md "Dashboard plan" do. `list` cuts a body at 500
# characters, which drops key lines written at its end, so this is the one read
# that returns them whole for every item at once. tasks-axi parses a private
# copy of the markdown backlog in which every other indented body line is left
# out; the backlog itself is never touched. Only `list` and a markdown backlog
# accept it; anything else is refused with exit 2.
#
# Why it exists: a bare `tasks-axi` resolves the tracked `.tasks.toml` paths
# against its working directory, so from the code root it forks the queue
# whenever the home lives elsewhere; docs/configuration.md ("Backlog backend")
# owns that rationale.
#
# Addressing is bin/fm-backlog-transition-lib.sh's fm_backlog_tasks_axi_addressing,
# the same resolution the lifecycle transitions use: tasks-axi runs from the
# configured data directory's parent, so that home's own `.tasks.toml` (or
# tasks-axi's built-in defaults, which keep the archive beside the backlog)
# supplies the adapter, done_keep, and the archive path; a markdown backlog is
# additionally pinned to `<data>/backlog.md` through TASKS_AXI_FILE. The
# environment carries the pin rather than a trailing --file so the no-command
# dashboard works too. A configured non-markdown adapter is addressed by that
# root alone, so an inherited TASKS_AXI_FILE is cleared for it.
#
# The data directory is FM_DATA_OVERRIDE, else $FM_HOME/data, else the code
# root's data/ (FM_HOME unset keeps the single-home layout unchanged).
#
# Refusals (exit 2, nothing run):
#   - tasks-axi missing from PATH;
#   - a caller-supplied --file, because this command owns the addressing and
#     tasks-axi would silently let the last --file win;
#   - `add` (or its `create` alias) with --start, so neither spelling places a
#     row In flight without the dispatch artifacts bin/fm-spawn.sh creates -
#     the task record, status file, and inbox that go with the row - which such
#     a row would lack, counting as live work nobody is doing that nothing
#     later would notice (`start <id>` stays a documented direct transition);
#   - a data directory that cannot be resolved, or whose backend configuration
#     cannot be read (bin/fm-tasks-axi-lib.sh owns that diagnostic);
#   - a markdown `<data>/backlog.md` that is itself a symlink, because the
#     first write would replace the link with a private copy, exactly the fork
#     this command exists to prevent. Lifecycle transitions refuse the same file.
# Otherwise the exit status is tasks-axi's own, unless decoding a read fails;
# in that case the decoder's nonzero status is returned.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-tasks-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-hold-reason-lib.sh"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-tasks-axi: %s\n' "$*" >&2
  exit 2
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac

CALLER_DIR=$(pwd)

absolute_from_caller() {  # <path-value>
  case "$1" in
    ''|-|/*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$CALLER_DIR" "$1" ;;
  esac
}

ARGS=()
BODY_KEYS=
body_keys_set=0
path_value_next=0
body_keys_next=0
for arg in "$@"; do
  if [ "$path_value_next" = 1 ]; then
    ARGS+=("$(absolute_from_caller "$arg")")
    path_value_next=0
    continue
  fi
  if [ "$body_keys_next" = 1 ]; then
    BODY_KEYS=$arg
    body_keys_next=0
    continue
  fi
  case "$arg" in
    --body-keys)
      body_keys_set=1
      body_keys_next=1
      ;;
    --body-keys=*)
      body_keys_set=1
      BODY_KEYS=${arg#*=}
      ;;
    --file|--file=*)
      fail "this command always addresses this home's backlog at $DATA; drop --file, or run tasks-axi directly for another backlog"
      ;;
    --start)
      case "${1:-}" in
        add|create)
          fail "add --start would place a row In flight with no dispatch record; add it Queued and let bin/fm-spawn.sh start it"
          ;;
      esac
      ARGS+=("$arg")
      ;;
    --to|--*-file)
      ARGS+=("$arg")
      path_value_next=1
      ;;
    --to=*|--*-file=*)
      ARGS+=("${arg%%=*}=$(absolute_from_caller "${arg#*=}")")
      ;;
    *)
      ARGS+=("$arg")
      ;;
  esac
done

if [ "$body_keys_set" = 1 ]; then
  [ "${1:-}" = list ] || fail "--body-keys only applies to list"
  [ "$body_keys_next" = 0 ] || fail "--body-keys needs a comma-separated list of key names"
  case ",$BODY_KEYS," in
    ,, | *,,* | *[!A-Za-z0-9_,-]*) fail "--body-keys needs a comma-separated list of key names (letters, digits, _ and -)" ;;
  esac
fi

command -v tasks-axi >/dev/null 2>&1 || fail "tasks-axi is not on PATH; run bin/fm-bootstrap.sh for the install command"

FM_BACKLOG_TRANSITION_ERROR=
if ! fm_backlog_tasks_axi_addressing "$DATA"; then
  fail "${FM_BACKLOG_TRANSITION_ERROR:-data directory cannot be resolved: $DATA}"
fi

if [ -n "$FM_BACKLOG_AXI_FILE" ]; then
  if [ -L "$FM_BACKLOG_AXI_FILE" ]; then
    fail "$FM_BACKLOG_AXI_FILE is a symlink; a tasks-axi write would replace it with a regular file and fork the backlog - make it this home's real file"
  fi
  export TASKS_AXI_FILE="$FM_BACKLOG_AXI_FILE"
else
  unset TASKS_AXI_FILE
fi

cd "$FM_BACKLOG_AXI_ROOT" || fail "cannot enter the backlog root $FM_BACKLOG_AXI_ROOT"

# Body lines are the lines after an item header indented by two spaces (blank
# lines aside); tasks-axi's markdown grammar owns that shape. Lines of any other
# shape are copied as they are, so items and sections parse unchanged.
keep_body_keys() {  # <names> <source> <copy>
  awk -v keys="$1" '
    BEGIN { n = split(tolower(keys), name, ",") }
    {
      line = $0
      sub(/\r$/, "", line)
      if (substr(line, 1, 2) != "  " || line ~ /^[ \t]*$/) { print; next }
      body = substr(line, 3)
      if (index(body, "tasks-axi:public-followup")) { print; next }
      low = tolower(body)
      for (i = 1; i <= n; i++) {
        if (index(low, name[i]) == 1 && substr(low, length(name[i]) + 1) ~ /^[ \t]*:/) { print; next }
      }
    }
  ' "$2" >"$3"
}

if [ "$body_keys_set" = 1 ]; then
  [ -n "$FM_BACKLOG_AXI_FILE" ] || fail "--body-keys needs a markdown backlog; this home's backlog uses another adapter"
  [ -f "$FM_BACKLOG_AXI_FILE" ] || fail "no backlog file at $FM_BACKLOG_AXI_FILE"
  keys_dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-tasks-axi-keys.XXXXXX") || fail "cannot create a temporary directory"
  trap 'rm -rf "$keys_dir"' EXIT
  keep_body_keys "$BODY_KEYS" "$FM_BACKLOG_AXI_FILE" "$keys_dir/backlog.md" || fail "cannot copy the backlog's key lines"
  set -o pipefail
  TASKS_AXI_FILE="$keys_dir/backlog.md" tasks-axi ${ARGS[@]+"${ARGS[@]}"} | fm_hold_reason_decode_stream
  exit $?
fi

case "${1:-}" in
  show|view|list)
    set -o pipefail
    tasks-axi ${ARGS[@]+"${ARGS[@]}"} | fm_hold_reason_decode_stream
    exit $?
    ;;
esac
exec tasks-axi ${ARGS[@]+"${ARGS[@]}"}
