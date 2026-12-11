#!/usr/bin/env bash
# fm-fleet-metrics.sh - one summary row per closed task in the fleet ledger.
#
# docs/fleet-ledger.md owns the row contract (the task.summary event, its
# members, the complexity grammar, and the unknown rule). This header owns only
# the mechanics.
#
# Usage:
#   fm-fleet-metrics.sh record <task>           gather and append the row
#   fm-fleet-metrics.sh show [--json] [--task <id>]
#                                               print the latest row per task
#   fm-fleet-metrics.sh backfill                rows for archived tasks with no row yet
#   fm-fleet-metrics.sh check-complexity <S|M|L|XL>:<type>
#
# record is called by bin/fm-teardown.sh just before the task's worktree is
# returned, because the changed-line data is read from that worktree. While
# config/fleet-ledger is absent it does nothing. It never fails the caller.
# The write goes through bin/fm-fleet-ledger.sh, which owns the lock and format.
# backfill reads only data/done-archive.md: a task whose state/<task>.meta still
# exists is live and gets its row from teardown, so backfill skips it.
#
# Sources (each missing source is recorded as null, never guessed):
#   state/<task>.meta and .status   harness, model, effort, mode, times, outcome
#   the ledger's task.dispatched    first launch, kept across relaunches
#   Claude transcripts              ~/.claude/projects/<worktree>/*.jsonl usage
#   Codex sessions                  ~/.codex/sessions/**/*.jsonl token_count
#   no-mistakes database            state.sqlite runs, step_rounds, step_results
#   the task's worktree             git numstat against the base branch
# Cost is estimated only when config/fleet-metrics-prices.json prices the
# model; there is no built-in price table.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE as in bin/;
# FM_NM_DB (default ~/.no-mistakes/state.sqlite), FM_CLAUDE_PROJECTS (default
# ~/.claude/projects), FM_CODEX_SESSIONS (default ~/.codex/sessions).
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
LEDGER="$STATE/fleet-ledger.jsonl"
NM_DB="${FM_NM_DB:-$HOME/.no-mistakes/state.sqlite}"
CLAUDE_PROJECTS="${FM_CLAUDE_PROJECTS:-$HOME/.claude/projects}"
CODEX_SESSIONS="${FM_CODEX_SESSIONS:-$HOME/.codex/sessions}"

