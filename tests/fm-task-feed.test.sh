#!/usr/bin/env bash
# Behavior tests for bin/fm-task-feed.sh: finished tasks reach the knowledge
# base once, through the script's public commands. The mcp package is replaced
# by a stub on PYTHONPATH that keeps its cards in a JSON file.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-task-feed)
FEED="$ROOT/bin/fm-task-feed.sh"
STUBS=$TMP_ROOT/stubs
mkdir -p "$STUBS/mcp/client"

cat > "$STUBS/mcp/__init__.py" <<'PY'
import json
import os
from types import SimpleNamespace as N


class ClientSession:
    def __init__(self, reader, writer):
        pass

    async def __aenter__(self):
        return self

    async def __aexit__(self, *args):
        return False

    async def initialize(self):
        pass

    async def call_tool(self, tool, args):
        path = os.environ["STUB_DIR"] + "/cards.json"
        cards = json.load(open(path)) if os.path.exists(path) else {}
        body = {"status": "ok"}
        if os.path.exists(os.environ["STUB_DIR"] + "/down"):
            body = {"status": "error", "error": "server down"}
        elif tool == "get_document_by_slug":
            if args["slug"] not in cards:
                body = {"status": "error", "error": "No document found with slug=" + args["slug"]}
        else:
            meta = json.loads(args["metadata_json"])
            old = cards.get(meta["slug"], {})
            writes = old.get("writes", []) + [tool]
            cards[meta["slug"]] = {"text": args["chunk_text"], "meta": meta, "writes": writes}
            json.dump(cards, open(path, "w"))
        return N(content=[N(text=json.dumps(body))])
PY
: > "$STUBS/mcp/client/__init__.py"
cat > "$STUBS/mcp/client/sse.py" <<'PY'
import contextlib


@contextlib.asynccontextmanager
async def sse_client(url, **kwargs):
    yield None, None
PY

PYTHON=$(command -v python3)

make_home() {  # <name>
  local d=$TMP_ROOT/$1
  mkdir -p "$d/home/state" "$d/home/data" "$d/home/config" "$d/stub"
  printf '{"mcpServers":{"rag_qdrant_server":{"url":"http://stub"}}}\n' > "$d/mcp.json"
  cat > "$d/home/config/task-feed.json" <<JSON
{"mcp_config": "$d/mcp.json", "since": "2000-01-01",
 "exclude": ["pal-*"]}
JSON
  printf '%s\n' "$d"
}

feed() {  # <case> <args...>
  local d=$1
  shift
  FM_HOME="$d/home" STUB_DIR="$d/stub" PYTHONPATH="$STUBS" FM_TASK_FEED_PYTHON="$PYTHON" \
    "$FEED" "$@"
}

make_task() {  # <home> <id>
  mkdir -p "$1/data/$2"
  printf "## Captain's intent\nfix the importer\n## Firstmate spec\n" > "$1/data/$2/brief.md"
}

card() {  # <home> <id>
  printf '## What was asked\nx\n## What was found or changed\nworker words\n## Fix or workaround\ny\n## Links\nz\n\nProject: demo\nDate: 2026-01-02\nRefs: none\n' \
    > "$1/data/$2/portolano.md"
}

cards() {  # <case> <jq filter>
  jq -r "$2" "$1/stub/cards.json"
}

test_worker_card_is_fed_once() {
  local d
  d=$(make_home card)
  make_task "$d/home" t1
  card "$d/home" t1
  printf 'kind=ship\nproject=/x/demo\nspawn_gen=g1\n' > "$d/home/state/t1.meta"
  feed "$d" capture t1
  rm "$d/home/state/t1.meta"
  feed "$d" drain >/dev/null
  feed "$d" drain >/dev/null
  assert_equals '["ingest_document"]' "$(cards "$d" '."task-report-main-t1".writes | tojson')" 'one write per task'
  assert_contains "$(cards "$d" '."task-report-main-t1".text')" 'worker words' 'the card text is the worker card'
  assert_equals '["admin","infra"] 2026-01-02 info firstmate' \
    "$(cards "$d" '."task-report-main-t1".meta | "\(.rbac_roles|tojson) \(.document_date) \(.document_type) \(.author)"')" \
    'card metadata'
  pass 'a worker card is ingested once, as written'
}

