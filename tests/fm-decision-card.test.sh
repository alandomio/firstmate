#!/usr/bin/env bash
# Tests for the strict decision card (docs/decision-card.md): the validator in
# bin/fm-decision-card.sh, and bin/fm-captain-hold.sh refusing a hold without a
# valid card and storing the card it accepts.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CARD="$ROOT/bin/fm-decision-card.sh"
TMP_ROOT=$(fm_test_tmproot fm-decision-card)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

valid_card() {  # <path>
  cat > "$1" <<'JSON'
{
  "format": "fm-decision-card/v1",
  "code": "Q7",
  "project": "demo",
  "question": "Should the nightly job run in production?",
  "context": "The code is merged but off.\nIf nobody decides it stays off.",
  "options": [
    {"id": "A", "label": "Every night", "text": "run it every night and publish", "consequence": "learns alone, may learn mistakes"},
    {"id": "B", "label": "Collect only", "text": "run it and wait for approval", "consequence": "no risk, costs review time"},
    {"id": "C", "label": "Leave it off", "text": "keep it off", "consequence": "fixes stay manual"}
  ],
  "recommended": "B",
  "reason": "the volume is small and answers are still unproven",
  "links": ["https://example.test/mr/707"],
  "urgent": false
}
JSON
}

italian_card() {  # <path>
  cat > "$1" <<'JSON'
{"format":"fm-decision-card/v1","project":"demo","question":"Unire la MR 817 con la coda dedicata?","context":"c","options":[{"id":"A","label":"Unire","text":"unire la merge request","consequence":"la coda parte con un solo worker"},{"id":"B","label":"Aspettare","text":"tenere la MR aperta","consequence":"il deploy resta fermo"}],"recommended":"A","reason":"la pipeline è verde","links":["https://example.test/mr/817"],"urgent":false}
JSON
}

test_valid_card_passes_and_renders() {
  local card="$TMP_ROOT/ok.json" out
  valid_card "$card"
  italian_card "$TMP_ROOT/it.json"
  "$CARD" validate "$card" || fail "a valid card was refused"
  out=$("$CARD" text "$card") || fail "text refused a valid card"
  case "$out" in
    *"Should the nightly job run in production?"*"Options:"*"B · Collect only: run it and wait for approval Consequence: no risk, costs review time"*"Recommendation: B, the volume is small"*"Links: https://example.test/mr/707"*) ;;
    *) fail "text rendering lost a field: $out" ;;
  esac
  out=$("$CARD" text --language italian "$TMP_ROOT/it.json") || fail "text refused an Italian card"
  case "$out" in
    *"Opzioni:"*"A · Unire: unire la merge request Conseguenza: la coda parte"*"Raccomandazione: A, la pipeline"*"Link: https://example.test/mr/817"*) ;;
    *) fail "Italian text rendering did not use Italian labels: $out" ;;
  esac
  out=$("$CARD" text --language German "$TMP_ROOT/it.json") || fail "text refused a card for another language"
  case "$out" in *"Options:"*"Consequence:"*"Recommendation:"*) ;;
    *) fail "another language did not fall back to English labels: $out" ;; esac
  out=$("$CARD" compact "$card") || fail "compact refused a valid card"
  [ "$(printf '%s\n' "$out" | wc -l)" -eq 1 ] || fail "compact is not one line"
  pass "a valid card validates and renders every field"
}

test_invalid_cards_name_every_problem() {
  local out rc=0
  out=$(printf '%s' '{"format":"x","question":"two\nlines","options":[{"id":"B","label":"","text":"t","consequence":"c"}],"recommended":"Z","links":["ftp://x"],"urgent":"no","free":"text"}' \
    | "$CARD" validate - 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "an invalid card exited $rc"
  for want in "free: unknown field" "project: missing" "context: missing" "reason: missing" \
    'format: must be "fm-decision-card/v1"' "question: must be one line" "urgent: must be true or false" \
    "links[0]: must be an http(s) URL" "options: must hold 2 to 4 options" "recommended: must be the id" \
    '"format": "fm-decision-card/v1"'; do
    case "$out" in *"$want"*) ;; *) fail "missing problem '$want' in: $out" ;; esac
  done
  out=$(printf '%s' '{"format":"fm-decision-card/v1","project":"p","question":"q","context":"c","options":[{"id":"A","label":"a","text":"t","consequence":"c"},{"id":"C","label":"b","text":"t","consequence":"c","note":"x"}],"recommended":"A","reason":"r","links":[],"urgent":true}' \
    | "$CARD" validate - 2>&1) && fail "an option out of order was accepted"
  case "$out" in *"options[1].id: must be B"*"options[1].note: unknown field"*|*"options[1].note: unknown field"*"options[1].id: must be B"*) ;;
    *) fail "option problems not named: $out" ;; esac
  printf 'not json' | "$CARD" validate - 2>/dev/null && fail "text that is not JSON was accepted"
  for input in '' '   ' '{"format":"fm-decision-card/v1"} {"format":"fm-decision-card/v1"}'; do
    out=$(printf '%s' "$input" | "$CARD" validate - 2>&1) && fail "input '$input' was accepted as one card"
    case "$out" in *"card: must be exactly one JSON object"*'"format": "fm-decision-card/v1"'*) ;;
      *) fail "input '$input' was not refused as one card: $out" ;; esac
  done
  valid_card "$TMP_ROOT/twice.json"
  valid_card "$TMP_ROOT/one.json"
  cat "$TMP_ROOT/one.json" >> "$TMP_ROOT/twice.json"
  "$CARD" compact "$TMP_ROOT/twice.json" >/dev/null 2>&1 && fail "compact accepted two concatenated valid cards"
  pass "an invalid card is refused with every problem and the template"
}

