#!/usr/bin/env bash
# fm-fleet-metrics.sh - one summary row per closed task in the fleet ledger.
#
# docs/fleet-ledger.md owns the row contract (the task.summary event, its
# members, the complexity grammar, and the unknown rule). This header owns only
# the mechanics.
#
# Usage:
#   fm-fleet-metrics.sh record <task> [--records-only]
#                                               gather and append the row; with
#                                               --records-only (the task's slot
#                                               was reassigned) read nothing from
#                                               its worktree
#   fm-fleet-metrics.sh range <task> [<head>]   print "<base-sha> <head-sha>" of
#                                               the task's work, for metrics_range=
#   fm-fleet-metrics.sh check-complexity <S|M|L|XL>:<type>
#
# record is called by bin/fm-teardown.sh just before the task's worktree is
# returned, because the changed-line data is read from that worktree. While
# config/fleet-ledger is absent it does nothing. It never fails the caller.
# The write goes through bin/fm-fleet-ledger.sh, which owns the lock and format
# and appends at most one row per task launch (the row's launch member).
# range is called when the ship reports ready (bin/fm-pr-check.sh), so a row
# closed after the branch landed still measures the task's own range;
# bin/fm-merge-local.sh records its exact landing range itself.
#
# Sources (each missing source is recorded as null, never guessed):
#   state/<task>.meta and .status   harness, model, effort, mode, times, outcome
#   the ledger's task.dispatched    first launch, kept across relaunches
#   Claude transcripts              <claude root>/projects/<worktree>/*.jsonl usage
#   Codex sessions                  ~/.codex/sessions/**/*.jsonl token_count
#   no-mistakes database            state.sqlite repos, runs, step_rounds, step_results,
#                                   resolved like the pipeline (bin/fm-nm-run-lib.sh)
#   the task's worktree             git numstat over the task's range
# Cost is estimated only when config/fleet-metrics-prices.json prices every
# model the usage was billed at; there is no built-in price table.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE as in bin/;
# NM_HOME as no-mistakes reads it; FM_CODEX_SESSIONS (default
# ~/.codex/sessions); the Claude root is the task's account= pin, else
# CLAUDE_CONFIG_DIR, else ~/.claude, as bin/fm-spawn.sh launches it.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
LEDGER="$STATE/fleet-ledger.jsonl"
CODEX_SESSIONS="${FM_CODEX_SESSIONS:-$HOME/.codex/sessions}"

usage() {
  echo "usage: fm-fleet-metrics.sh record <task> [--records-only] | range <task> [<head>] | check-complexity <S|M|L|XL>:<fix|feature|UI|infrastructure|API|migration>" >&2
  exit 2
}

task_ok() { case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac; }

check_complexity() { # <class>:<type>
  case "$1" in
    S:*|M:*|L:*|XL:*) ;;
    *) echo "error: --complexity must start with S, M, L or XL then ':' and a type (got '$1')" >&2; return 1 ;;
  esac
  case "${1#*:}" in
    fix|feature|UI|infrastructure|API|migration) ;;
    *) echo "error: --complexity type must be one of fix, feature, UI, infrastructure, API, migration (got '${1#*:}')" >&2; return 1 ;;
  esac
}

meta_get() { # <file> <key>
  [ -f "$1" ] || return 0
  grep -m1 "^$2=" "$1" 2>/dev/null | cut -d= -f2-
}

# Epoch of the first launch, empty when unknown. spawn_gen (s<epoch>.<...>) is
# rewritten by every relaunch, while task.dispatched is written by fresh spawns
# only, so the earlier of the two is the task's first launch. A dispatch an
# earlier incarnation already closed (task.summary or task.cleaned_up after it)
# is not this incarnation's.
start_epoch() { # <task> <meta>
  local g d
  g=$(meta_get "$2" spawn_gen)
  g=${g#s}
  g=${g%%.*}
  case "$g" in *[!0-9]*) g= ;; esac
  d=
  [ ! -f "$LEDGER" ] || d=$(jq -rn --arg t "$1" 'reduce (inputs | select(.task == $t)) as $r (null;
      if $r.event == "task.dispatched" then $r.ts
      elif $r.event == "task.summary" or $r.event == "task.cleaned_up" then null
      else . end) // empty' "$LEDGER" 2>/dev/null)
  case "$d" in *[!0-9]*) d= ;; esac
  if [ -n "$d" ] && { [ -z "$g" ] || [ "$d" -lt "$g" ]; }; then g=$d; fi
  printf '%s' "$g"
}