test_task_without_a_card_is_held_until_a_worker_writes_one() {
  local d out target
  d=$(make_home held)
  make_task "$d/home" t2
  printf 'found it\n' > "$d/home/data/t2/report.md"
  out=$(feed "$d" check)
  assert_contains "$out" '1 finished tasks have no card' 'the held task was not surfaced'
  assert_equals '' "$(feed "$d" check)" 'the held task was surfaced twice in a day'
  feed "$d" drain >/dev/null
  assert_absent "$d/stub/cards.json" 'a task without a card was ingested'
  assert_present "$d/home/data/task-feed/queue/main~t2.json" 'a task without a card left the queue'
  target=$(feed "$d" missing | sed -n 's/.*\twrite //p')
  assert_equals "$d/home/data/task-feed/cards/main~t2.md" "$target" 'missing named the wrong card file'
  mkdir -p "$(dirname "$target")"
  card "$d/home" t2
  mv "$d/home/data/t2/portolano.md" "$target"
  printf 'password: hunter2secret\nmail mario.rossi@example.com\n' >> "$target"
  feed "$d" drain >/dev/null
  assert_contains "$(cards "$d" '."task-report-main-t2".text')" 'worker words' 'the written card was not fed'
  assert_not_contains "$(cards "$d" '."task-report-main-t2".text')" 'hunter2secret' 'a secret was ingested'
  assert_not_contains "$(cards "$d" '."task-report-main-t2".text')" 'mario.rossi' 'an email was ingested'
  pass 'a task without a card is held, listed, and fed redacted once a card is written'
}

test_failure_stays_queued_reports_and_retries() {
  local d out
  d=$(make_home retry)
  make_task "$d/home" t3
  card "$d/home" t3
  : > "$d/stub/down"
  feed "$d" drain >/dev/null 2>&1 && fail 'a failed ingest must exit non-zero'
  assert_present "$d/home/data/task-feed/queue/main~t3.json" 'a failed task left the queue'
  out=$(feed "$d" check)
  assert_contains "$out" 'main/t3 not yet in the knowledge base, will retry' 'the failure was not surfaced'
  assert_equals '' "$(feed "$d" check)" 'the same failure was surfaced twice'
  rm "$d/stub/down"
  rm "$d/home/data/task-feed/failures.json"
  feed "$d" drain >/dev/null
  assert_absent "$d/home/data/task-feed/queue/main~t3.json" 'the retried task stayed queued'
  assert_equals 'ingest_document' "$(cards "$d" '."task-report-main-t3".writes[0]')" 'the retry fed it'
  pass 'a failed task stays queued, is reported once, and is fed on retry'
}

test_rerun_updates_the_same_card() {
  local d
  d=$(make_home rerun)
  make_task "$d/home" t4
  card "$d/home" t4
  feed "$d" drain >/dev/null
  rm "$d/home/data/task-feed/fed.jsonl"
  feed "$d" drain >/dev/null
  assert_equals '["ingest_document","update_document_by_slug"]' \
    "$(cards "$d" '."task-report-main-t4".writes | tojson')" 'a rerun duplicated the card'
  pass 'a rerun updates the card under the same slug'
}

test_sweep_finds_finished_tasks_in_every_local_home() {
  local d other queue
  d=$(make_home sweep)
  other=$d/mate
  mkdir -p "$other/data" "$other/state"
  printf 'mate\n' > "$other/.fm-secondmate-home"
  printf -- '- mate - Does things (home: %s; scope: x; added 2026-01-01)\n- far - Remote (host: h; root: /r; home: %s; scope: y)\n' \
    "$other" "$other" > "$d/home/data/secondmates.md"
  make_task "$d/home" live
  card "$d/home" live
  : > "$d/home/state/live.meta"
  make_task "$d/home" pal-seat
  card "$d/home" pal-seat
  make_task "$d/home" queued-only
  make_task "$d/home" shipped
  printf '## Done\n- [x] shipped - Fix (repo: demo) (done 2026-02-03)\n  https://github.com/o/r/pull/9\n' \
    > "$d/home/data/backlog.md"
  make_task "$other" theirs
  card "$other" theirs
  feed "$d" sweep
  queue=$(cd "$d/home/data/task-feed/queue" && printf '%s ' *)
  assert_equals 'main~shipped.json mate~theirs.json ' "$queue" 'sweep queued the wrong tasks'
  assert_absent "$other/data/task-feed" 'sweep wrote into another home'
  pass 'sweep queues missed finished tasks from this and local secondmate homes only'
}