usage() {
  echo "usage: fm-fleet-metrics.sh record <task> | show [--json] [--task <id>] | backfill | check-complexity <S|M|L|XL>:<fix|feature|UI|infrastructure|API|migration>" >&2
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
# only, so the earlier of the two is the task's first launch.
start_epoch() { # <task> <meta>
  local g d
  g=$(meta_get "$2" spawn_gen)
  g=${g#s}
  g=${g%%.*}
  case "$g" in *[!0-9]*) g= ;; esac
  d=
  [ ! -f "$LEDGER" ] || d=$(jq -r --arg t "$1" 'select(.event == "task.dispatched" and .task == $t) | .ts' "$LEDGER" 2>/dev/null | tail -n1)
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

# status_times <status-file> <start-epoch>: prints "work_s captain_wait_s end_epoch outcome_state"
status_times() {
  local file=$1 start=$2
  [ -f "$file" ] || { echo "null null null null"; return 0; }
  awk -v start="${start:-0}" '
    function at(line,   m) { if (match(line, /\[at=[0-9]+\]/)) return substr(line, RSTART + 4, RLENGTH - 5) + 0; return 0 }
    {
      t = at($0); if (t == 0) next
      verb = $0; sub(/[ \t:\[].*/, "", verb)
      if (verb == "needs-decision" && open == 0) { open = t }
      if ((verb == "resolved") && open != 0) { wait += t - open; open = 0 }
      if (verb == "done" || verb == "failed") { end = t; last = verb }
      lastany = t
    }
    END {
      if (end == 0) end = lastany
      work = (start > 0 && end > 0) ? end - start - wait : "null"
      if (work != "null" && work < 0) work = "null"
      printf "%s %s %s %s\n", work, (end > 0 ? wait + 0 : "null"), (end > 0 ? end : "null"), (last == "" ? "null" : last)
    }' "$file"
}

claude_tokens() { # <worktree> <start-epoch>: JSON object or null
  local wt=$1 start=$2 dir key
  key=$(printf '%s' "$wt" | sed 's/[^A-Za-z0-9]/-/g')
  dir="$CLAUDE_PROJECTS/$key"
  [ -d "$dir" ] || { echo null; return 0; }
  # One usage per message id (the transcript repeats an id per content block).
  find "$dir" -maxdepth 1 -name '*.jsonl' -print0 2>/dev/null \
    | xargs -0 cat 2>/dev/null \
    | jq -sc --argjson start "${start:-0}" '
        [ .[] | select(.message.usage != null and .message.id != null)
          | select(((.timestamp // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) >= $start) ]
        | unique_by(.message.id)
        | if length == 0 then null else
          { source: "claude-transcripts",
            input: (map(.message.usage.input_tokens // 0) | add),
            output: (map(.message.usage.output_tokens // 0) | add),
            cache_read: (map(.message.usage.cache_read_input_tokens // 0) | add),
            cache_write: (map(.message.usage.cache_creation_input_tokens // 0) | add),
            model: (map(.message.model) | map(select(. != null)) | group_by(.) | max_by(length) | .[0]) } end' 2>/dev/null \
    || echo null
}

codex_tokens() { # <worktree> <start-epoch>: JSON object or null
  local wt=$1 start=$2 f best=
  [ -d "$CODEX_SESSIONS" ] || { echo null; return 0; }
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    if [ "$(head -n1 "$f" 2>/dev/null | jq -r '.payload.cwd // empty' 2>/dev/null)" = "$wt" ]; then best=$f; fi
  done < <(find "$CODEX_SESSIONS" -name '*.jsonl' -newermt "@${start:-0}" 2>/dev/null | sort)
  [ -n "$best" ] || { echo null; return 0; }
  jq -sc '[ .[] | select(.payload.type? == "token_count") | .payload.info.total_token_usage? | select(. != null) ] | last
    | if . == null then null else
      { source: "codex-sessions", input: (.input_tokens // 0), output: (.output_tokens // 0),
        cache_read: (.cached_input_tokens // 0), cache_write: 0, model: null } end' "$best" 2>/dev/null || echo null
}

nm_rounds() { # <branch> <start-epoch>: JSON object (with ci_wait_s) or null
  local branch=$1 start=$2 q run ci shas
  if [ ! -f "$NM_DB" ] || ! command -v sqlite3 >/dev/null 2>&1; then echo null; return 0; fi
  case "$branch" in ''|*[!A-Za-z0-9._/-]*) echo null; return 0 ;; esac
  run=$(sqlite3 -readonly "$NM_DB" "select id from runs where branch='$branch' and created_at >= ${start:-0} order by created_at desc limit 1" 2>/dev/null) || { echo null; return 0; }
  [ -n "$run" ] || { echo null; return 0; }
  q="select sr.step_name, r.trigger_type, coalesce(json_array_length(r.findings_json,'$.findings'),0) from step_rounds r join step_results sr on sr.id = r.step_result_id where sr.run_id='$run' order by sr.step_order, r.round"
  shas=$(sqlite3 -readonly -separator ' ' "$NM_DB" "select base_sha, head_sha from runs where id='$run'" 2>/dev/null)
  ci=$(sqlite3 -readonly "$NM_DB" "select coalesce(sum(duration_ms),0)/1000 from step_results where run_id='$run' and step_name='ci'" 2>/dev/null)
  case "$ci" in ''|*[!0-9]*) ci=null ;; esac
  sqlite3 -readonly -separator $'\t' "$NM_DB" "$q" 2>/dev/null | jq -Rsc --arg run "$run" --argjson ci "$ci" --arg shas "$shas" '
    split("\n") | map(select(length > 0) | split("\t") | {step: .[0], trigger: .[1], findings: (.[2] | tonumber)}) as $r
    | { run: $run, ci_wait_s: $ci, base_sha: ($shas | split(" ")[0]), head_sha: ($shas | split(" ")[1]),
        review_rounds: ($r | map(select(.step == "review")) | length),
        fix_rounds: ($r | map(select(.trigger != "initial")) | length),
        reasons: ($r | map(select(.findings > 0)) | group_by(.step) | map({step: .[0].step, rounds: length, findings: (map(.findings) | add)})) }' 2>/dev/null \
    || echo null
}

# The no-mistakes run's base and head are preferred: once the branch is merged
# its tip is an ancestor of the base and a merge-base diff would read empty.
git_lines() { # <worktree> <base-branch> [<base-sha> <head-sha>]: JSON object or null
  local wt=$1 base=$2 from=${3:-} to=${4:-HEAD} numstat
  [ -d "$wt/.git" ] || [ -f "$wt/.git" ] || { echo null; return 0; }
  if [ -z "$from" ]; then
    for ref in "origin/$base" "$base"; do
      from=$(git -C "$wt" merge-base HEAD "$ref" 2>/dev/null) && [ -n "$from" ] && break
      from=
    done
  fi
  [ -n "$from" ] || { echo null; return 0; }
  numstat=$(git -C "$wt" diff --numstat "$from" "$to" 2>/dev/null) || { echo null; return 0; }
  printf '%s\n' "$numstat" | jq -Rsc '
    split("\n") | map(select(length > 0) | split("\t")) as $f
    | { files: ($f | length),
        added: ($f | map(.[0] | tonumber? // 0) | add // 0),
        deleted: ($f | map(.[1] | tonumber? // 0) | add // 0),
        migrations: ($f | map(select(.[2] | test("(^|/)(migrations?|db/migrate|database/migrations)/|migrat"; "i"))) | length),
        areas: ($f | map(.[2] | split("/") | if length > 1 then .[0] else "." end) | unique) }' 2>/dev/null || echo null
}

price_cost() { # <tokens-json> <model>: estimated USD or null
  local f="$CONFIG/fleet-metrics-prices.json"
  [ -f "$f" ] || { echo null; return 0; }
  jq -nc --argjson t "$1" --arg m "$2" --slurpfile p "$f" '
    ($p[0][$m] // null) as $x
    | if $x == null or $t == null then null else
      ((($t.input * ($x.input // 0)) + ($t.output * ($x.output // 0)) + ($t.cache_read * ($x.cache_read // 0)) + ($t.cache_write * ($x.cache_write // 0))) / 1000000) end' 2>/dev/null || echo null
}

build_row() { # <task>; prints the JSON members for task.summary
  local task=$1 meta="$STATE/$1.meta" status="$STATE/$1.status"
  local project harness model effort mode kind branch base wt start complexity est_class est_type
  local work wait end outcome_state tokens cost nm lines out_class actual err pr ticket
  project=$(meta_get "$meta" project); project=${project##*/}
  harness=$(meta_get "$meta" harness); model=$(meta_get "$meta" model); effort=$(meta_get "$meta" effort)
  mode=$(meta_get "$meta" mode); kind=$(meta_get "$meta" kind); branch=$(meta_get "$meta" branch)
  base=$(meta_get "$meta" base_branch); [ -n "$base" ] || base=$(git -C "$(meta_get "$meta" project)" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||'); [ -n "$base" ] || base=main
  wt=$(meta_get "$meta" worktree); start=$(start_epoch "$task" "$meta")
  complexity=$(meta_get "$meta" complexity); est_class=${complexity%%:*}; est_type=${complexity#*:}
  [ -n "$complexity" ] || { est_class=; est_type=; }
  read -r work wait end outcome_state < <(status_times "$status" "$start")
  pr=$(meta_get "$meta" pr)
  tokens=null
  case "$harness" in
    claude) tokens=$(claude_tokens "$wt" "$start") ;;
    codex) tokens=$(codex_tokens "$wt" "$start") ;;
  esac
  [ -n "$tokens" ] || tokens=null
  cost=$(price_cost "$tokens" "$(printf '%s' "$tokens" | jq -r '.model // empty' 2>/dev/null)")
  [ -n "$cost" ] || cost=null
  nm=$(nm_rounds "$branch" "$start")
  [ -n "$nm" ] || nm=null
  CI_WAIT_S=$(printf '%s' "$nm" | jq -c '.ci_wait_s // null' 2>/dev/null)
  lines=null
  if [ "$kind" = ship ]; then
    lines=$(git_lines "$wt" "$base" "$(printf '%s' "$nm" | jq -r '.base_sha // empty' 2>/dev/null)" "$(printf '%s' "$nm" | jq -r '.head_sha // empty' 2>/dev/null)")
  fi
  [ -n "$lines" ] || lines=null
  actual=null; err=null
  if [ "$lines" != null ]; then
    out_class=$(class_for_lines "$(printf '%s' "$lines" | jq '.added + .deleted')")
    actual=$(jq -nc --arg c "$out_class" '$c')
    if [ -n "$est_class" ]; then
      err=$(( $(class_rank "$out_class") - $(class_rank "$est_class") ))
    fi
  fi
  ticket=null
  [[ $task =~ ^[A-Z]+-[0-9]+$ ]] && ticket=$(jq -nc --arg t "$task" '$t')
  jq -nc \
    --argjson ticket "$ticket" --arg project "$project" --arg mode "$mode" --arg kind "$kind" \
    --arg harness "$harness" --arg model "$model" --arg effort "$effort" \
    --argjson tokens "$tokens" --argjson cost "$cost" --argjson nm "$nm" \
    --argjson work "${work:-null}" --argjson wait "${wait:-null}" --argjson ci "${CI_WAIT_S:-null}" \
    --argjson end "${end:-null}" --arg outcome "${outcome_state:-null}" \
    --argjson lines "$lines" --argjson actual "$actual" --argjson err "$err" \
    --arg est_class "$est_class" --arg est_type "$est_type" --arg pr "$pr" '
    def n: if . == "" or . == "null" then null else . end;
    { ticket: $ticket, project: ($project | n), mode: ($mode | n), kind: ($kind | n),
      harness: ($harness | n), model: ($model | n), effort: ($effort | n),
      tokens: $tokens, cost_usd_est: $cost, nm_rounds: $nm,
      work_s: $work, ci_wait_s: $ci, captain_wait_s: $wait, closed_at: $end,
      lines: $lines,
      complexity: { estimated: ($est_class | n), type: ($est_type | n), actual: $actual, error: $err },
      pr: ($pr | n), outcome: ($outcome | n) }'
}

cmd=${1:-}
case "$cmd" in
  record) { [ "$#" -eq 2 ] && task_ok "$2"; } || usage ;;
  show) ;;
  backfill) [ "$#" -eq 1 ] || usage ;;
  check-complexity) [ "$#" -eq 2 ] || usage; check_complexity "$2"; exit $? ;;
  *) usage ;;
esac

if [ "$cmd" = show ]; then
  shift
  json=0; only=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --task) shift; only=${1:-}; [ -n "$only" ] || usage ;;
      *) usage ;;
    esac
    shift
  done
  [ -f "$LEDGER" ] || { [ "$json" = 0 ] || echo '[]'; exit 0; }
  rows=$(jq -sc --arg only "$only" '
    [ .[] | select(.event == "task.summary") | select($only == "" or .task == $only) ]
    | group_by(.task) | map(max_by(.ts))' "$LEDGER" 2>/dev/null) || exit 1
  if [ "$json" = 1 ]; then printf '%s\n' "$rows"; exit 0; fi
  printf '%s\n' "$rows" | jq -r '
    def d: if . == null then "?" else tostring end;
    (["TASK","PROJECT","MODE","HARNESS","MODEL","EFFORT","TOKENS(out)","ROUNDS(r/f)","WORK_S","CI_S","WAIT_S","LINES","EST","ACT","OUTCOME"] | @tsv),
    (.[] | [ .task, (.project|d), (.mode|d), (.harness|d), (.model|d), (.effort|d),
             (.tokens.output|d), ((.nm_rounds | if . == null then "?" else "\(.review_rounds)/\(.fix_rounds)" end)),
             (.work_s|d), (.ci_wait_s|d), (.captain_wait_s|d),
             (.lines | if . == null then "?" else (.added + .deleted | tostring) end),
             (.complexity.estimated|d), (.complexity.actual|d), (.outcome|d) ] | @tsv)' | column -t -s $'\t'
  exit 0
fi

[ -e "$CONFIG/fleet-ledger" ] || exit 0

emit() { # <task> -> appends via the ledger writer
  local row
  row=$(build_row "$1") && [ -n "$row" ] || return 1
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
    "$SCRIPT_DIR/fm-fleet-ledger.sh" summary "$1" "$row"
}

case "$cmd" in
  record)
    [ -f "$STATE/$2.meta" ] || exit 0
    [ "$(meta_get "$STATE/$2.meta" kind)" != secondmate ] || exit 0
    emit "$2" || { echo "fm-fleet-metrics: could not record the summary row for $2" >&2; exit 1; }
    ;;
  backfill)
    done_ids=$([ -f "$LEDGER" ] && jq -r 'select(.event == "task.summary") | .task' "$LEDGER" 2>/dev/null | sort -u || true)
    n=0
    # Archived tasks keep only what the archive line states: project, kind, outcome.
    arch="$DATA/done-archive.md"
    if [ -f "$arch" ]; then
      while IFS=$'\t' read -r id proj kind outcome; do
        task_ok "$id" || continue
        printf '%s\n' "$done_ids" | grep -qx "$id" && continue
        [ ! -f "$STATE/$id.meta" ] || continue
        row=$(jq -nc --arg id "$id" --arg p "$proj" --arg k "$kind" --arg o "$outcome" '
          def n: if . == "" then null else . end;
          {ticket: (if ($id | test("^[A-Z]+-[0-9]+$")) then $id else null end), project: ($p | n), mode: null, kind: ($k | n),
           harness: null, model: null, effort: null, tokens: null, cost_usd_est: null, nm_rounds: null,
           work_s: null, ci_wait_s: null, captain_wait_s: null, closed_at: null, lines: null,
           complexity: {estimated: null, type: null, actual: null, error: null}, pr: null, outcome: ($o | n), backfilled: "archive"}')
        FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-fleet-ledger.sh" summary "$id" "$row" && n=$((n + 1))
      done < <(sed -nE 's/^- \[x\] ([A-Za-z0-9._-]+) - .*\(repo: ([^)]*)\) \(kind: ([a-z]+)\) \(([a-z]+) [0-9-]+\).*/\1\t\2\t\3\t\4/p' "$arch")
    fi
    echo "backfilled $n rows"
    ;;
esac
