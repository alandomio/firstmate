#!/usr/bin/env bash
# tests/fm-fleet-metrics.test.sh - the per-task summary row (bin/fm-fleet-metrics.sh),
# driven through its commands and through bin/fm-spawn.sh's --complexity refusal.
# docs/fleet-ledger.md owns the row contract.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-fleet-metrics)
METRICS="$ROOT/bin/fm-fleet-metrics.sh"
LEDGER_SH="$ROOT/bin/fm-fleet-ledger.sh"

# Claude Code names a project directory after its working directory with every
# character outside [A-Za-z0-9] turned into '-'; the worktree name carries '_'
# so a rule that maps only '/' and '.' would miss it.
claude_dir() { printf '%s' "${1//[^A-Za-z0-9]/-}"; }

make_home() { # <name>: prints a home with a flagged ledger, a real git worktree and a task
  local h="$TMP_ROOT/$1" wt
  wt="$h/my_wt"
  mkdir -p "$h/state" "$h/config" "$h/data" "$h/claude/$(claude_dir "$wt")"
  touch "$h/config/fleet-ledger"
  git init -q -b main "$h/origin" && git -C "$h/origin" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git clone -q "$h/origin" "$wt" && git -C "$wt" checkout -q -b fm/SW-1
  mkdir -p "$wt/db/migrations" "$wt/src"
  printf 'a\nb\nc\n' > "$wt/src/x.php"; printf 'm\n' > "$wt/db/migrations/001.sql"
  git -C "$wt" add -A && git -C "$wt" -c user.email=t@t -c user.name=t commit -q -m work
  cat > "$h/state/SW-1.meta" <<META
worktree=$wt
project=$h/origin
harness=claude
kind=ship
mode=no-mistakes
branch=fm/SW-1
model=opus
effort=high
spawn_gen=s1790000000.1.1
complexity=L:feature
META
  printf 'working [at=1790000100]: a\nneeds-decision [at=1790000200] [key=k]: q\nresolved [at=1790000500] [key=k]: a\ndone [at=1790001000]: ok\n' > "$h/state/SW-1.status"
  printf '%s\n' '{"timestamp":"2026-10-01T00:00:00.000Z","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":30,"cache_creation_input_tokens":40}}}' \
    '{"timestamp":"2026-10-01T00:00:01.000Z","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":30,"cache_creation_input_tokens":40}}}' \
    > "$h/claude/$(claude_dir "$wt")/s.jsonl"
  printf '%s\n' "$h"
}

run_metrics() { # <home> args...
  local h=$1; shift
  FM_HOME=$h FM_NM_DB="$h/none.sqlite" FM_CLAUDE_PROJECTS="$h/claude" FM_CODEX_SESSIONS="$h/none" bash "$METRICS" "$@"
}

test_record_writes_one_summary_row() {
  local h row
  h=$(make_home record)
  run_metrics "$h" record SW-1 || fail "record failed"
  row=$(run_metrics "$h" show --json | jq -c '.[0]')
  assert_equals SW-1 "$(jq -r .task <<<"$row")" "task"
  assert_equals SW-1 "$(jq -r .ticket <<<"$row")" "ticket"
  assert_equals no-mistakes "$(jq -r .mode <<<"$row")" "mode"
  assert_equals 20 "$(jq -r .tokens.output <<<"$row")" "tokens count one usage per message id"
  assert_equals null "$(jq -c .cost_usd_est <<<"$row")" "no price table means unknown cost"
  assert_equals null "$(jq -c .nm_rounds <<<"$row")" "missing database is recorded as unknown"
  assert_equals 300 "$(jq -r .captain_wait_s <<<"$row")" "captain wait"
  assert_equals 700 "$(jq -r .work_s <<<"$row")" "work time excludes captain wait"
  assert_equals 2 "$(jq -r .lines.files <<<"$row")" "files changed"
  assert_equals 1 "$(jq -r .lines.migrations <<<"$row")" "migrations"
  assert_equals S "$(jq -r .complexity.actual <<<"$row")" "objective class"
  assert_equals -2 "$(jq -r .complexity.error <<<"$row")" "estimate error is actual minus estimated"
  pass "record writes one summary row with unknowns kept null"
}

