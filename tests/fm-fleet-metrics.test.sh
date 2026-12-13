#!/usr/bin/env bash
# tests/fm-fleet-metrics.test.sh - the per-task summary row (bin/fm-fleet-metrics.sh),
# driven through its commands and through bin/fm-spawn.sh's --complexity refusal.
# docs/fleet-ledger.md owns the row contract; the assertions read the persisted
# task.summary records in state/fleet-ledger.jsonl, the ledger's public contract.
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

gitc() { git -C "$1" -c user.email=t@t -c user.name=t "${@:2}"; }

make_home() { # <name>: prints a home with a flagged ledger, a real git worktree and a task
  local h="$TMP_ROOT/$1" wt
  wt="$h/my_wt"
  mkdir -p "$h/state" "$h/config" "$h/data" "$h/claude/projects/$(claude_dir "$wt")" "$h/codex"
  touch "$h/config/fleet-ledger"
  git init -q -b main "$h/origin" && gitc "$h/origin" commit -q --allow-empty -m base
  git clone -q "$h/origin" "$wt" && git -C "$wt" checkout -q -b fm/SW-1
  mkdir -p "$wt/db/migrations" "$wt/src"
  printf 'a\nb\nc\n' > "$wt/src/x.php"; printf 'm\n' > "$wt/db/migrations/001.sql"
  git -C "$wt" add -A && gitc "$wt" commit -q -m work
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
    > "$h/claude/projects/$(claude_dir "$wt")/s.jsonl"
  printf '%s\n' "$h"
}

run_metrics() { # <home> args...; the home's no-mistakes database is <home>/nm/state.sqlite
  local h=$1; shift
  FM_HOME=$h NM_HOME="$h/nm" CLAUDE_CONFIG_DIR="$h/claude" FM_CODEX_SESSIONS="$h/codex" bash "$METRICS" "$@"
}

summaries() { # <home> [<task>]: the persisted task.summary records
  jq -c --arg t "${2:-}" 'select(.event == "task.summary" and ($t == "" or .task == $t))' "$1/state/fleet-ledger.jsonl"
}

set_meta() { # <home> <key> <value>
  local m="$1/state/SW-1.meta"
  grep -v "^$2=" "$m" > "$m.tmp"; printf '%s=%s\n' "$2" "$3" >> "$m.tmp"; mv "$m.tmp" "$m"
}

