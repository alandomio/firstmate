#!/usr/bin/env bash
# Launcher contract of bin/fm-dashboard.sh. A fake `go` stands in for the build;
# the server's own behavior is covered by `go test` in dashboard/.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LAUNCHER="$ROOT/bin/fm-dashboard.sh"
TMP_ROOT=$(fm_test_tmproot fm-dashboard)

mkdir -p "$TMP_ROOT/fakebin" "$TMP_ROOT/home"
cat >"$TMP_ROOT/fakebin/go" <<'SH'
#!/usr/bin/env bash
# go build -o <out> .  ->  a program that reports how it was started
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@"\n' >"$3"
chmod +x "$3"
SH
chmod +x "$TMP_ROOT/fakebin/go"

test_help_states_the_network_boundary() {
  local out
  out=$("$LAUNCHER" --help) || fail "--help failed"
  assert_contains "$out" "Tailscale IPv4 address only" "--help omits the bind rule"
  pass "--help describes the dashboard"
}

test_passes_root_home_and_arguments() {
  local out
  out=$(PATH="$TMP_ROOT/fakebin:$PATH" FM_HOME="$TMP_ROOT/home" XDG_CACHE_HOME="$TMP_ROOT/cache" \
    "$LAUNCHER" --port 9001) || fail "launcher failed"
  [ "$out" = "$(printf -- '--root\n%s\n--home\n%s\n--port\n9001' "$ROOT" "$TMP_ROOT/home")" ] \
    || fail "unexpected server arguments: $out"
  [ -z "$(ls -A "$TMP_ROOT/home")" ] || fail "the launcher wrote into the home"
  pass "the server gets this checkout, FM_HOME and the arguments"
}

test_refuses_without_go() {
  local out status=0 tool
  mkdir -p "$TMP_ROOT/nogo"
  for tool in bash dirname cksum cut mkdir awk; do
    ln -s "$(command -v "$tool")" "$TMP_ROOT/nogo/$tool"
  done
  out=$(PATH="$TMP_ROOT/nogo" "$LAUNCHER" 2>&1) || status=$?
  [ "$status" -ne 0 ] || fail "started without go"
  assert_contains "$out" "go is not on PATH" "the refusal does not name the missing tool"
  pass "refuses without go"
}

test_help_states_the_network_boundary
test_passes_root_home_and_arguments
test_refuses_without_go
