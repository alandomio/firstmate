#!/usr/bin/env bash
# Tests for the register of the captain's question codes (bin/fm-question-code.sh):
# codes are assigned in order, never reused, and one open question keeps its code.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

QC="$ROOT/bin/fm-question-code.sh"
TMP_ROOT=$(fm_test_tmproot fm-question-code)

qc() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" FM_DATA_OVERRIDE='' "$QC" "$@"
}

test_assign_numbers_in_order_and_keeps_open_codes() {
  local home="$TMP_ROOT/assign" code
  mkdir -p "$home"
  code=$(qc "$home" assign --task merge-87 --project firstmate --title "Unire la PR?") || fail "assign failed"
  assert_equals Q1 "$code" "the first code of an empty register"
  code=$(qc "$home" assign --task crew --key pick-db --title "Quale database?")
  assert_equals Q2 "$code" "the next code follows the last one"
  code=$(qc "$home" assign --task merge-87 --title "Unire la PR, di nuovo?")
  assert_equals Q1 "$code" "an open question keeps its code"
  assert_equals Q2 "$(qc "$home" lookup --task crew --key pick-db)" "lookup finds the open code by task and key"
  assert_equals "" "$(qc "$home" lookup --task crew)" "a hold and a keyed decision of one task are different questions"
  pass "assign numbers in order and keeps an open question's code"
}

test_record_close_and_never_reuse() {
  local home="$TMP_ROOT/record" code out rc
  mkdir -p "$home"
  qc "$home" record Q155 --task macchinista --title "Proseguo stanotte?" --closed >/dev/null || fail "record failed"
  qc "$home" record Q156 --task gea-redis --key mr-116 --title "Rilascio Redis" >/dev/null || fail "record failed"
  out=$(qc "$home" record Q156 --task other --title x 2>&1)
  rc=$?
  expect_code 1 "$rc" "recording a used code"
  assert_contains "$out" "never reused" "the refusal says why"
  code=$(qc "$home" assign --task next --title "Prossima")
  assert_equals Q157 "$code" "the next code follows the highest recorded one"
  qc "$home" close Q156 || fail "close failed"
  assert_equals "" "$(qc "$home" lookup --task gea-redis --key mr-116)" "a closed code is no longer open"
  code=$(qc "$home" assign --task gea-redis --key mr-116 --title "Rilascio Redis, di nuovo")
  assert_equals Q158 "$code" "a question asked again after closing gets a new code"
  assert_equals 2 "$(qc "$home" list --open | tail -n +2 | wc -l | tr -d ' ')" "list --open shows only open rows"
  pass "record and close keep every code unique"
}

test_values_stay_one_row() {
  local home="$TMP_ROOT/clean" rows
  mkdir -p "$home"
  qc "$home" assign --task t --title $'due\nrighe\tcon tab' >/dev/null
  rows=$(wc -l < "$home/data/question-codes.tsv" | tr -d ' ')
  assert_equals 2 "$rows" "header plus one row"
  assert_grep $'Q1\tt\t\t\tdue righe con tab\t' "$home/data/question-codes.tsv" "line breaks and tabs become spaces"
  pass "a value with line breaks or tabs stays one row"
}

test_usage_errors() {
  local home="$TMP_ROOT/usage" rc
  mkdir -p "$home"
  qc "$home" assign --title x >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "assign without --task"
  qc "$home" close 12 >/dev/null 2>&1
  rc=$?
  expect_code 2 "$rc" "a code that is not Qn"
  qc "$home" close Q9 >/dev/null 2>&1
  rc=$?
  expect_code 1 "$rc" "closing an unknown code"
  pass "usage errors and unknown codes are refused"
}

test_assign_numbers_in_order_and_keeps_open_codes
test_record_close_and_never_reuse
test_values_stay_one_row
test_usage_errors