test_record_writes_one_summary_row() {
  local h row
  h=$(make_home record)
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals 1 "$(summaries "$h" | wc -l | tr -d ' ')" "one summary row"
  row=$(summaries "$h")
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

test_retry_appends_once_per_incarnation() {
  local h
  h=$(make_home retry)
  run_metrics "$h" record SW-1 || fail "record failed"
  run_metrics "$h" record SW-1 || fail "retried record failed"
  assert_equals 1 "$(summaries "$h" | wc -l | tr -d ' ')" "a retried close keeps the one raw row"
  FM_HOME=$h bash "$LEDGER_SH" cleaned_up SW-1 || fail "cleanup record failed"
  run_metrics "$h" record SW-1 || fail "record after cleanup failed"
  assert_equals 1 "$(summaries "$h" | wc -l | tr -d ' ')" "a teardown rerun after its cleanup record keeps the one raw row"
  set_meta "$h" spawn_gen s1790000000.2.1
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals 2 "$(summaries "$h" | wc -l | tr -d ' ')" "a new launch of the same id gets its own row, even with no dispatch record"
  pass "the summary row is appended once per task incarnation"
}

test_nm_rounds_reasons_and_repo_scope() {
  local h row head prev root long
  h=$(make_home nm)
  printf 'y\n' > "$h/my_wt/src/y.php"
  git -C "$h/my_wt" add -A && gitc "$h/my_wt" commit -q -m more
  head=$(git -C "$h/my_wt" rev-parse HEAD); prev=$(git -C "$h/my_wt" rev-parse HEAD~1); root=$(git -C "$h/my_wt" rev-parse HEAD~2)
  long=$(printf 'd%.0s' $(seq 1 200))
  # A second project validated the same branch later, over the whole branch.
  mkdir -p "$h/nm" && sqlite3 "$h/nm/state.sqlite" "
    create table repos(id text, working_path text);
    create table runs(id text, repo_id text, branch text, base_sha text, head_sha text, created_at int);
    create table step_results(id text, run_id text, step_name text, step_order int, duration_ms int);
    create table step_rounds(id text, step_result_id text, round int, trigger_type text, findings_json text);
    insert into repos values('p1','$h/origin'),('p2','$h/other');
    insert into runs values('r1','p1','fm/SW-1','$prev','$head',1790000001),('r9','p2','fm/SW-1','$root','$head',1790000900);
    insert into step_results values('s0','r1','intent',0,10),('s1','r1','review',1,1000),('s3','r1','test',2,10),('s2','r1','ci',3,90000),('x','r9','ci',3,5000);
    insert into step_rounds values('i','s0',1,'initial',null),('t','s3',1,'initial','{\"findings\":[]}'),
      ('a','s1',1,'initial','{\"findings\":[{\"id\":\"x\",\"severity\":\"error\",\"description\":\"$long\",\"file\":\"f\"},{\"id\":\"y\",\"severity\":\"info\",\"description\":\"short\"}],\"summary\":\"\"}'),
      ('b','s1',2,'auto_fix','{\"findings\":[],\"summary\":\"\"}'),
      ('c','s2',1,'initial','{\"findings\":[{\"id\":\"z\",\"severity\":\"warning\",\"description\":\"ci\"}]}'),('d','s2',2,'auto_fix',null);"
  printf '%s\n' '{"claude-opus-5-5":{"input":10,"output":50,"cache_read":1,"cache_write":12}}' > "$h/config/fleet-metrics-prices.json"
  run_metrics "$h" record SW-1 || fail "record failed"
  row=$(summaries "$h")
  assert_equals '["fix_rounds","reasons","review_rounds"]' "$(jq -c '.nm_rounds | keys' <<<"$row")" "rounds and reasons only"
  assert_equals "2 2" "$(jq -r '"\(.nm_rounds.review_rounds) \(.nm_rounds.fix_rounds)"' <<<"$row")" "review rounds are the review step's; fix rounds are every non-initial round"
  assert_equals '[["review","x","error",160],["review","y","info",5],["ci","z","warning",2]]' \
    "$(jq -c '[.nm_rounds.reasons[] | [.step, .id, .severity, (.description | length)]]' <<<"$row")" "each finding keeps id, severity, step and a 160-character description"
  assert_equals '["description","id","severity","step"]' "$(jq -c '.nm_rounds.reasons[0] | keys' <<<"$row")" "nothing else from the gate record"
  assert_equals 90 "$(jq -r .ci_wait_s <<<"$row")" "ci wait of the task's own project's run, not a newer run of the same branch elsewhere"
  # The run's base is the previous push, so only y.php lies in its own range; the task changed 3 files.
  assert_equals 3 "$(jq -r .lines.files <<<"$row")" "lines cover the whole task, not only the run's last push"
  assert_equals '["cache_read","cache_write","input","output","source"]' "$(jq -c '.tokens | keys' <<<"$row")" "token counts only"
  # (10*10 + 20*50 + 30*1 + 40*12) / 1e6 from the fixture's prices and usage.
  assert_equals 0.00161 "$(jq -r .cost_usd_est <<<"$row")" "priced cost"
  pass "no-mistakes rounds, reasons, ci wait and cost come from the task's own run"
}

test_mixed_models_priced_per_message() {
  local h
  h=$(make_home mixed)
  printf '%s\n' '{"timestamp":"2026-10-01T00:00:02.000Z","message":{"id":"m2","model":"claude-haiku-x","usage":{"input_tokens":100,"output_tokens":0}}}' \
    >> "$h/claude/projects/$(claude_dir "$h/my_wt")/s.jsonl"
  printf '%s\n' '{"claude-opus-5-5":{"input":10,"output":50,"cache_read":1,"cache_write":12},"claude-haiku-x":{"input":2}}' > "$h/config/fleet-metrics-prices.json"
  run_metrics "$h" record SW-1 || fail "record failed"
  # 0.00161 for the opus message plus 100*2/1e6 for the haiku one.
  assert_equals 0.00181 "$(summaries "$h" | jq -r .cost_usd_est)" "each message at its own model's rate"
  pass "mixed-model usage is priced per model"
}

test_missing_rate_is_unknown_cost() {
  local h
  h=$(make_home norate)
  printf '%s\n' '{"claude-opus-5-5":{"input":10,"cache_read":1,"cache_write":12}}' > "$h/config/fleet-metrics-prices.json"
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals null "$(summaries "$h" | jq -c .cost_usd_est)" "output tokens with no output rate are not free"
  h=$(make_home zerorate)
  printf '%s\n' '{"claude-opus-5-5":{"input":10,"output":0,"cache_read":1,"cache_write":12}}' > "$h/config/fleet-metrics-prices.json"
  run_metrics "$h" record SW-1 || fail "record failed"
  # (10*10 + 20*0 + 30*1 + 40*12) / 1e6
  assert_equals 0.00061 "$(summaries "$h" | jq -r .cost_usd_est)" "an explicit zero rate is a rate"
  pass "a consumed usage category without a rate makes the cost unknown"
}

test_claude_subagent_usage_counted() {
  local h dir
  h=$(make_home subagent)
  dir="$h/claude/projects/$(claude_dir "$h/my_wt")"
  # Claude Code keeps a subagent's usage only in <session>/subagents/; m1 is
  # the parent's own message, repeated there as inherited context.
  mkdir -p "$dir/s/subagents"
  { head -n 1 "$dir/s.jsonl"
    printf '%s\n' '{"timestamp":"2026-10-01T00:00:02.000Z","isSidechain":true,"message":{"id":"m2","model":"claude-haiku-x","usage":{"input_tokens":100,"output_tokens":7,"cache_read_input_tokens":200,"cache_creation_input_tokens":300}}}' \
      '{"timestamp":"2026-09-01T00:00:00.000Z","isSidechain":true,"message":{"id":"m0","model":"claude-haiku-x","usage":{"input_tokens":9999,"output_tokens":9999}}}'
  } > "$dir/s/subagents/agent-a1.jsonl"
  printf '%s\n' '{"claude-opus-5-5":{"input":10,"output":50,"cache_read":1,"cache_write":12},"claude-haiku-x":{"input":2,"output":10,"cache_read":0.5,"cache_write":3}}' > "$h/config/fleet-metrics-prices.json"
  run_metrics "$h" record SW-1 || fail "record failed"
  # m1 (10 20 30 40) once plus m2 (100 7 200 300); m0 predates the launch.
  assert_equals "110 27 230 340" "$(summaries "$h" | jq -r '.tokens | "\(.input) \(.output) \(.cache_read) \(.cache_write)"')" "parent and subagent usage, each message once"
  # 0.00161 for m1 plus (100*2 + 7*10 + 200*0.5 + 300*3) / 1e6 = 0.00127.
  assert_equals 0.00288 "$(summaries "$h" | jq -r '.cost_usd_est * 1e8 | round / 1e8')" "subagent usage priced at its own model"
  pass "a Claude worker's subagent usage is counted and priced"
}

test_claude_pinned_account_root() {
  local h
  h=$(make_home pinned)
  mkdir -p "$h/pinned/projects"
  mv "$h/claude/projects/$(claude_dir "$h/my_wt")" "$h/pinned/projects/"
  set_meta "$h" account "$h/pinned"
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals 20 "$(summaries "$h" | jq -r .tokens.output)" "tokens from the pinned account's root"
  pass "a pinned Claude account's transcripts are read"
}

test_codex_sessions_summed_after_launch() {
  local h wt
  h=$(make_home codex)
  wt="$h/my_wt"
  set_meta "$h" harness codex; set_meta "$h" model gpt-x
  printf '%s\n' "{\"timestamp\":\"2026-08-01T00:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{\"cwd\":\"$wt\"}}" \
    '{"timestamp":"2026-09-01T00:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":10}}}}' \
    '{"timestamp":"2026-10-01T00:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":150,"cached_input_tokens":0,"output_tokens":30}}}}' \
    > "$h/codex/a.jsonl"
  printf '%s\n' "{\"timestamp\":\"2026-10-02T00:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{\"cwd\":\"$wt\"}}" \
    '{"timestamp":"2026-10-02T00:00:01.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":5}}}}' \
    > "$h/codex/b.jsonl"
  printf '%s\n' "{\"timestamp\":\"2026-10-02T00:00:00.000Z\",\"type\":\"session_meta\",\"payload\":{\"cwd\":\"/elsewhere\"}}" \
    '{"timestamp":"2026-10-02T00:00:01.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":9999,"output_tokens":9999}}}}' \
    > "$h/codex/c.jsonl"
  printf '%s\n' '{"gpt-x":{"input":1,"output":2,"cache_read":0.5}}' > "$h/config/fleet-metrics-prices.json"
  run_metrics "$h" record SW-1 || fail "record failed"
  # Session a after the launch: 50 in, 20 out; session b: 600 uncached in, 400 cached, 5 out.
  assert_equals "650 25 400" "$(summaries "$h" | jq -r '.tokens | "\(.input) \(.output) \(.cache_read)"')" "both sessions, only after the launch"
  # 650*1 + 25*2 + 400*0.5 = 900 per million.
  assert_equals 0.0009 "$(summaries "$h" | jq -r .cost_usd_est)" "priced at the task's model"
  pass "Codex usage sums every session of the worktree after the launch"
}

test_overlapping_decisions_wait() {
  local h row
  h=$(make_home overlap)
  printf '%s\n' 'working [at=1790000000]: a' 'needs-decision [at=1790000100] [key=a]: q1' 'needs-decision [at=1790000120] [key=b]: q2' \
    'resolved [at=1790000130] [key=a]: x' 'resolved [at=1790000160] [key=b]: y' 'working [at=1790000200]: note [at=1790000999] in text' \
    'needs-decision [at=1790000300] [key=c]: q3' 'done [at=1790000400]: ok' > "$h/state/SW-1.status"
  run_metrics "$h" record SW-1 || fail "record failed"
  row=$(summaries "$h")
  # Open 100-160 (union of a and b) and 300-400 (c, closed by the terminal line).
  assert_equals 160 "$(jq -r .captain_wait_s <<<"$row")" "wait is the union of open decisions"
  assert_equals 240 "$(jq -r .work_s <<<"$row")" "work time"
  pass "overlapping decisions and a terminal close are timed once"
}

test_landed_branch_uses_recorded_range() {
  local h range
  h=$(make_home landed)
  set_meta "$h" mode local-only
  range=$(run_metrics "$h" range SW-1) || fail "range failed"
  assert_equals "$(git -C "$h/my_wt" rev-parse HEAD~1) $(git -C "$h/my_wt" rev-parse HEAD)" "$range" "range is the merge base and head"
  set_meta "$h" metrics_range "$range"
  { git -C "$h/origin" fetch -q "$h/my_wt" fm/SW-1 && git -C "$h/origin" merge -q --ff-only FETCH_HEAD \
    && git -C "$h/my_wt" fetch -q origin; } || fail "landing the branch failed"
  assert_equals "" "$(git -C "$h/my_wt" diff --name-only "$(git -C "$h/my_wt" merge-base HEAD origin/main)" HEAD)" "the landed branch's merge-base diff is empty"
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals 2 "$(summaries "$h" | jq -r .lines.files)" "the recorded range survives the landing"
  pass "a landed branch is measured from the range recorded when it was ready"
}

test_unlanded_run_does_not_override_landed_range() {
  local h landed base later
  h=$(make_home unlanded)
  base=$(git -C "$h/my_wt" rev-parse HEAD~1); landed=$(git -C "$h/my_wt" rev-parse HEAD)
  printf 'z\n' > "$h/my_wt/src/z.php"
  git -C "$h/my_wt" add -A && gitc "$h/my_wt" commit -q -m attempt
  later=$(git -C "$h/my_wt" rev-parse HEAD)
  set_meta "$h" metrics_range "$base $landed"
  mkdir -p "$h/nm" && sqlite3 "$h/nm/state.sqlite" "
    create table repos(id text, working_path text);
    create table runs(id text, repo_id text, branch text, base_sha text, head_sha text, created_at int);
    create table step_results(id text, run_id text, step_name text, step_order int, duration_ms int);
    create table step_rounds(id text, step_result_id text, round int, trigger_type text, findings_json text);
    insert into repos values('p1','$h/origin');
    insert into runs values('rb','p1','fm/SW-1','$base','$later',1790000500);"
  run_metrics "$h" record SW-1 || fail "record failed"
  # The landed range base..landed changes src/x.php and the migration; the abandoned run adds z.php.
  assert_equals 2 "$(summaries "$h" | jq -r .lines.files)" "a run whose head did not land does not replace the landed range"
  assert_equals null "$(summaries "$h" | jq -c .nm_rounds)" "an abandoned run's rounds are not the task's"
  set_meta "$h" metrics_range "$base $later"
  set_meta "$h" spawn_gen s1790000000.2.1
  sqlite3 "$h/nm/state.sqlite" "update runs set head_sha = '$landed'"
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals '[3,null]' "$(summaries "$h" | tail -n1 | jq -c '[.lines.files, .nm_rounds]')" "work added after a run is not credited with its validation"
  set_meta "$h" spawn_gen s1790000000.3.1
  sqlite3 "$h/nm/state.sqlite" "update runs set head_sha = '$later'"
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals '[3,0]' "$(summaries "$h" | tail -n1 | jq -c '[.lines.files, .nm_rounds.review_rounds]')" "the run that validated the landed head is used"
  pass "a run is credited only when it validated the landed head"
}

test_unbound_run_ignored_before_publication() {
  local h b row
  h=$(make_home unbound)
  printf 'b\n' > "$h/my_wt/src/b.php"
  git -C "$h/my_wt" add -A && gitc "$h/my_wt" commit -q -m attempt
  b=$(git -C "$h/my_wt" rev-parse HEAD)
  git -C "$h/my_wt" reset -q --hard HEAD~1
  mkdir -p "$h/nm" && sqlite3 "$h/nm/state.sqlite" "
    create table repos(id text, working_path text);
    create table runs(id text, repo_id text, branch text, base_sha text, head_sha text, created_at int);
    create table step_results(id text, run_id text, step_name text, step_order int, duration_ms int);
    create table step_rounds(id text, step_result_id text, round int, trigger_type text, findings_json text);
    insert into repos values('p1','$h/origin');
    insert into runs values('ra','p1','fm/SW-1','$(git -C "$h/my_wt" rev-parse HEAD~1)','$(git -C "$h/my_wt" rev-parse HEAD)',1790000100),
      ('rb','p1','fm/SW-1','$(git -C "$h/my_wt" rev-parse HEAD~1)','$b',1790000200);
    insert into step_results values('sa','ra','review',1,10),('sb','rb','ci',3,5000);
    insert into step_rounds values('a','sa',1,'initial','{\"findings\":[]}');"
  run_metrics "$h" record SW-1 || fail "record failed"
  row=$(summaries "$h")
  # Run A is at the worktree's head; run B's head was reset away and is not on its history.
  assert_equals '[1,0]' "$(jq -c '[.nm_rounds.review_rounds, .ci_wait_s]' <<<"$row")" "rounds and CI of the run the worktree still holds"
  assert_equals 2 "$(jq -r .lines.files <<<"$row")" "lines of the worktree's own head, not the abandoned run's"
  pass "an unpublished ship binds its run to the worktree's current head"
}

test_untimed_terminal_outcome() {
  local h
  h=$(make_home untimed)
  printf 'working [at=1790000100]: a\ndone: ok\n' > "$h/state/SW-1.status"
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals '["done",null]' "$(summaries "$h" | jq -c '[.outcome, .work_s]')" "untimed terminal line"
  printf 'working [at=1790000100]: a\nneeds-decision [at=1790000200] [key=k]: q\n' > "$h/state/SW-1.status"
  set_meta "$h" spawn_gen s1790000000.2.1
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals '[null,null,null]' "$(summaries "$h" | tail -n1 | jq -c '[.outcome, .work_s, .captain_wait_s]')" "a task closed with no terminal line has no known end"
  pass "an untimed or missing terminal line leaves the times unknown"
}

test_rename_counts_both_paths() {
  local h row
  h=$(make_home rename)
  git -C "$h/my_wt" mv src/x.php db/migrations/002.sql && gitc "$h/my_wt" commit -q -m move
  set_meta "$h" metrics_range "$(git -C "$h/my_wt" rev-parse HEAD~1) $(git -C "$h/my_wt" rev-parse HEAD)"
  run_metrics "$h" record SW-1 || fail "record failed"
  row=$(summaries "$h")
  assert_equals '[1,1,["db","src"]]' "$(jq -c '[.lines.files, .lines.migrations, .lines.areas]' <<<"$row")" "a cross-directory rename"
  pass "a rename is one file whose old and new paths both count"
}

test_records_only_reads_no_worktree() {
  local h row
  h=$(make_home recordsonly)
  run_metrics "$h" record SW-1 --records-only || fail "record failed"
  row=$(summaries "$h")
  assert_equals '[null,null,null,"done",300,"L"]' \
    "$(jq -c '[.tokens, .cost_usd_est, .lines, .outcome, .captain_wait_s, .complexity.estimated]' <<<"$row")" "own metadata and status, no worktree reads"
  pass "a records-only close summarizes the task without reading its reassigned worktree"
}

test_scout_not_applicable() {
  local h
  h=$(make_home scout)
  set_meta "$h" kind scout
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals '["not_applicable","not_applicable","not_applicable"]' \
    "$(summaries "$h" | jq -c '[.lines, .complexity.actual, .complexity.error]')" "scouts are exempt"
  pass "a scout's lines and estimate error are not applicable"
}

test_flag_off() {
  local h
  h=$(make_home off)
  rm "$h/config/fleet-ledger"
  run_metrics "$h" record SW-1 || fail "record with the flag off must succeed"
  assert_absent "$h/state/fleet-ledger.jsonl" "ledger with the flag off"
  pass "flag off writes nothing"
}

test_relaunch_keeps_first_launch() {
  local h
  h=$(make_home relaunch)
  printf '%s\n' '{"v":1,"ts":1790000000,"event":"task.dispatched","task":"SW-1","kind":"ship","project":"origin","harness":"claude","model":null}' > "$h/state/fleet-ledger.jsonl"
  set_meta "$h" spawn_gen s1790000600.1.1
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals 700 "$(summaries "$h" | jq -r .work_s)" "work time counts from the dispatch, not the relaunch"
  pass "a relaunch keeps the first launch as the window start"
}

test_prior_incarnation_dispatch_ignored() {
  local h
  h=$(make_home incarnation)
  # An earlier incarnation closed before summary rows existed; this one was
  # dispatched while the ledger was off, so it has no dispatch record of its own.
  printf '%s\n' '{"v":1,"ts":1780000000,"event":"task.dispatched","task":"SW-1"}' \
    '{"v":1,"ts":1780000600,"event":"task.cleaned_up","task":"SW-1"}' > "$h/state/fleet-ledger.jsonl"
  set_meta "$h" spawn_gen s1790000600.1.1
  run_metrics "$h" record SW-1 || fail "record failed"
  assert_equals 100 "$(summaries "$h" | jq -r .work_s)" "work time counts from this incarnation's launch"
  pass "an earlier incarnation's dispatch is not this task's launch"
}

test_ticket_shape() {
  local h
  h=$(make_home ticket)
  mv "$h/state/SW-1.meta" "$h/state/SW-1-retry.meta"
  run_metrics "$h" record SW-1-retry || fail "record failed"
  assert_equals null "$(summaries "$h" SW-1-retry | jq -c .ticket)" "an id that is not ABC-123 has no ticket"
  pass "only ABC-123 ids are tickets"
}

test_complexity_grammar() {
  local out
  bash "$METRICS" check-complexity M:fix 2>/dev/null || fail "M:fix must be valid"
  bash "$METRICS" check-complexity XL:migration 2>/dev/null || fail "XL:migration must be valid"
  bash "$METRICS" check-complexity big:fix 2>/dev/null && fail "unknown class must be refused"
  bash "$METRICS" check-complexity S:chore 2>/dev/null && fail "unknown type must be refused"
  out=$("$ROOT/bin/fm-spawn.sh" t "$TMP_ROOT" --scout --complexity=bad 2>&1) && fail "spawn must refuse a bad estimate"
  assert_contains "$out" "--complexity must start with S, M, L or XL" "spawn refuses the estimate by its grammar"
  out=$("$ROOT/bin/fm-spawn.sh" t "$TMP_ROOT" --scout --complexity=M:fix 2>&1)
  case "$out" in *--complexity*) fail "spawn must accept a valid estimate: $out" ;; esac
  out=$("$ROOT/bin/fm-spawn.sh" a="$TMP_ROOT" b="$TMP_ROOT" --scout --complexity=M:fix 2>&1) && fail "a batch spawn must refuse a shared estimate"
  assert_contains "$out" "--complexity is a per-task estimate" "a batch spawn refuses one estimate for every task"
  bash "$LEDGER_SH" summary x not-json 2>/dev/null && fail "ledger summary must refuse a non-object"
  pass "the complexity grammar is enforced by the checker and by spawn"
}

test_record_writes_one_summary_row
test_retry_appends_once_per_incarnation
test_nm_rounds_reasons_and_repo_scope
test_mixed_models_priced_per_message
test_missing_rate_is_unknown_cost
test_claude_subagent_usage_counted
test_claude_pinned_account_root
test_codex_sessions_summed_after_launch
test_overlapping_decisions_wait
test_landed_branch_uses_recorded_range
test_unlanded_run_does_not_override_landed_range
test_unbound_run_ignored_before_publication
test_untimed_terminal_outcome
test_rename_counts_both_paths
test_records_only_reads_no_worktree
test_scout_not_applicable
test_flag_off
test_relaunch_keeps_first_launch
test_prior_incarnation_dispatch_ignored
test_ticket_shape
test_complexity_grammar
