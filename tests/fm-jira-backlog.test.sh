#!/usr/bin/env bash
# Behavior tests for bin/fm-jira-backlog.sh: a Jira export becomes backlog items
# the dashboard plan reads, keyed on the Jira key, through the public commands.
# Writes go through the real tasks-axi; the suite skips when it is absent.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SYNC="$ROOT/bin/fm-jira-backlog.sh"
TMP_ROOT=$(fm_test_tmproot fm-jira-backlog)
unset TASKS_AXI_FILE TASKS_AXI_BACKEND FM_HOME FM_ROOT_OVERRIDE FM_DATA_OVERRIDE \
  FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_JIRA_BACKLOG_TASKS_AXI

make_home() {  # <name>; prints the home
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/config"
  cat > "$home/config/jira-backlog.json" <<'JSON'
{"projects": ["GOP", "SW"], "site": "https://example.atlassian.net", "repo_of": {"GOP": "GOPlanner"}, "hour": 0}
JSON
  cat > "$home/data/backlog.md" <<'MD'
# Backlog

## In flight
- [ ] gop5-fix - GOP-5: fix in corso (repo: GOPlanner) (kind: ship) (since 2026-12-01)
  Note locale in corso.

## Queued
- [ ] gop2-mappa - GOP-2: mappa nuova (repo: GOPlanner) (kind: ship) (since 2026-12-01)
  Decisione del capitano: farla blu.
- [ ] doppio - GOP-3 e GOP-4 insieme (since 2026-12-01)
- [ ] gop8-a - GOP-8: prima parte (since 2026-12-01)
- [ ] gop8-b - GOP-8: seconda parte (since 2026-12-01)
- [ ] GOP-11 - Esplorazione locale (kind: scout) (since 2026-12-01)
- [ ] locale - lavoro senza ticket (since 2026-12-01)

## Done
- [x] gop10-fatto - GOP-10: fatto qui (since 2026-11-30)
MD
  printf '%s\n' "$home"
}

issue() {  # <key> <type> <category> <summary> [parent] [due] [description] [labels-json]
  jq -cn --arg k "$1" --arg t "$2" --arg c "$3" --arg s "$4" --arg p "${5:-}" \
    --arg d "${6:-}" --arg desc "${7:-}" --argjson l "${8:-[\"web\"]}" '{key: $k, fields: {
      summary: $s, issuetype: {name: $t}, project: {key: ($k | split("-")[0])},
      status: {name: (if $c == "done" then "Completata" else "Da completare" end),
               statusCategory: {key: $c}},
      parent: (if $p == "" then null else {key: $p} end),
      duedate: (if $d == "" then null else $d end), labels: $l,
      description: (if $desc == "" then null else $desc end)}}'
}

export_dir() {  # <home> <stamp> <issue-json-lines...>; writes a complete export
  local home=$1 stamp=$2 dir
  shift 2
  dir="$home/data/jira-backlog/exports/$stamp"
  mkdir -p "$dir"
  printf '%s\n' "$@" | jq -s '{issues: {nodes: .}}' > "$dir/page-1.json"
  printf '{"total": %s}\n' "$#" > "$dir/manifest.json"
}

run() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" "$SYNC" "$@"
}