# Pure ordinal: actual class from changed lines (added + deleted).
class_for_lines() {
  local n=$1
  if [ "$n" -le 50 ]; then echo S
  elif [ "$n" -le 300 ]; then echo M
  elif [ "$n" -le 1000 ]; then echo L
  else echo XL; fi
}

class_rank() { case "$1" in S) echo 1 ;; M) echo 2 ;; L) echo 3 ;; XL) echo 4 ;; *) echo '' ;; esac; }

# status_times <status-file> <start-epoch> <kind>: prints "work_s captain_wait_s end_epoch outcome_state"
# The captain wait is the union of the time any decision is open. Line times and
# decision transitions follow bin/fm-classify-lib.sh, the owner of both rules;
# a transition on a line with no time tag cannot be measured and is skipped.
# The outcome is the last done or failed line whether or not it is timed; an
# untimed one leaves the close time and work time unknown.
status_times() {
  local file=$1 start=${2:-0} kind=$3 line t verb was open='' resolve held since=0 wait=0 end='' terminal=0 last=null lastany=0 work
  [ -f "$file" ] || { echo "null null null null"; return 0; }
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  while IFS= read -r line || [ -n "$line" ]; do
    _fm_status_at_epoch "$line" t || t=
    status_line_verb "$line" verb
    case "$verb" in
      needs-decision|blocked|done|failed|"$resolve"|"$held")
        was=$open
        open=$(_fm_decision_fold_line "$open" "$line" "$resolve" "$held" "$kind")
        if [ -z "$was" ] && [ -n "$open" ]; then
          since=${t:-0}
        elif [ -n "$was" ] && [ -z "$open" ]; then
          [ -z "$t" ] || [ "$since" -le 0 ] || wait=$((wait + t - since))
          since=0
        fi
        ;;
    esac
    case "$verb" in done|failed) terminal=1; end=$t; last=$verb ;; esac
    [ -n "$t" ] || continue
    lastany=$t
  done < "$file"
  [ "$terminal" = 1 ] || [ "$lastany" -le 0 ] || end=$lastany
  if [ -z "$end" ]; then
    [ -z "$open" ] || wait=null
    echo "null $wait null $last"
    return 0
  fi
  [ -z "$open" ] || [ "$since" -le 0 ] || [ "$end" -le "$since" ] || wait=$((wait + end - since))
  work=null
  if [ "${start:-0}" -gt 0 ] && [ $((end - start - wait)) -ge 0 ]; then work=$((end - start - wait)); fi
  echo "$work $wait $end $last"
}