test_language_refuses_english_text() {
  local card="$TMP_ROOT/lang.json" cfg="$TMP_ROOT/lang-config" out
  cat > "$card" <<'JSON'
{"format":"fm-decision-card/v1","project":"demo","question":"Should the nightly job run in production?","context":"c","options":[{"id":"A","label":"Every night","text":"run it every night and publish what it learns","consequence":"it may learn the wrong answers"},{"id":"B","label":"Leave it off","text":"keep it off until the review is done","consequence":"fixes stay manual"}],"recommended":"B","reason":"the volume is small and its answers are still unproven","links":[],"urgent":false}
JSON
  "$CARD" validate "$card" || fail "a card without a language setting was refused"
  "$CARD" validate --language English "$card" || fail "an English card was refused for English"
  out=$("$CARD" validate --language Italian "$card" 2>&1) && fail "an English card passed for Italian"
  case "$out" in *"language: the question, options and reason must be written in Italian, not English"*) ;;
    *) fail "the language problem was not named: $out" ;; esac
  "$CARD" validate --language Italian - <<'JSON' || fail "an Italian card with English technical words was refused"
{"format":"fm-decision-card/v1","project":"demo","question":"Unire la MR 817 con la coda AI dedicata e un solo worker?","context":"c","options":[{"id":"A","label":"Unire","text":"unire la merge request e fare il deploy su dev","consequence":"la coda parte con un solo worker"},{"id":"B","label":"Aspettare","text":"tenere la MR aperta fino alla prova del capitano","consequence":"il deploy resta fermo"}],"recommended":"A","reason":"la pipeline è verde e il rischio è basso","links":[],"urgent":false}
JSON
  mkdir -p "$cfg"
  [ -z "$("$CARD" language "$cfg")" ] || fail "an absent language file printed a language"
  printf '  Italian \n\n' > "$cfg/decision-card-language"
  [ "$("$CARD" language "$cfg")" = Italian ] || fail "the language file was not read"
  printf 'Italian\nEnglish\n' > "$cfg/decision-card-language"
  "$CARD" language "$cfg" >/dev/null 2>&1 && fail "a two-language file was accepted"
  pass "a configured language refuses clearly English captain-facing text"
}

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

hold() {  # <home> <args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" hold "$@"
}

body_of() {  # <home> <id>
  (cd "$1" && tasks-axi show "$2" --full) | jq -Rr 'select(startswith("  body: ")) | sub("^  body: "; "") | fromjson'
}

reason_of() {  # <home> <id>
  (cd "$1" && tasks-axi show "$2" --full) \
    | jq -Rr 'select(startswith("  hold_reason: ")) | sub("^  hold_reason: "; "") | (fromjson? // .)
      | if startswith("fm-hold-v1:") then sub("^fm-hold-v1:"; "") | @base64d else . end'
}