test_backfill_dry_run_counts_missing_cards_and_sends_nothing() {
  local d out
  d=$(make_home backfill)
  make_task "$d/home" a
  printf 'report\n' > "$d/home/data/a/report.md"
  make_task "$d/home" b
  printf 'report\n' > "$d/home/data/b/report.md"
  card "$d/home" b
  out=$(feed "$d" backfill)
  assert_contains "$out" '2 tasks' 'backfill listed the wrong count'
  assert_contains "$out" '1 cards for a worker to write' 'backfill miscounted missing cards'
  assert_absent "$d/home/data/task-feed" 'a dry run queued something'
  assert_absent "$d/stub/cards.json" 'a dry run ingested something'
  pass 'backfill is a dry run by default and counts the missing cards'
}

test_graph_links_tickets_requests_and_tasks_and_updates_on_change() {
  local d out
  d=$(make_home graph)
  mkdir -p "$d/bin" "$d/home/data/task-feed/tickets"
  jq '.graph = {gitlab: ["g/WebApp"], project_of: {WebApp: "demo"}, ticket_prefixes: ["GOP"]}' \
    "$d/home/config/task-feed.json" > "$d/config.tmp"
  mv "$d/config.tmp" "$d/home/config/task-feed.json"
  printf '[{"key":"GOP-7","summary":"Importer breaks","status":"In progress","updated":null,"description":{"type":"doc"}}]\n' \
    > "$d/home/data/task-feed/tickets/a.json"
  cat > "$d/bin/glab" <<'SH'
#!/usr/bin/env bash
[ "$(cat "$STUB_DIR/state")" = gone ] && { echo '[]'; exit 0; }
printf '[{"iid":3,"title":"GOP-7 fix importer","state":"%s","source_branch":"fm/gop-7","target_branch":"main","web_url":"https://gitlab.com/g/WebApp/-/merge_requests/3","description":"mail a.b@example.com","created_at":"2099-01-01T00:00:00Z","merged_at":null}]\n' "$(cat "$STUB_DIR/state")"
SH
  chmod +x "$d/bin/glab"
  printf 'opened' > "$d/stub/state"
  out=$(PATH="$d/bin:$PATH" feed "$d" graph)
  assert_contains "$out" 'mr-webapp-3' 'the dry run did not list the request card'
  assert_absent "$d/stub/cards.json" 'the graph dry run wrote cards'
  PATH="$d/bin:$PATH" feed "$d" graph --apply >/dev/null
  assert_equals '["jira-gop-7","project-demo"]' \
    "$(cards "$d" '."mr-webapp-3".meta.relates_to | tojson')" 'request links'
  assert_equals '["project-demo"]' "$(cards "$d" '."jira-gop-7".meta.relates_to | tojson')" 'ticket links'
  assert_not_contains "$(cards "$d" '."mr-webapp-3".text')" 'a.b@example.com' 'an email was ingested'
  printf 'merged' > "$d/stub/state"
  PATH="$d/bin:$PATH" feed "$d" graph --apply >/dev/null
  assert_equals '["ingest_document","update_document_by_slug"]' \
    "$(cards "$d" '."mr-webapp-3".writes | tojson')" 'a state change did not update the card'
  assert_equals '["ingest_document"]' "$(cards "$d" '."project-demo".writes | tojson')" \
    'an unchanged card was rewritten'
  printf 'gone' > "$d/stub/state"
  printf '[{"key":"GOP-7","summary":"Importer breaks","status":"Released"}]\n' \
    > "$d/home/data/task-feed/tickets/b.json"
  PATH="$d/bin:$PATH" feed "$d" graph --apply >/dev/null
  assert_contains "$(cards "$d" '."jira-gop-7".text')" 'Status: Released' 'the changed ticket was not rewritten'
  assert_contains "$(cards "$d" '."jira-gop-7".text')" \
    'Implemented by: https://gitlab.com/g/WebApp/-/merge_requests/3 (merged)' \
    'a request that left the window was dropped from its ticket'
  pass 'graph links tickets, requests, and projects and rewrites only changed cards'
}

test_graph_forge_failure_is_reported_by_check() {
  local d
  d=$(make_home graphfail)
  mkdir -p "$d/bin"
  jq '.graph = {gitlab: ["g/WebApp"]}' "$d/home/config/task-feed.json" > "$d/config.tmp"
  mv "$d/config.tmp" "$d/home/config/task-feed.json"
  printf '#!/usr/bin/env bash\necho "401 Unauthorized" >&2\nexit 1\n' > "$d/bin/glab"
  chmod +x "$d/bin/glab"
  PATH="$d/bin:$PATH" feed "$d" graph --apply >/dev/null && fail 'a failed graph run must exit non-zero'
  assert_contains "$(feed "$d" check)" 'graph not yet in the knowledge base, will retry' \
    'a failed graph run was not surfaced'
  pass 'a graph run that fails at the forge is reported by check'
}