# The Claude root the launch used (bin/fm-spawn.sh): a pinned account= names it,
# "ordinary" is ~/.claude, and an unpinned launch inherits CLAUDE_CONFIG_DIR.
claude_root() { # <meta>
  local account
  account=$(meta_get "$1" account)
  case "$account" in
    ordinary) printf '%s' "$HOME/.claude" ;;
    /*) printf '%s' "$account" ;;
    *) printf '%s' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" ;;
  esac
}

# Token objects carry per-model usage so each part is priced at its own rate.
claude_tokens() { # <worktree> <start-epoch> <claude-root>: JSON object or null
  local wt=$1 start=$2 dir key
  key=$(printf '%s' "$wt" | sed 's/[^A-Za-z0-9]/-/g')
  dir="$3/projects/$key"
  [ -d "$dir" ] || { echo null; return 0; }
  # One usage per message id (the transcript repeats an id per content block).
  find "$dir" -maxdepth 1 -name '*.jsonl' -print0 2>/dev/null \
    | xargs -0 cat 2>/dev/null \
    | jq -sc --argjson start "${start:-0}" '
        def u: {input: (.input_tokens // 0), output: (.output_tokens // 0),
                cache_read: (.cache_read_input_tokens // 0), cache_write: (.cache_creation_input_tokens // 0)};
        def sum: reduce .[] as $x ({input: 0, output: 0, cache_read: 0, cache_write: 0};
                   .input += $x.input | .output += $x.output | .cache_read += $x.cache_read | .cache_write += $x.cache_write);
        [ .[] | select(.message.usage != null and .message.id != null)
          | select(((.timestamp // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) >= $start) ]
        | unique_by(.message.id)
        | if length == 0 then null else
          ({source: "claude-transcripts"} + (map(.message.usage | u) | sum)
           + {by_model: (group_by(.message.model // "") | map({key: (.[0].message.model // ""), value: (map(.message.usage | u) | sum)}) | from_entries)}) end' 2>/dev/null \
    || echo null
}

# Every Codex session whose working directory is the worktree, each counted
# only for its usage after <start>: its last cumulative total minus its last
# total before <start>, so a relaunch's new session and a resumed old one are
# both attributed to the task, and nothing from before the task.
codex_tokens() { # <worktree> <start-epoch> <model>: JSON object or null
  local wt=$1 start=$2 model=$3 f
  local -a files=()
  [ -d "$CODEX_SESSIONS" ] || { echo null; return 0; }
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ "$(head -n1 "$f" 2>/dev/null | jq -r '.payload.cwd // empty' 2>/dev/null)" = "$wt" ] && files+=("$f")
  done < <(find "$CODEX_SESSIONS" -name '*.jsonl' -newermt "@${start:-0}" 2>/dev/null | sort)
  [ "${#files[@]}" -gt 0 ] || { echo null; return 0; }
  for f in "${files[@]}"; do
    jq -sc --argjson start "${start:-0}" '
      def u: {input: ((.input_tokens // 0) - (.cached_input_tokens // 0)), output: (.output_tokens // 0),
              cache_read: (.cached_input_tokens // 0), cache_write: 0};
      [ .[] | select(.payload.type? == "token_count") | select(.payload.info.total_token_usage? != null)
        | {at: ((.timestamp // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601), t: (.payload.info.total_token_usage | u)} ]
      | (map(select(.at < $start)) | last | .t // {input: 0, output: 0, cache_read: 0, cache_write: 0}) as $pre
      | (last | .t // $pre) as $post
      | {input: ($post.input - $pre.input), output: ($post.output - $pre.output),
         cache_read: ($post.cache_read - $pre.cache_read), cache_write: 0}' "$f" 2>/dev/null
  done | jq -sc --arg model "$model" '
    map(select(. != null)) | if length == 0 then null else
      reduce .[] as $x ({input: 0, output: 0, cache_read: 0, cache_write: 0};
        .input += $x.input | .output += $x.output | .cache_read += $x.cache_read)
      | {source: "codex-sessions"} + . + {by_model: {($model): {input, output, cache_read, cache_write}}} end' 2>/dev/null \
    || echo null
}

# The task's own run: its repository, its branch, created after its launch, and
# the newest whose head is the task's verified head or an ancestor of it (a
# gate's fix commits advance the branch past the run's head; an abandoned run's
# head is not on the verified history). Run id, SHAs and CI wait stay inside
# the collector; the row carries only the rounds and their reasons.
nm_rounds() { # <git-dir> <project-dir> <branch> <start-epoch> <verified-head>: JSON object or null
  local dir=$1 project=$2 branch=$3 start=$4 head=$5 db run='' id rhead ci shas
  db=$(fm_nm_state_db "$dir")
  if [ ! -f "$db" ] || ! command -v sqlite3 >/dev/null 2>&1; then echo null; return 0; fi
  case "$branch" in ''|*[!A-Za-z0-9._/-]*) echo null; return 0 ;; esac
  [ -n "$project" ] && [ -n "$head" ] || { echo null; return 0; }
  case "${start:-0}" in *[!0-9]*) echo null; return 0 ;; esac
  while read -r id rhead; do
    [ -n "$rhead" ] || continue
    if git -C "$dir" merge-base --is-ancestor "$rhead" "$head" 2>/dev/null; then run=$id; break; fi
  done < <(sqlite3 -readonly -separator ' ' "$db" "select r.id, r.head_sha from runs r join repos p on p.id = r.repo_id where p.working_path = '${project//\'/\'\'}' and r.branch = '$branch' and r.created_at >= ${start:-0} order by r.created_at desc" 2>/dev/null)
  case "$run" in ''|*[!A-Za-z0-9._-]*) echo null; return 0 ;; esac
  shas=$(sqlite3 -readonly -separator ' ' "$db" "select base_sha, head_sha from runs where id='$run'" 2>/dev/null)
  ci=$(sqlite3 -readonly "$db" "select coalesce(sum(duration_ms),0)/1000 from step_results where run_id='$run' and step_name='ci'" 2>/dev/null)
  case "$ci" in ''|*[!0-9]*) ci=null ;; esac
  # Each finding keeps its id, severity and step, and its description cut to 160
  # characters; nothing else leaves the gate's records.
  { sqlite3 -readonly -json "$db" "select sr.step_name as step, r.trigger_type as trigger, r.findings_json as findings from step_rounds r join step_results sr on sr.id = r.step_result_id where sr.run_id='$run' order by sr.step_order, r.round" 2>/dev/null; } \
    | jq -sc --argjson ci "$ci" --arg shas "$shas" '
    (.[0] // []) as $r
    | { ci_wait_s: $ci, base_sha: ($shas | split(" ")[0]), head_sha: ($shas | split(" ")[1]),
        review_rounds: ($r | map(select(.step == "review")) | length),
        fix_rounds: ($r | map(select(.trigger != "initial")) | length),
        reasons: [ $r[] | .step as $s | ((.findings // "null") | (try fromjson catch null) | .findings? // [])[]?
                   | {step: $s, id: (.id // null), severity: (.severity // null),
                      description: (.description // null | if type == "string" then .[0:160] else null end)} ] }' 2>/dev/null \
    || echo null
}

# "<base-sha> <head-sha>" of the task's work in its worktree: <head> (default
# HEAD) against its merge base with the base branch. Empty when unknown.
work_range() { # <worktree> <base-branch> [<head>]
  local wt=$1 base=$2 head=${3:-HEAD} to from ref
  [ -d "$wt/.git" ] || [ -f "$wt/.git" ] || return 0
  to=$(git -C "$wt" rev-parse --verify --quiet "$head^{commit}" 2>/dev/null) || return 0
  for ref in "origin/$base" "$base"; do
    from=$(git -C "$wt" merge-base "$to" "$ref" 2>/dev/null) && [ -n "$from" ] && break
    from=
  done
  [ -n "$from" ] || return 0
  printf '%s %s\n' "$from" "$to"
}

# A rename is one changed file whose old and new paths both count for
# migrations and areas; -z keeps both paths whole.
git_lines() { # <worktree> <from> <to>: JSON object or null
  local wt=$1 from=$2 to=$3
  [ -n "$from" ] && [ -n "$to" ] || { echo null; return 0; }
  git -C "$wt" rev-parse --verify --quiet "$from^{commit}" >/dev/null 2>&1 \
    && git -C "$wt" rev-parse --verify --quiet "$to^{commit}" >/dev/null 2>&1 || { echo null; return 0; }
  git -C "$wt" diff --numstat -z "$from" "$to" 2>/dev/null | jq -Rsc '
    split("\u0000") as $t
    | (reduce range(0; $t | length) as $i ({skip: 0, f: []};
        if .skip > 0 then .skip -= 1
        elif ($t[$i] | length) == 0 then .
        else ($t[$i] | split("\t")) as $p
          | if ($p[2] // "") == "" then .f += [{a: $p[0], d: $p[1], paths: [$t[$i + 1], $t[$i + 2]]}] | .skip = 2
            else .f += [{a: $p[0], d: $p[1], paths: [$p[2]]}] end end) | .f) as $f
    | { files: ($f | length),
        added: ($f | map(.a | tonumber? // 0) | add // 0),
        deleted: ($f | map(.d | tonumber? // 0) | add // 0),
        migrations: ($f | map(select(any(.paths[]; test("(^|/)(migrations?|db/migrate|database/migrations)/|migrat"; "i")))) | length),
        areas: ([ $f[].paths[] | split("/") | if length > 1 then .[0] else "." end ] | unique) }' 2>/dev/null || echo null
}

# Every model's usage at that model's price; unknown when any model, or any
# usage category it consumed, has no rate (an explicit 0 is a rate).
price_cost() { # <tokens-json>: estimated USD or null
  local f="$CONFIG/fleet-metrics-prices.json"
  [ -f "$f" ] || { echo null; return 0; }
  jq -nc --argjson t "$1" --slurpfile p "$f" '
    if $t == null or ($t.by_model | length) == 0 then null else
      [ $t.by_model | to_entries[] | ($p[0][.key] // null) as $x
        | .value as $u
        | if $x == null then null else
          [ "input", "output", "cache_read", "cache_write" ]
          | map(if $u[.] == 0 then 0 elif ($x[.] | type) == "number" then $u[.] * $x[.] else null end)
          | if any(. == null) then null else add end end ]
      | if any(. == null) then null else add / 1000000 end end' 2>/dev/null || echo null
}

meta_base_branch() { # <meta>
  local base
  base=$(meta_get "$1" base_branch)
  [ -n "$base" ] || base=$(git -C "$(meta_get "$1" project)" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')
  printf '%s' "${base:-main}"
}

# <owned> is 0 for a records-only close whose slot now belongs to another task:
# nothing is read from that worktree, so tokens and lines stay unknown.
build_row() { # <task> <owned>; prints the JSON members for task.summary
  local task=$1 owned=$2 meta="$STATE/$1.meta" status="$STATE/$1.status"
  local project harness model effort mode kind branch base wt gitdir start complexity est_class est_type launch
  local work wait end outcome_state tokens cost nm range recorded landed lines out_class actual err ticket
  project=$(meta_get "$meta" project)
  harness=$(meta_get "$meta" harness); model=$(meta_get "$meta" model); effort=$(meta_get "$meta" effort)
  mode=$(meta_get "$meta" mode); kind=$(meta_get "$meta" kind); branch=$(meta_get "$meta" branch)
  base=$(meta_base_branch "$meta")
  wt=$(meta_get "$meta" worktree); start=$(start_epoch "$task" "$meta"); launch=$(meta_get "$meta" spawn_gen)
  gitdir=$wt
  [ "$owned" = 1 ] || gitdir=$project
  complexity=$(meta_get "$meta" complexity); est_class=${complexity%%:*}; est_type=${complexity#*:}
  [ -n "$complexity" ] || { est_class=; est_type=; }
  read -r work wait end outcome_state < <(status_times "$status" "$start" "${kind:-ship}")
  tokens=null
  [ "$owned" = 1 ] && case "$harness" in
    claude) tokens=$(claude_tokens "$wt" "$start" "$(claude_root "$meta")") ;;
    codex) tokens=$(codex_tokens "$wt" "$start" "$model") ;;
  esac
  [ -n "$tokens" ] || tokens=null
  cost=$(price_cost "$tokens")
  [ -n "$cost" ] || cost=null
  # The verified head: the recorded landed or PR head, else the owned
  # worktree's current head.
  recorded=$(grep '^metrics_range=' "$meta" 2>/dev/null | tail -n1 | cut -d= -f2-)
  landed=${recorded#* }
  [ -n "$recorded" ] || landed=$(meta_get "$meta" pr_head)
  [ -n "$landed" ] || [ "$owned" != 1 ] || landed=$(git -C "$wt" rev-parse --verify --quiet HEAD 2>/dev/null)
  landed=$(git -C "$gitdir" rev-parse --verify --quiet "$landed^{commit}" 2>/dev/null) || landed=
  nm=$(nm_rounds "$gitdir" "$project" "$branch" "$start" "$landed")
  [ -n "$nm" ] || nm=null
  CI_WAIT_S=$(printf '%s' "$nm" | jq -c '.ci_wait_s // null' 2>/dev/null)
  # Scouts deliver no changes, so they have no lines or measured class.
  lines=null; actual=null; err=null
  if [ "$kind" = scout ]; then
    lines='"not_applicable"'; actual='"not_applicable"'; err='"not_applicable"'
  elif [ "$kind" = ship ] && [ "$owned" = 1 ]; then
    # The run's own range when its head is the verified head itself, else the
    # range recorded when the ship reported ready or landed, else the worktree
    # against its base: a landed branch reads empty there. The first range the
    # worktree can resolve is used.
    range=$(printf '%s' "$nm" | jq -r '"\(.base_sha) \(.head_sha)"' 2>/dev/null)
    [ "${range#* }" = "$landed" ] || range=
    for range in "$range" "$recorded" "$(work_range "$wt" "$base")"; do
      [ -n "$range" ] || continue
      lines=$(git_lines "$wt" "${range%% *}" "${range#* }")
      [ "${lines:-null}" = null ] || break
    done
    [ -n "$lines" ] || lines=null
    if [ "$lines" != null ]; then
      out_class=$(class_for_lines "$(printf '%s' "$lines" | jq '.added + .deleted')")
      actual=$(jq -nc --arg c "$out_class" '$c')
      if [ -n "$est_class" ]; then
        err=$(( $(class_rank "$out_class") - $(class_rank "$est_class") ))
      fi
    fi
  fi
  ticket=null
  [[ $task =~ ^[A-Z]+-[0-9]+$ ]] && ticket=$(jq -nc --arg t "$task" '$t')
  jq -nc \
    --argjson ticket "$ticket" --arg project "${project##*/}" --arg mode "$mode" --arg kind "$kind" \
    --arg harness "$harness" --arg model "$model" --arg effort "$effort" \
    --argjson tokens "$tokens" --argjson cost "$cost" --argjson nm "$nm" --arg launch "$launch" \
    --argjson work "${work:-null}" --argjson wait "${wait:-null}" --argjson ci "${CI_WAIT_S:-null}" \
    --argjson end "${end:-null}" --arg outcome "${outcome_state:-null}" \
    --argjson lines "$lines" --argjson actual "$actual" --argjson err "$err" \
    --arg est_class "$est_class" --arg est_type "$est_type" '
    def n: if . == "" or . == "null" then null else . end;
    { ticket: $ticket, project: ($project | n), mode: ($mode | n), kind: ($kind | n),
      harness: ($harness | n), model: ($model | n), effort: ($effort | n),
      launch: ($launch | n),
      tokens: $tokens, cost_usd_est: $cost,
      nm_rounds: (if $nm == null then null else $nm | {review_rounds, fix_rounds, reasons} end),
      work_s: $work, ci_wait_s: $ci, captain_wait_s: $wait, closed_at: $end,
      lines: $lines,
      complexity: { estimated: ($est_class | n), type: ($est_type | n), actual: $actual, error: $err },
      outcome: ($outcome | n) }'
}

