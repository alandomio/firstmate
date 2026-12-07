#!/usr/bin/env bash
# fm-decision-card.sh - check and render the strict decision card (v1).
#
# docs/decision-card.md owns the format: its fields, their limits, and who
# writes and reads a card. This script is the one validator every producer and
# reader shares, so a card that passes here renders the same everywhere.
#
# Usage:
#   fm-decision-card.sh validate [--language <name>] <card.json|->   exit 0 when valid; errors on stderr
#   fm-decision-card.sh compact [--language <name>] <card.json|->    print the valid card as one JSON line
#   fm-decision-card.sh text [--language <name>] <card.json|->       print the valid card as plain text
#   fm-decision-card.sh language <config-dir>    print the home's card language, if set
#   fm-decision-card.sh template                 print an empty card to fill in
#   fm-decision-card.sh --help
#
# Every command except template and language refuses an invalid card with exit
# 1 and one "error: <field>: <problem>" line per problem, followed by the
# template, so a producer sees the whole fix at once. Exit 2 is a usage error.
# --language names the language the captain reads (config/decision-card-language,
# docs/configuration.md); any language other than English refuses a card whose
# captain-facing text (question, option labels, texts and consequences, reason)
# is clearly English. text does not check the language: it renders a card that
# was already accepted, labelling its sections in Italian when the language is
# Italian and in English otherwise. Needs jq.
set -euo pipefail

usage() {
  sed -n '2,24s/^# \{0,1\}//p' "$0"
}

template() {
  cat <<'EOF'
{
  "format": "fm-decision-card/v1",
  "project": "<project the decision is about>",
  "question": "<one sentence: what the captain decides>",
  "context": "<short plain text: why now, and what happens if nobody decides>",
  "options": [
    {"id": "A", "label": "<short name>", "text": "<what this option does>", "consequence": "<what follows if chosen>"},
    {"id": "B", "label": "<short name>", "text": "<what this option does>", "consequence": "<what follows if chosen>"}
  ],
  "recommended": "A",
  "reason": "<one line: why the recommended option>",
  "links": ["https://<PR, ticket or report>"],
  "urgent": false
}
EOF
}

# The rules, as jq: one "<field>: <problem>" string per violation.
# shellcheck disable=SC2016 # jq program, not shell
CHECK='
def str($f; $max; $multi):
  if (.[$f] | type) != "string" then "\($f): must be a string"
  elif (.[$f] | test("^\\s*$")) then "\($f): must not be empty"
  elif (.[$f] | length) > $max then "\($f): longer than \($max) characters"
  elif ($multi | not) and (.[$f] | test("[\\n\\r]")) then "\($f): must be one line"
  else empty end;
if length != 1 then "card: must be exactly one JSON object" else .[0] |
if type != "object" then "card: must be a JSON object" else
  ( (keys - ["format","code","project","question","context","options","recommended","reason","links","urgent"])[]
    | "\(.): unknown field (no free-form fields in a v1 card)" ),
  ( ["format","project","question","context","options","recommended","reason","links","urgent"][] as $k
    | select(has($k) | not) | "\($k): missing" ),
  ( if has("format") and .format != "fm-decision-card/v1" then "format: must be \"fm-decision-card/v1\"" else empty end ),
  ( if has("code") then
      if (.code | type) != "string" or (.code | test("^Q[0-9]+$") | not) then "code: must look like Q12 (firstmate assigns it)" else empty end
    else empty end ),
  ( if has("project") then str("project"; 80; false) else empty end ),
  ( if has("question") then str("question"; 300; false) else empty end ),
  ( if has("context") then str("context"; 1200; true) else empty end ),
  ( if has("reason") then str("reason"; 300; false) else empty end ),
  ( if has("urgent") and (.urgent | type) != "boolean" then "urgent: must be true or false" else empty end ),
  ( if has("links") then
      if (.links | type) != "array" then "links: must be a list of URLs"
      else .links | to_entries[] | select((.value | type) != "string" or (.value | test("^https?://[^\\s]+$") | not))
        | "links[\(.key)]: must be an http(s) URL without spaces" end
    else empty end ),
  ( if has("options") then
      if (.options | type) != "array" then "options: must be a list"
      elif (.options | length) < 2 or (.options | length) > 4 then "options: must hold 2 to 4 options"
      else
        .options | to_entries[] | .key as $i | .value as $o
        | if ($o | type) != "object" then "options[\($i)]: must be an object"
          else
            ( ($o | keys - ["id","label","text","consequence"])[] | "options[\($i)].\(.): unknown field" ),
            ( if $o.id != (["A","B","C","D"][$i]) then "options[\($i)].id: must be \(["A","B","C","D"][$i]) (ids run A, B, C, D in order)" else empty end ),
            ( $o | str("label"; 80; false) | "options[\($i)].\(.)" ),
            ( $o | str("text"; 400; false) | "options[\($i)].\(.)" ),
            ( $o | str("consequence"; 300; false) | "options[\($i)].\(.)" )
          end
      end
    else empty end ),
  ( if $lang != "" and ($lang | ascii_downcase) != "english" then
      [ (.question, .reason, (.options | if type == "array" then .[] | objects | (.label, .text, .consequence) else empty end))
        | strings | ascii_downcase | scan("[a-z]+") ] as $w
      | ([ $w[] | select(IN("the","and","is","are","to","of","with","this","that","these","will","should","would","be","it","its","not","if","we","you","they","from","by","which","what","does","do","can","has","have","was","were","an","into","until","only","then","than","when","without","keep","merge","run","wait")) ] | length) as $en
      | ([ $w[] | select(IN("il","lo","la","le","gli","di","da","del","della","dei","delle","al","alla","con","per","che","non","un","una","uno","si","se","sono","come","ma","questo","questa","nel","nella","ogni","senza","solo","resta","oppure","anche","già")) ] | length) as $it
      | if $en >= 4 and $en > 2 * $it then "language: the question, options and reason must be written in \($lang), not English" else empty end
    else empty end ),
  ( if has("recommended") and has("options") and (.options | type) == "array" then
      .recommended as $r | if ([.options[]? | objects | .id] | index($r)) == null then "recommended: must be the id of one of the options" else empty end
    else empty end )