test_task_card_links_the_configured_ticket_prefixes_only() {
  local d
  d=$(make_home prefixes)
  jq '.graph = {ticket_prefixes: ["ABC"]}' "$d/home/config/task-feed.json" > "$d/config.tmp"
  mv "$d/config.tmp" "$d/home/config/task-feed.json"
  printf '{"jira-abc-12":{"text":"t","meta":{},"writes":[]},"jira-gop-7":{"text":"t","meta":{},"writes":[]}}' \
    > "$d/stub/cards.json"
  make_task "$d/home" t6
  card "$d/home" t6
  sed -i 's/^Refs: none$/Refs: ABC-12 GOP-7/' "$d/home/data/t6/portolano.md"
  feed "$d" drain >/dev/null
  assert_equals '["jira-abc-12"]' "$(cards "$d" '."task-report-main-t6".meta.relates_to | tojson')" \
    'the task card did not link exactly the configured ticket'
  pass 'a task card links the tickets of the configured prefixes only'
}

test_bad_card_date_does_not_stop_the_feed() {
  local d
  d=$(make_home baddate)
  make_task "$d/home" t7
  card "$d/home" t7
  sed -i 's/^Date: .*/Date: 2026-02-30/' "$d/home/data/t7/portolano.md"
  make_task "$d/home" t8
  card "$d/home" t8
  feed "$d" drain >/dev/null
  assert_not_contains "$(feed "$d" check)" 'check failed' 'a bad card date broke check'
  assert_equals "$(date +%F)" "$(cards "$d" '."task-report-main-t7".meta.document_date')" \
    'a bad card date did not fall back to the file date'
  assert_contains "$(cards "$d" '."task-report-main-t8".text')" 'worker words' 'a sibling task was not fed'
  pass 'a card with an impossible date is fed under its file date and blocks nothing'
}

test_check_asks_for_stale_ticket_exports_once_per_interval() {
  local d out
  d=$(make_home tickets)
  jq '.graph = {ticket_prefixes: ["ABC"], tickets_every_hours: 24}' \
    "$d/home/config/task-feed.json" > "$d/config.tmp"
  mv "$d/config.tmp" "$d/home/config/task-feed.json"
  out=$(feed "$d" check)
  assert_contains "$out" 'export the ABC tickets changed since 2000-01-01' 'a missing export was not requested'
  assert_contains "$out" "$d/home/data/task-feed/tickets/" 'the request did not name the export file'
  assert_equals '' "$(feed "$d" check)" 'the export was requested twice in one interval'
  rm "$d/home/data/task-feed/tickets.stamp"
  mkdir -p "$d/home/data/task-feed/tickets"
  printf '[]\n' > "$d/home/data/task-feed/tickets/x.json"
  assert_equals '' "$(feed "$d" check)" 'a fresh export was requested again'
  pass 'check asks for a ticket export only when the exports are stale, once per interval'
}

test_without_config_check_is_silent() {
  local d
  d=$(make_home off)
  rm "$d/home/config/task-feed.json"
  make_task "$d/home" t5
  card "$d/home" t5
  assert_equals '' "$(feed "$d" check)" 'a disabled home printed something'
  assert_absent "$d/home/data/task-feed" 'a disabled home queued something'
  printf 'not json' > "$d/home/config/task-feed.json"
  assert_contains "$(feed "$d" check)" 'check failed, nothing is being fed' 'a broken config was silent'
  pass 'a home without the config does nothing'
}

test_worker_card_is_fed_once
test_task_without_a_card_is_held_until_a_worker_writes_one
test_failure_stays_queued_reports_and_retries
test_rerun_updates_the_same_card
test_sweep_finds_finished_tasks_in_every_local_home
test_backfill_dry_run_counts_missing_cards_and_sends_nothing
test_graph_links_tickets_requests_and_tasks_and_updates_on_change
test_graph_forge_failure_is_reported_by_check
test_task_card_links_the_configured_ticket_prefixes_only
test_bad_card_date_does_not_stop_the_feed
test_check_asks_for_stale_ticket_exports_once_per_interval
test_without_config_check_is_silent
