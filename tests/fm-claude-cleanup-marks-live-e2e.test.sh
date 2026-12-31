#!/usr/bin/env bash
# tests/fm-claude-cleanup-marks-live-e2e.test.sh - live guard for the two facts
# about Claude Code that task cleanup rests on (live-harness-optin family):
# it keeps its session scratch under CLAUDE_CODE_TMPDIR, and its Bash tool
# resolves docker to the marking command first on the launch PATH.
# If either stops holding, a closed task silently leaves folders or Docker
# objects behind, so this fails naming the installed version.
#
# Spends one short Haiku turn. Run with FM_CLEANUP_MARKS_LIVE_E2E=1 after a
# Claude Code upgrade, and record the result in
# docs/verification/runtime-backends.md ("Task cleanup marks").
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate opt-in FM_CLEANUP_MARKS_LIVE_E2E claude python3

LAB=$(fm_test_tmproot fm-cleanup-marks-live)
VERSION=$(claude --version 2>/dev/null | head -1)
mkdir -p "$LAB/bin" "$LAB/home/state" "$LAB/home/config" "$LAB/cwd" "$LAB/tmp"
# A stand-in docker, so the guard also runs where Docker is not installed.
printf '#!/bin/sh\necho stand-in-docker\n' > "$LAB/bin/docker"
chmod +x "$LAB/bin/docker"
PATH="$LAB/bin:$PATH" FM_ROOT_OVERRIDE='' FM_STATE_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_HOME="$LAB/home" \
  "$ROOT/bin/fm-task-cleanup.sh" prepare live "$LAB/cwd" || fail "prepare failed"
SHIM="$(cd "$LAB/home/state" && pwd)/live.shims"

ANSWER=$(cd "$LAB/cwd" && env -u CLAUDECODE -u CLAUDE_CODE_CHILD_SESSION -u CLAUDE_CODE_SESSION_ID \
  PATH="$SHIM:$PATH" CLAUDE_CODE_TMPDIR="$LAB/tmp" FM_TASK_LEFTOVERS="$LAB/home/state/live.leftovers" \
  timeout -k 5 150 claude -p --model haiku --dangerously-skip-permissions \
  'Run exactly this in Bash and answer with its raw output only: command -v docker; docker version' </dev/null) \
  || fail "claude ($VERSION) did not complete the turn: $ANSWER"
assert_contains "$ANSWER" "$SHIM/docker" "claude ($VERSION): its shell does not resolve docker to the marking command"
assert_contains "$ANSWER" "stand-in-docker" "claude ($VERSION): the marking command did not reach the real docker"
[ -n "$(find "$LAB/tmp" -mindepth 2 -type d | head -1)" ] \
  || fail "claude ($VERSION): no session scratch appeared under CLAUDE_CODE_TMPDIR"
pass "claude ($VERSION) keeps its scratch in the task folder and marks what docker creates"