test_nm_rounds_and_prices() {
  local h row sha
  h=$(make_home nm)
  sha=$(git -C "$h/my_wt" rev-parse HEAD)
  sqlite3 "$h/state.sqlite" "
    create table runs(id text, branch text, base_sha text, head_sha text, created_at int);
    create table step_results(id text, run_id text, step_name text, step_order int, duration_ms int);
    create table step_rounds(id text, step_result_id text, round int, trigger_type text, findings_json text);
    insert into runs values('r1','fm/SW-1','$(git -C "$h/my_wt" rev-parse HEAD~1)','$sha',1790000001);
    insert into step_results values('s0','r1','intent',0,10),('s1','r1','review',1,1000),('s3','r1','test',2,10),('s2','r1','ci',3,90000);
    insert into step_rounds values('i','s0',1,'initial',null),('t','s3',1,'initial','{\"findings\":[]}'),
      ('a','s1',1,'initial','{\"findings\":[{\"id\":\"x\"},{\"id\":\"y\"}],\"summary\":\"\"}'),
      ('b','s1',2,'auto_fix','{\"findings\":[],\"summary\":\"\"}'),
      ('c','s2',1,'initial','{\"findings\":[{\"id\":\"z\"}]}'),('d','s2',2,'auto_fix',null);"
  printf '%s\n' '{"claude-opus-5-5":{"input":10,"output":50,"cache_read":1,"cache_write":12}}' > "$h/config/fleet-metrics-prices.json"
  FM_HOME=$h FM_NM_DB="$h/state.sqlite" FM_CLAUDE_PROJECTS="$h/claude" FM_CODEX_SESSIONS="$h/none" bash "$METRICS" record SW-1 || fail "record failed"
  row=$(run_metrics "$h" show --json | jq -c '.[0]')
  assert_equals "2 2" "$(jq -r '"\(.nm_rounds.review_rounds) \(.nm_rounds.fix_rounds)"' <<<"$row")" "review rounds are the review step's; fix rounds are every non-initial round"
  assert_equals "ci:1:1 review:1:2" "$(jq -r '[.nm_rounds.reasons[] | "\(.step):\(.rounds):\(.findings)"] | join(" ")' <<<"$row")" "reasons are the steps whose rounds reported findings"
  assert_equals 90 "$(jq -r .ci_wait_s <<<"$row")" "ci wait"
  assert_equals 2 "$(jq -r .lines.files <<<"$row")" "lines come from the run's own base and head"
  assert_not_equals null "$(jq -c .cost_usd_est <<<"$row")" "priced model gets an estimate"
  pass "no-mistakes rounds, ci wait and priced cost are read"
}

test_flag_off_and_show_table() {
  local h out
  h=$(make_home off)
  rm "$h/config/fleet-ledger"
  run_metrics "$h" record SW-1 || fail "record with the flag off must succeed"
  assert_absent "$h/state/fleet-ledger.jsonl" "ledger with the flag off"
  touch "$h/config/fleet-ledger"
  run_metrics "$h" record SW-1 && run_metrics "$h" record SW-1
  out=$(run_metrics "$h" show)
  assert_contains "$out" "SW-1" "table row"
  assert_equals 1 "$(run_metrics "$h" show --json | jq length)" "a repeated record shows one latest row"
  pass "flag off writes nothing; show prints a table and one row per task"
}

test_backfill() {
  local h
  h=$(make_home backfill)
  printf '## Archived 2026-08-22\n- [x] old-task - t (repo: GOPlanner) (kind: ship) (done 2026-08-20)\n- [x] SW-1 - t (repo: GOPlanner) (kind: ship) (done 2026-08-21)\n' > "$h/data/done-archive.md"
  run_metrics "$h" backfill >/dev/null || fail "backfill failed"
  run_metrics "$h" backfill >/dev/null
  assert_equals old-task "$(run_metrics "$h" show --json | jq -r '[.[].task] | join(" ")')" "backfill is idempotent, writes archived tasks, and skips the live SW-1"
  assert_equals GOPlanner "$(run_metrics "$h" show --json | jq -r '.[] | select(.task == "old-task") | .project')" "archive row project"
  pass "backfill writes archived tasks once and never a live task"
}

test_relaunch_keeps_first_launch() {
  local h row
  h=$(make_home relaunch)
  printf '%s\n' '{"v":1,"ts":1790000000,"event":"task.dispatched","task":"SW-1","kind":"ship","project":"origin","harness":"claude","model":null}' > "$h/state/fleet-ledger.jsonl"
  sed 's/^spawn_gen=.*/spawn_gen=s1790000600.1.1/' "$h/state/SW-1.meta" > "$h/meta.tmp" && mv "$h/meta.tmp" "$h/state/SW-1.meta"
  run_metrics "$h" record SW-1 || fail "record failed"
  row=$(run_metrics "$h" show --json | jq -c '.[0]')
  assert_equals 700 "$(jq -r .work_s <<<"$row")" "work time counts from the dispatch, not the relaunch"
  pass "a relaunch keeps the first launch as the window start"
}

test_ticket_shape() {
  local h
  h=$(make_home ticket)
  mv "$h/state/SW-1.meta" "$h/state/SW-1-retry.meta"
  run_metrics "$h" record SW-1-retry || fail "record failed"
  assert_equals null "$(run_metrics "$h" show --json --task SW-1-retry | jq -c '.[0].ticket')" "an id that is not ABC-123 has no ticket"
  pass "only ABC-123 ids are tickets"
}

test_complexity_grammar() {
  bash "$METRICS" check-complexity M:fix 2>/dev/null || fail "M:fix must be valid"
  bash "$METRICS" check-complexity XL:migration 2>/dev/null || fail "XL:migration must be valid"
  bash "$METRICS" check-complexity big:fix 2>/dev/null && fail "unknown class must be refused"
  bash "$METRICS" check-complexity S:chore 2>/dev/null && fail "unknown type must be refused"
  "$ROOT/bin/fm-spawn.sh" t "$TMP_ROOT" --scout --complexity=bad >/dev/null 2>&1 && fail "spawn must refuse a bad estimate"
  bash "$LEDGER_SH" summary x not-json 2>/dev/null && fail "ledger summary must refuse a non-object"
  pass "the complexity grammar is enforced by the checker and by spawn"
}

test_record_writes_one_summary_row
test_nm_rounds_and_prices
test_flag_off_and_show_table
test_backfill
test_relaunch_keeps_first_launch
test_ticket_shape
test_complexity_grammar