cmd=${1:-}
case "$cmd" in
  record) { { [ "$#" -eq 2 ] || { [ "$#" -eq 3 ] && [ "$3" = --records-only ]; }; } && task_ok "$2"; } || usage ;;
  range) { { [ "$#" -eq 2 ] || [ "$#" -eq 3 ]; } && task_ok "$2"; } || usage ;;
  check-complexity) [ "$#" -eq 2 ] || usage; check_complexity "$2"; exit $? ;;
  *) usage ;;
esac

[ -e "$CONFIG/fleet-ledger" ] || exit 0
[ -f "$STATE/$2.meta" ] || exit 0

if [ "$cmd" = range ]; then
  work_range "$(meta_get "$STATE/$2.meta" worktree)" "$(meta_base_branch "$STATE/$2.meta")" "${3:-HEAD}"
  exit 0
fi

[ "$(meta_get "$STATE/$2.meta" kind)" != secondmate ] || exit 0
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh" || exit 1
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh" || exit 1
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh" || exit 1
owned=1
[ "${3:-}" != --records-only ] || owned=0
if ! { row=$(build_row "$2" "$owned") && [ -n "$row" ] \
  && FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
    "$SCRIPT_DIR/fm-fleet-ledger.sh" summary "$2" "$row"; }; then
  echo "fm-fleet-metrics: could not record the summary row for $2" >&2
  exit 1
fi