end
end
'

# shellcheck disable=SC2016 # jq program, not shell
TEXT='
(if ($lang | ascii_downcase) == "italian"
  then {options: "Opzioni:", consequence: "Conseguenza:", recommendation: "Raccomandazione:", links: "Link:"}
  else {options: "Options:", consequence: "Consequence:", recommendation: "Recommendation:", links: "Links:"} end) as $l
| "\(.question)",
(if .context != "" then .context else empty end),
$l.options,
(.options[] | "\(.id) · \(.label): \(.text) \($l.consequence) \(.consequence)"),
"\($l.recommendation) \(.recommended), \(.reason)",
(if (.links | length) > 0 then "\($l.links) \(.links | join(" "))" else empty end)
'

read_card() {  # <path|->; prints the raw text
  local src=${1:-}
  [ -n "$src" ] || { usage >&2; exit 2; }
  if [ "$src" = - ]; then
    cat
  else
    [ -f "$src" ] || { echo "error: card: no such file: $src" >&2; exit 1; }
    cat -- "$src"
  fi
}

check() {  # <raw> <language to check, or empty>; exits 1 with the problems when invalid
  local errors
  if ! errors=$(printf '%s' "$1" | jq -rs --arg lang "$2" "$CHECK" 2>/dev/null); then
    errors="card: not valid JSON"
  fi
  if [ -n "$errors" ]; then
    printf '%s\n' "$errors" | sed 's/^/error: /' >&2
    printf '\nA v1 decision card (docs/decision-card.md):\n' >&2
    template >&2
    exit 1
  fi
}

# config/decision-card-language: one non-blank line naming a language, or absent.
language() {  # <config-dir>
  local cfg=${1:-}/decision-card-language nonblank
  [ -n "${1:-}" ] || { usage >&2; exit 2; }
  [ -e "$cfg" ] || return 0
  nonblank=$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$cfg" | grep -v '^$' || true)
  if [ -z "$nonblank" ] || [ "$(printf '%s\n' "$nonblank" | wc -l)" -gt 1 ]; then
    echo "error: $cfg must hold exactly one non-blank line naming a language" >&2
    exit 1
  fi
  printf '%s\n' "$nonblank"
}

command -v jq >/dev/null 2>&1 || { echo "error: fm-decision-card.sh needs jq on PATH" >&2; exit 1; }
cmd=${1:-}
[ "$#" -eq 0 ] || shift
LANGUAGE=''
if [ "${1:-}" = --language ]; then
  LANGUAGE=${2:-}
  [ -n "$LANGUAGE" ] || { usage >&2; exit 2; }
  shift 2
fi
case "$cmd" in
  validate) raw=$(read_card "${1:-}"); check "$raw" "$LANGUAGE" ;;
  compact) raw=$(read_card "${1:-}"); check "$raw" "$LANGUAGE"; printf '%s' "$raw" | jq -c . ;;
  text) raw=$(read_card "${1:-}"); check "$raw" ''; printf '%s' "$raw" | jq -r --arg lang "$LANGUAGE" "$TEXT" ;;
  language) language "${1:-}" ;;
  template) template ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