body_of() {  # <home> <id>
  awk -v id="$2" '
    /^- \[/ { line = $0; sub(/^- \[.\] /, "", line); split(line, f, " "); on = (f[1] == id); next }
    /^## / { on = 0 }
    on { sub(/^  /, ""); print }
  ' "$1/data/backlog.md"
}

effective() {  # <home> <id> <key>; the value of the last <key> line, as readers take it
  body_of "$1" "$2" | sed -n "s/^$3: //p" | tail -n 1
}

dashboard_edit() {  # <home> <id> <key line...>; writes the body as a dashboard edit does:
  # the effective parent, target, commitment, and labels lines leave their place
  # (inside the block) and the edited set is appended after the rest of the body
  local home=$1 id=$2 file
  shift 2
  file="$TMP_ROOT/edit-$id.md"
  { body_of "$home" "$id" | awk '
      { line[NR] = $0 }
      /^(parent|target|commitment|labels):/ { split($0, f, ":"); last[f[1]] = NR }
      END { for (k in last) drop[last[k]] = 1
            for (i = 1; i <= NR; i++) if (!(i in drop)) print line[i] }'
    printf '%s\n' "$@"; } > "$file"
  tasks-axi update "$id" --body-file "$file" --file "$home/data/backlog.md" >/dev/null \
    || fail "dashboard edit of $id failed"
}

first_export() {  # <home>
  export_dir "$1" 20261208-010000 \
    "$(issue GOP-1 Epic indeterminate 'Epic mappe' '' 2026-12-20)" \
    "$(issue GOP-2 Task new 'Mappa nuova' GOP-1 '' $'Fare la mappa.\nparent: falso\n\n## Criteri di accettazione\n- si vede')" \
    "$(issue GOP-3 Task new 'Terzo' GOP-1)" \
    "$(issue GOP-4 Task new 'Quarto')" \
    "$(issue GOP-5 Task new 'In corso' GOP-1)" \
    "$(issue GOP-6 Task new 'Sesto' GOP-1)" \
    "$(issue GOP-8 Task new 'Ottavo')" \
    "$(issue GOP-10 Task new 'Decimo')" \
    "$(issue GOP-11 Task new 'Esplorare')" \
    "$(issue GOP-12 Story new 'Figlia di otto' GOP-8)" \
    "$(issue GOP-13 Task new 'Figlia di dieci' GOP-10)" \
    "$(issue SW-7 Task new 'Software sette' GOP-9)" \
    "$(issue GOP-9 Epic 'done' 'Epic chiusa')"
}

test_first_import_creates_links_and_is_idempotent() {
  local home out before body
  home=$(make_home first)
  first_export "$home"
  before=$(cat "$home/data/backlog.md")
  out=$(run "$home" plan) || fail "plan failed: $out"
  assert_contains "$out" 'counts: epics=2 stories=1 tasks=3 merged=2 updated=1 closed=1 reopened=0 skipped=0 ambiguous=3 done_local=1' 'plan counts'
  assert_contains "$out" 'merge GOP-2 into gop2-mappa' 'single citing item not linked'
  assert_contains "$out" 'ambiguous item doppio: cites more than one key' 'multi-key item not listed'
  assert_contains "$out" 'ambiguous GOP-3: cited by doppio; not imported' 'key of a multi-key item not listed'
  assert_contains "$out" 'ambiguous GOP-8: cited by gop8-a, gop8-b; not imported' 'key cited twice not listed'
  assert_contains "$out" 'done locally, open on Jira GOP-10: cited by gop10-fatto' 'done citing item not listed'
  assert_contains "$out" 'ambiguous parent GOP-8: no single item stands for it; GOP-12 written without a parent line' 'orphaned child not listed'
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'plan wrote the backlog'

  out=$(run "$home" apply) || fail "apply failed: $out"
  assert_grep '- [ ] GOP-1 - Epic mappe (repo: GOPlanner) (kind: epic)' "$home/data/backlog.md" 'epic not created'
  assert_grep '- [ ] SW-7 - Software sette (kind: task)' "$home/data/backlog.md" 'SW task not created without repo'
  assert_grep '- [x] GOP-9 - Epic chiusa' "$home/data/backlog.md" 'closed parent epic not added as done'
  assert_no_grep 'GOP-2 - Mappa nuova' "$home/data/backlog.md" 'linked ticket duplicated'
  assert_no_grep '\] GOP-3 - ' "$home/data/backlog.md" 'key of a multi-key item duplicated'
  assert_no_grep '\] GOP-4 - ' "$home/data/backlog.md" 'key of a multi-key item duplicated'
  assert_no_grep '\] GOP-8 - ' "$home/data/backlog.md" 'key cited by two items duplicated'
  assert_no_grep '\] GOP-10 - ' "$home/data/backlog.md" 'done locally key duplicated as Queued'
  assert_grep '- [x] gop10-fatto - GOP-10: fatto qui' "$home/data/backlog.md" 'done citing item touched'
  assert_grep '- [ ] gop8-a - GOP-8: prima parte' "$home/data/backlog.md" 'citing item touched'
  assert_grep '- [ ] GOP-11 - Esplorare (kind: scout)' "$home/data/backlog.md" 'scout key-id item lost its kind'
  body=$(body_of "$home" gop2-mappa)
  assert_contains "$body" 'Decisione del capitano: farla blu.' 'local notes lost'
  assert_contains "$body" 'jira-sync: GOP-2 · Task · Da completare · aperto · https://example.atlassian.net/browse/GOP-2' 'block header'
  assert_contains "$body" $'parent: GOP-1\n' 'parent line missing'
  assert_contains "$body" '> parent: falso' 'description key line not neutralised'
  assert_contains "$body" '> - si vede' 'acceptance criteria missing'
  assert_contains "$(body_of "$home" gop5-fix)" 'jira-sync: fine GOP-5' 'in-flight item not linked'
  assert_contains "$(body_of "$home" GOP-1)" $'target: 2026-12-20\ncommitment: data di scadenza su Jira' 'target missing'
  assert_contains "$(body_of "$home" GOP-6)" 'parent: GOP-1' 'created task without parent'
  assert_not_contains "$(body_of "$home" GOP-12)" 'parent:' 'child of an unimported parent names a missing item'
  assert_contains "$(body_of "$home" GOP-13)" 'parent: gop10-fatto' 'child not pointed to the single item citing its parent'
  assert_present "$home/data/jira-backlog/backups" 'live apply kept no backup'

  before=$(cat "$home/data/backlog.md")
  out=$(run "$home" apply) || fail "second apply failed: $out"
  assert_contains "$out" 'counts: epics=0 stories=0 tasks=0 merged=0 updated=0 closed=0' 'second apply not idempotent'
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'second apply rewrote the backlog'
  pass 'first import creates, links, keeps notes, and a rerun changes nothing'
}

test_changes_close_and_report_without_touching_local_state() {
  local home out
  home=$(make_home change)
  first_export "$home"
  run "$home" apply >/dev/null || fail 'first apply failed'
  export_dir "$home" 20261209-010000 \
    "$(issue GOP-1 Epic indeterminate 'Epic mappe rinominata' '' 2026-12-24)" \
    "$(issue GOP-2 Task 'done' 'Mappa nuova' GOP-1)" \
    "$(issue GOP-5 Task 'done' 'In corso' GOP-1)" \
    "$(issue GOP-6 Task 'done' 'Sesto' GOP-1)" \
    "$(issue GOP-11 Task new 'Esplorare')" \
    "$(issue SW-7 Task new 'Software sette' GOP-9)" \
    "$(issue GOP-9 Epic 'done' 'Epic chiusa')"
  out=$(run "$home" apply) || fail "apply failed: $out"
  assert_grep '- [ ] GOP-1 - Epic mappe rinominata' "$home/data/backlog.md" 'key item title not updated'
  assert_contains "$(body_of "$home" GOP-1)" 'target: 2026-12-24' 'target not updated'
  assert_grep '- [x] GOP-6 - Sesto' "$home/data/backlog.md" 'closed ticket not closed'
  assert_grep '- [x] gop2-mappa' "$home/data/backlog.md" 'closed linked queued item not closed'
  assert_grep '- [ ] gop5-fix' "$home/data/backlog.md" 'in-flight item was closed'
  assert_contains "$out" 'attention gop5-fix: GOP-5 chiuso su Jira ma in corso qui' 'in-flight closure not reported'
  assert_contains "$(body_of "$home" gop5-fix)" 'Note locale in corso.' 'in-flight notes lost'
  assert_contains "$(cat "$home/data/jira-backlog/state.json")" 'da guardare: gop5-fix' 'summary lacks attention'

  tasks-axi 'done' SW-7 --no-prune --file "$home/data/backlog.md" >/dev/null || fail 'local close failed'
  export_dir "$home" 20261210-010000 \
    "$(issue GOP-1 Epic indeterminate 'Epic mappe rinominata' '' 2026-12-24)" \
    "$(issue GOP-5 Task 'done' 'In corso' GOP-1)" \
    "$(issue GOP-6 Task new 'Sesto' GOP-1)" \
    "$(issue GOP-11 Task new 'Esplorare')" \
    "$(issue SW-7 Task new 'Software sette' GOP-9)" \
    "$(issue GOP-9 Epic 'done' 'Epic chiusa')"
  out=$(run "$home" apply) || fail "apply failed: $out"
  assert_grep '- [ ] GOP-6 - Sesto' "$home/data/backlog.md" 'reopened ticket not reopened'
  assert_grep '- [x] SW-7 - Software sette' "$home/data/backlog.md" 'item shipped locally reopened while open on Jira'
  assert_contains "$out" 'attention SW-7: SW-7 chiuso qui, ancora aperto su Jira' 'local close not reported'
  assert_not_contains "$(cat "$home/data/jira-backlog/state.json")" 'da guardare: gop5-fix' 'attention repeated'
  out=$(run "$home" apply) || fail "apply failed: $out"
  assert_grep '- [x] SW-7 - Software sette' "$home/data/backlog.md" 'item shipped locally reopened on a later run'
  pass 'Jira changes update, close, reopen only what Jira reopened, and report busy local items'
}

test_dashboard_edits_survive_and_unedited_fields_follow_jira() {
  local home out body file
  home=$(make_home dashboard)
  first_export "$home"
  run "$home" apply >/dev/null || fail 'first apply failed'

  # Edits from the dashboard: labels on GOP-6 (its parent line moves out unchanged),
  # target on GOP-1, the quoted Jira text of gop2-mappa, titles, and a priority.
  dashboard_edit "$home" GOP-6 'parent: GOP-1' 'labels: web, urgente'
  dashboard_edit "$home" GOP-1 'target: 2026-12-31' 'commitment: promessa a Sologas' 'labels: web'
  file="$TMP_ROOT/gop2.md"
  body_of "$home" gop2-mappa | sed 's/^> Fare la mappa\.$/> Fare la mappa blu./' > "$file"
  tasks-axi update gop2-mappa --body-file "$file" --file "$home/data/backlog.md" >/dev/null \
    || fail 'text edit failed'
  tasks-axi update GOP-11 --title 'Esplorazione rivista' --file "$home/data/backlog.md" >/dev/null \
    || fail 'title edit failed'
  tasks-axi update GOP-6 --priority 1 --file "$home/data/backlog.md" >/dev/null \
    || fail 'priority edit failed'

  export_dir "$home" 20261209-010000 \
    "$(issue GOP-1 Epic indeterminate 'Epic mappe rinominata' '' 2026-12-24)" \
    "$(issue GOP-2 Task new 'Mappa nuova' GOP-1 '' 'Fare la mappa verde.' '["web", "mappe"]')" \
    "$(issue GOP-5 Task new 'In corso' GOP-1)" \
    "$(issue GOP-6 Task new 'Sesto' GOP-14 '' '' '["api"]')" \
    "$(issue GOP-11 Task new 'Esplorare di più')" \
    "$(issue GOP-14 Epic new 'Epic nuova')" \
    "$(issue SW-7 Task new 'Software sette' GOP-9)" \
    "$(issue GOP-9 Epic 'done' 'Epic chiusa')"
  out=$(run "$home" apply) || fail "apply failed: $out"
  assert_contains "$out" 'kept GOP-6 (GOP-6): labels edited here' 'kept labels not reported'
  assert_contains "$out" 'kept GOP-1 (GOP-1): commitment,target edited here' 'edited target and commitment not reported'
  assert_equals 'web, urgente' "$(effective "$home" GOP-6 labels)" 'dashboard labels reverted'
  assert_equals 'GOP-14' "$(effective "$home" GOP-6 parent)" 'unedited parent did not follow Jira'
  assert_grep '- [ ] GOP-6 - Sesto (repo: GOPlanner) (kind: task) (priority: 1)' "$home/data/backlog.md" 'dashboard priority lost'
  assert_equals '2026-12-31' "$(effective "$home" GOP-1 target)" 'dashboard target reverted'
  assert_equals 'promessa a Sologas' "$(effective "$home" GOP-1 commitment)" 'dashboard commitment reverted'
  assert_grep '- [ ] GOP-1 - Epic mappe rinominata' "$home/data/backlog.md" 'unedited title did not follow Jira'
  assert_grep '- [ ] GOP-11 - Esplorazione rivista' "$home/data/backlog.md" 'dashboard title reverted'
  body=$(body_of "$home" gop2-mappa)
  assert_contains "$body" '> Fare la mappa blu.' 'dashboard text edit reverted'
  assert_not_contains "$body" 'verde' 'Jira text replaced the edited text'
  assert_equals 'web, mappe' "$(effective "$home" gop2-mappa labels)" 'unedited labels did not follow Jira'
  assert_contains "$body" 'jira-sync: fine GOP-2' 'block lost'
  assert_grep '- [ ] GOP-14 - Epic nuova (repo: GOPlanner) (kind: epic)' "$home/data/backlog.md" 'new ticket not imported'

  file=$(cat "$home/data/backlog.md")
  out=$(run "$home" apply) || fail "rerun failed: $out"
  assert_contains "$out" 'updated=0' 'rerun after keeping edits not idempotent'
  assert_equals "$file" "$(cat "$home/data/backlog.md")" 'rerun rewrote the backlog'

  # A home synced before the record existed: the block stands for what was written.
  rm "$home/data/jira-backlog/synced.json"
  dashboard_edit "$home" GOP-14 'labels: web, roadmap'
  out=$(run "$home" apply) || fail "apply without a record failed: $out"
  assert_equals 'web, roadmap' "$(effective "$home" GOP-14 labels)" 'edit made before the record reverted'
  assert_equals 'web, urgente' "$(effective "$home" GOP-6 labels)" 'kept labels lost without a record'

  printf '{' > "$home/data/jira-backlog/synced.json"
  out=$(run "$home" apply 2>&1) && fail 'an unreadable record was accepted'
  assert_contains "$out" 'synced.json is unreadable' 'unreadable record not named'
  pass 'dashboard edits survive the sync, unedited fields follow Jira, new tickets arrive'
}

test_commitment_alone_survives_and_moved_lines_follow_jira() {
  local home out file
  home=$(make_home moved)
  first_export "$home"
  run "$home" apply >/dev/null || fail 'first apply failed'

  # The dashboard saves GOP-1 with only the commitment changed and GOP-6 with
  # nothing changed: both move their key lines out of the block as they were.
  dashboard_edit "$home" GOP-1 'target: 2026-12-20' 'commitment: promessa al cliente' 'labels: web'
  dashboard_edit "$home" GOP-6 'parent: GOP-1' 'labels: web'
  first_export "$home"
  mv "$home/data/jira-backlog/exports/20261208-010000" "$home/data/jira-backlog/exports/20261209-010000"
  out=$(run "$home" apply) || fail "apply failed: $out"
  assert_contains "$out" 'kept GOP-1 (GOP-1): commitment edited here' 'edited commitment not reported'
  assert_not_contains "$out" 'kept GOP-6' 'lines moved out unchanged counted as edited'
  assert_equals 'promessa al cliente' "$(effective "$home" GOP-1 commitment)" 'dashboard commitment reverted'
  assert_equals '2026-12-20' "$(effective "$home" GOP-1 target)" 'unedited target lost'
  assert_equals '1' "$(body_of "$home" GOP-6 | grep -c '^parent:')" 'moved-out parent line left as a duplicate'
  assert_equals '1' "$(body_of "$home" GOP-1 | grep -c '^target:')" 'moved-out target line left as a duplicate'

  # Jira then clears the parent and the due date: the moved lines follow it.
  export_dir "$home" 20261210-010000 \
    "$(issue GOP-1 Epic indeterminate 'Epic mappe')" \
    "$(issue GOP-6 Task new 'Sesto')"
  out=$(run "$home" apply) || fail "apply failed: $out"
  assert_equals '' "$(effective "$home" GOP-6 parent)" 'parent cleared on Jira still set'
  assert_equals '' "$(effective "$home" GOP-1 target)" 'target cleared on Jira still set'
  assert_equals 'promessa al cliente' "$(effective "$home" GOP-1 commitment)" 'edited commitment lost'
  file=$(cat "$home/data/backlog.md")
  export_dir "$home" 20261211-010000 \
    "$(issue GOP-1 Epic indeterminate 'Epic mappe')" \
    "$(issue GOP-6 Task new 'Sesto')"
  out=$(run "$home" apply) || fail "rerun failed: $out"
  assert_not_contains "$out" 'kept GOP-6' 'a parent Jira cleared pinned as edited here'
  assert_contains "$out" 'kept GOP-1 (GOP-1): commitment edited here' 'only the commitment is edited here'
  assert_equals "$file" "$(cat "$home/data/backlog.md")" 'rerun rewrote the backlog'
  pass 'a commitment edited alone survives and lines a save moved out unchanged follow Jira'
}

test_first_run_without_record_keeps_every_field_that_differs() {
  local home out file
  home=$(make_home norecord)
  first_export "$home"
  run "$home" apply >/dev/null || fail 'first apply failed'

  # Before any record: the labels of GOP-6 are edited inside the block, and a
  # dashboard save of GOP-1 moves its target out of the block unchanged.
  file="$TMP_ROOT/gop6-norecord.md"
  body_of "$home" GOP-6 | sed 's/^labels: web$/labels: web, urgente/' > "$file"
  tasks-axi update GOP-6 --body-file "$file" --file "$home/data/backlog.md" >/dev/null \
    || fail 'labels edit inside the block failed'
  dashboard_edit "$home" GOP-1 'target: 2026-12-20' 'commitment: data di scadenza su Jira' 'labels: web'
  rm "$home/data/jira-backlog/synced.json"

  # Jira moves the due date of GOP-1; nothing else changes on Jira.
  first_export "$home"
  mv "$home/data/jira-backlog/exports/20261208-010000" "$home/data/jira-backlog/exports/20261209-010000"
  sed -i 's/"2026-12-20"/"2027-01-05"/' "$home/data/jira-backlog/exports/20261209-010000/page-1.json"
  out=$(run "$home" apply) || fail "apply without a record failed: $out"
  assert_contains "$out" 'kept GOP-6 (GOP-6): labels edited here' 'edit inside the block not listed'
  assert_equals 'web, urgente' "$(effective "$home" GOP-6 labels)" 'edit inside the block reverted'
  assert_contains "$out" 'kept GOP-1 (GOP-1): target edited here' 'moved-out target not listed'
  assert_equals '2026-12-20' "$(effective "$home" GOP-1 target)" 'moved-out target not kept'
  assert_not_contains "$out" 'kept GOP-3' 'a field equal to Jira listed as kept'
  [ -f "$home/data/jira-backlog/synced.json" ] || fail 'record not written'

  # From the next run the record applies: still kept, and followed again once Jira matches.
  out=$(run "$home" plan) || fail "plan failed: $out"
  assert_contains "$out" 'kept GOP-6 (GOP-6): labels edited here' 'kept labels lost on the next run'
  export_dir "$home" 20261210-010000 \
    "$(issue GOP-1 Epic indeterminate 'Epic mappe' '' 2026-12-20)" \
    "$(issue GOP-6 Task new 'Sesto' GOP-1 '' '' '["web", "urgente"]')"
  run "$home" apply >/dev/null || fail 'apply with Jira matching failed'
  export_dir "$home" 20261211-010000 \
    "$(issue GOP-1 Epic indeterminate 'Epic mappe' '' 2027-02-01)" \
    "$(issue GOP-6 Task new 'Sesto' GOP-1 '' '' '["api"]')"
  out=$(run "$home" apply) || fail "apply after Jira matched failed: $out"
  assert_not_contains "$out" 'kept' 'a field Jira caught up with stayed pinned'
  assert_equals '2027-02-01' "$(effective "$home" GOP-1 target)" 'target did not follow Jira again'
  assert_equals 'api' "$(effective "$home" GOP-6 labels)" 'labels did not follow Jira again'
  pass 'with no record, every field that differs from Jira is kept and listed once'
}

test_config_and_export_window() {
  local home out
  home=$(make_home config)
  out=$(run "$home" export-spec) || fail "export-spec failed: $out"
  assert_contains "$out" "resolutiondate >= \"$(date -d '30 days ago' +%F)\"" 'first window not 30 days'
  mkdir -p "$home/data/jira-backlog"
  printf '{"applied_at": %s}\n' "$(date -d '10 days ago' +%s)" > "$home/data/jira-backlog/state.json"
  out=$(run "$home" export-spec) || fail "export-spec failed: $out"
  assert_contains "$out" "resolutiondate >= \"$(date -d '13 days ago' +%F)\"" 'window does not reach 3 days before the last apply'
  printf '{"applied_at": %s}\n' "$(date -d '100 days ago' +%s)" > "$home/data/jira-backlog/state.json"
  out=$(run "$home" export-spec) || fail "export-spec failed: $out"
  assert_contains "$out" "resolutiondate >= \"$(date -d '30 days ago' +%F)\"" 'window not capped at 30 days'

  rm "$home/data/jira-backlog/state.json"
  printf '%s\n' '{"projects": ["GOP"], "site": "https://example.atlassian.net", "hour": "02:00"}' \
    > "$home/config/jira-backlog.json"
  out=$(run "$home" check 2>&1) || fail "check failed on a bad hour: $out"
  assert_contains "$out" 'jira-backlog: configurazione illeggibile' 'bad hour not reported'
  assert_not_contains "$out" 'Traceback' 'bad hour crashed check'
  printf '%s\n' '{"projects": "GOP", "site": "https://example.atlassian.net"}' > "$home/config/jira-backlog.json"
  out=$(run "$home" export-spec 2>&1) && fail 'a string projects was accepted'
  assert_contains "$out" 'projects must list Jira project keys' 'string projects not refused'
  printf '%s\n' '{"projects": ["GOP"], "site": "https://example.atlassian.net", "repo_of": ["GOPlanner"]}' \
    > "$home/config/jira-backlog.json"
  out=$(run "$home" export-spec 2>&1) && fail 'a list repo_of was accepted'
  assert_contains "$out" 'repo_of must map project keys' 'list repo_of not refused'
  pass 'the export window spans missed nights and a malformed config is refused in one line'
}

test_bad_exports_and_failed_writes_write_nothing() {
  local home before out dir fake
  home=$(make_home refuse)
  before=$(cat "$home/data/backlog.md")
  dir="$home/data/jira-backlog/exports/20261208-010000"
  mkdir -p "$dir"
  issue GOP-4 Task new 'Quarto' | jq -s '{issues: {nodes: .}}' > "$dir/page-1.json"
  printf '{"total": 2}\n' > "$dir/manifest.json"
  out=$(run "$home" apply 2>&1) && fail 'incomplete export applied'
  assert_contains "$out" 'is incomplete: 1 distinct issues' 'incomplete export not named'
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'incomplete export wrote'

  first_export "$home"
  fake="$TMP_ROOT/fake-tasks-axi"
  # shellcheck disable=SC2016 # the stand-in's own text, expanded when it runs
  printf '#!/usr/bin/env bash\ncase "$1" in update) echo "boom" >&2; exit 1;; esac\nexec tasks-axi "$@"\n' > "$fake"
  chmod +x "$fake"
  out=$(FM_JIRA_BACKLOG_TASKS_AXI="$fake" run "$home" apply 2>&1) && fail 'failing tasks-axi applied'
  assert_contains "$out" 'failed: boom' 'tasks-axi failure not named'
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'a failed run half-wrote the backlog'

  # shellcheck disable=SC2016 # the stand-in's own text, expanded when it runs
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "- [ ] intruso - scritto durante (since 2026-12-01)" >> "%s"\nexec tasks-axi "$@"\n' \
    "$home/data/backlog.md" > "$fake"
  out=$(FM_JIRA_BACKLOG_TASKS_AXI="$fake" run "$home" apply 2>&1) && fail 'concurrent change overwritten'
  assert_contains "$out" 'the backlog changed twice' 'concurrent change not refused'
  assert_no_grep 'Epic mappe' "$home/data/backlog.md" 'a refused run replaced the backlog'
  pass 'an incomplete export, a tasks-axi failure, or a concurrent edit writes nothing'
}

wait_idle() {  # <home>
  for _ in $(seq 1 100); do
    jq -e '.running == null' "$1/data/jira-backlog/state.json" >/dev/null 2>&1 && return 0
    sleep 0.2
  done
  fail 'background apply never finished'
}

test_check_asks_daily_applies_in_background_and_reports() {
  local home out
  home=$(make_home check)
  out=$(run "$home" check)
  assert_contains "$out" 'jira-backlog: allineamento notturno dovuto' 'export not asked'
  assert_equals '' "$(run "$home" check)" 'export asked twice the same day'
  first_export "$home"
  assert_equals '' "$(run "$home" check)" 'launching the apply printed something'
  wait_idle "$home"
  out=$(run "$home" check)
  assert_contains "$out" 'jira-backlog: 6 nuovi, 2 collegati, 1 aggiornati, 1 chiusi' 'summary line'
  assert_equals '' "$(run "$home" check)" 'summary repeated'

  export_dir "$home" 20261209-010000 "$(issue GOP-4 Task new 'Quarto')"
  printf '{"total": 3}\n' > "$home/data/jira-backlog/exports/20261209-010000/manifest.json"
  run "$home" check >/dev/null
  wait_idle "$home"
  out=$(run "$home" check)
  assert_contains "$out" 'jira-backlog: allineamento fallito, backlog non toccato' 'failure silent'
  assert_equals '' "$(run "$home" check)" 'failure repeated within a day'

  rm "$home/config/jira-backlog.json"
  assert_equals '' "$(run "$home" check)" 'a home without the config printed something'
  pass 'check asks once a day, applies new exports in the background, and reports once'
}

if command -v tasks-axi >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  test_first_import_creates_links_and_is_idempotent
  test_changes_close_and_report_without_touching_local_state
  test_bad_exports_and_failed_writes_write_nothing
  test_dashboard_edits_survive_and_unedited_fields_follow_jira
  test_commitment_alone_survives_and_moved_lines_follow_jira
  test_first_run_without_record_keeps_every_field_that_differs
  test_config_and_export_window
  test_check_asks_daily_applies_in_background_and_reports
else
  echo "skip: tasks-axi or jq not found; Jira backlog sync cases not run"
fi