test_hold_requires_and_stores_a_card() {
  [ -n "$TASKS_AXI_BIN" ] || { echo "skip: tasks-axi not found"; return 0; }
  local home out card="$TMP_ROOT/hold.json"
  home=$(make_home hold)
  valid_card "$card"
  out=$(hold "$home" call --title "Nightly job" --reason "free text only" --repo demo 2>&1) \
    && fail "a hold without a card was accepted: $out"
  case "$out" in *"needs a strict decision card"*'"format": "fm-decision-card/v1"'*) ;;
    *) fail "the refusal did not print the template: $out" ;; esac
  (cd "$home" && tasks-axi show call >/dev/null 2>&1) && fail "a hold refused for its missing card created the task"
  out=$(hold "$home" call --title "Nightly job" --card "$card" --reason "" 2>&1) \
    && fail "a hold with an explicit empty reason was accepted: $out"
  (cd "$home" && tasks-axi show call >/dev/null 2>&1) && fail "a hold refused for its empty reason created the task"
  printf '{"format":"fm-decision-card/v1"}' > "$TMP_ROOT/bad.json"
  hold "$home" call --title "Nightly job" --card "$TMP_ROOT/bad.json" >/dev/null 2>&1 \
    && fail "a hold with an invalid card was accepted"
  hold "$home" call --title "Nightly job" --card "$card" --repo demo >/dev/null 2>&1 \
    || fail "a hold with a valid card was refused"
  out=$(body_of "$home" call)
  case "$out" in *'Decision card: {"format":"fm-decision-card/v1","code":"Q7"'*) ;;
    *) fail "the card was not stored in the body: $out" ;; esac
  out=$(reason_of "$home" call)
  case "$out" in "Should the nightly job run in production?"*"Options:"*"Collect only"*) ;; *) fail "the reason is not the card's text: $out" ;; esac
  printf 'Italian\n' > "$home/config/decision-card-language"
  italian_card "$TMP_ROOT/it-hold.json"
  hold "$home" unire --title "Unire" --card "$TMP_ROOT/it-hold.json" --repo demo >/dev/null 2>&1 \
    || fail "a hold with an Italian card was refused in an Italian home"
  out=$(reason_of "$home" unire)
  case "$out" in "Unire la MR 817"*"Opzioni:"*"Raccomandazione: A"*) ;; *) fail "the reason does not follow the home's language: $out" ;; esac
  # A card accepted before the home set its language still re-holds; only the labels follow the language.
  hold "$home" call --until 2099-02-01 >/dev/null 2>&1 \
    || fail "re-holding an English card after the home set Italian was refused"
  out=$(reason_of "$home" call)
  case "$out" in "Should the nightly job run in production?"*"Opzioni:"*"Collect only"*) ;;
    *) fail "the re-held reason did not keep the card with the home's labels: $out" ;; esac
  rm -f "$home/config/decision-card-language"
  # A still-held task may be re-held without the card: it keeps the stored one.
  hold "$home" call --until 2099-01-01 >/dev/null 2>&1 || fail "re-holding a carded hold without --card was refused"
  out=$(body_of "$home" call)
  [ "$(printf '%s\n' "$out" | grep -c '^Decision card: ')" -eq 1 ] || fail "re-hold duplicated the card: $out"
  # The home's card language applies to every hold.
  printf 'Italian\n' > "$home/config/decision-card-language"
  out=$(hold "$home" english --title "English call" --card "$TMP_ROOT/lang.json" 2>&1) \
    && fail "a hold with an English card was accepted in an Italian home: $out"
  case "$out" in *"must be written in Italian"*) ;; *) fail "the hold did not name the language problem: $out" ;; esac
  rm -f "$home/config/decision-card-language"
  # A hold recorded before cards existed is still deferred without a card and keeps its reason.
  (cd "$home" && BD_DUE_REQUIRED=false tasks-axi add legacy "Legacy call" --kind captain --repo demo >/dev/null \
    && tasks-axi hold legacy --reason "pick A or B" --kind captain >/dev/null) || fail "could not set up a legacy hold"
  hold "$home" legacy --until 2099-03-01 >/dev/null 2>&1 || fail "deferring a legacy hold without a card was refused"
  [ "$(reason_of "$home" legacy)" = "pick A or B" ] || fail "the legacy deferral lost its reason: $(reason_of "$home" legacy)"
  case "$(body_of "$home" legacy)" in *"Decision card:"*) fail "the legacy deferral grew a card line" ;; esac
  (cd "$home" && tasks-axi show legacy --full) | grep -q '2099-03-01' || fail "the legacy deferral did not record its date"
  hold "$home" legacy --reason "pick A, B or C" >/dev/null 2>&1 || fail "re-holding a legacy hold with a new reason was refused"
  [ "$(reason_of "$home" legacy)" = "pick A, B or C" ] || fail "the legacy re-hold did not take its new reason"
  hold "$home" legacy --until 2099-04-01 >/dev/null 2>&1 || fail "deferring an encoded legacy reason was refused"
  [ "$(reason_of "$home" legacy)" = "pick A, B or C" ] || fail "the deferral did not keep the encoded reason: $(reason_of "$home" legacy)"
  pass "a hold needs a valid card, stores it in the body, and keeps it on re-hold"
}

# A secondmate's deferral of a card-less hold relays the kept reason to its
# parent, never an empty note.
test_legacy_deferral_relays_its_reason() {
  [ -n "$TASKS_AXI_BIN" ] || { echo "skip: tasks-axi not found"; return 0; }
  local parent mate channel
  parent=$(make_home legacy-parent)
  mate=$(make_home legacy-mate)
  printf 'legacy-mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$mate/.fm-secondmate-parent"
  channel="$parent/state/legacy-mate.status"
  (cd "$mate" && BD_DUE_REQUIRED=false tasks-axi add old-call "Old call" --kind captain --repo demo >/dev/null \
    && tasks-axi hold old-call --reason "pick the slow or the fast path" --kind captain >/dev/null) \
    || fail "could not set up a legacy hold in the secondmate"
  hold "$mate" old-call --until 2099-05-01 >/dev/null 2>&1 || fail "the secondmate's legacy deferral was refused"
  grep -q '^needs-decision \[key=captain-hold-old-call-[0-9]*\].*: captain hold old-call: pick the slow or the fast path$' "$channel" \
    || fail "the parent channel did not get the kept reason: $(cat "$channel" 2>/dev/null)"
  if grep -q 'captain hold old-call: *$' "$channel"; then fail "the parent channel got an empty note"; fi
  pass "a legacy deferral relays its kept reason to the parent"
}

test_valid_card_passes_and_renders
test_invalid_cards_name_every_problem
test_language_refuses_english_text
test_hold_requires_and_stores_a_card
test_legacy_deferral_relays_its_reason
