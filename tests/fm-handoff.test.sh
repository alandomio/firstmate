#!/usr/bin/env bash
# Tests for fm-handoff.sh, the opt-in machine handoff through an S3 bucket.
#
# No case reaches AWS. A stub `aws` on PATH maps s3://<bucket>/<key> onto a local
# directory and implements only the calls the script makes (s3 cp, s3 rm, s3 sync,
# ssm send-command, ssm get-command-invocation, ec2 stop-instances). Its ssm
# send-command really runs the requested command against a second local home, so
# the return flow is exercised end to end between two homes: "laptop" and "ec2".
# A stub `ps` names every ancestor a harness so bin/fm-lock.sh can acquire.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HANDOFF="$ROOT/bin/fm-handoff.sh"
TMP_ROOT=$(fm_test_tmproot fm-handoff)
FAKEBIN="$TMP_ROOT/fakebin"
S3ROOT="$TMP_ROOT/s3"
mkdir -p "$FAKEBIN" "$S3ROOT"
fm_git_identity fmtest fmtest@example.invalid

cat > "$FAKEBIN/aws" <<'SH'
#!/usr/bin/env bash
# Local-directory stand-in for the aws CLI; see the test header.
set -u
root=${FAKE_S3_ROOT:?}
printf '%s\n' "$*" >> "$root/.calls"
args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --region|--profile) shift 2 ;;
    --only-show-errors|--delete|--no-follow-symlinks) args+=("$1"); shift ;;
    *) args+=("$1"); shift ;;
  esac
done
set -- "${args[@]}"
if [ -e "$root/.offline" ]; then
  echo 'Could not connect to the endpoint URL: "https://example.invalid/"' >&2
  exit 255
fi
[ ! -s "$root/.slow" ] || sleep "$(cat "$root/.slow")"
local_of() { printf '%s/%s\n' "$root" "${1#s3://}"; }
service=$1 op=$2
shift 2
case "$service $op" in
  "s3 cp")
    src=$1 dst=$2
    case "$src" in
      s3://*)
        f=$(local_of "$src")
        if [ ! -f "$f" ]; then
          echo "fatal error: An error occurred (404) when calling the HeadObject operation: Key \"${src#s3://*/}\" does not exist" >&2
          exit 1
        fi
        if [ "$dst" = - ]; then cat "$f"; else cp "$f" "$dst"; fi
        ;;
      *)
        f=$(local_of "$dst")
        mkdir -p "$(dirname "$f")"
        [ ! -e "$root/.fail-lease-write" ] || [ "$(basename "$f")" != lease ] || { echo 'AccessDenied' >&2; exit 1; }
        cp "$src" "$f"
        ;;
    esac
    ;;
  "s3 rm") rm -f "$(local_of "$1")" ;;
  "s3 sync")
    src=$1 dst=$2 delete=0
    shift 2
    excludes=()
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --delete) delete=1 ;;
        --exclude) excludes+=("$2"); shift ;;
      esac
      shift
    done
    skipped() {
      local e
      for e in ${excludes[@]+"${excludes[@]}"}; do
        # shellcheck disable=SC2053 # the pattern is meant to glob
        [[ ${1#./} == $e ]] && return 0
      done
      return 1
    }
    [ ! -s "$root/.slow-sync" ] || sleep "$(cat "$root/.slow-sync")"
    [ ! -e "$root/.fail-sync" ] || { echo 'upload failed' >&2; exit 1; }
    case "$src" in s3://*) src=$(local_of "$src") ;; esac
    case "$dst" in s3://*) dst=$(local_of "$dst") ;; esac
    mkdir -p "$src" "$dst"
    if [ "$delete" -eq 1 ]; then
      ( cd "$dst" && find . -type f ) | while IFS= read -r f; do
        skipped "$f" || [ -e "$src/$f" ] || rm -f "$dst/$f"
      done
    fi
    ( cd "$src" && find . -type f ) | while IFS= read -r f; do
      ! skipped "$f" || continue
      mkdir -p "$(dirname "$dst/$f")"
      cp -p "$src/$f" "$dst/$f"
    done
    ;;
  "ssm send-command")
    params=
    while [ "$#" -gt 0 ]; do
      case "$1" in --parameters) params=$2; shift 2 ;; *) shift ;; esac
    done
    cmd=$(printf '%s' "$params" | jq -r '.commands[0]')
    cid="cmd-$RANDOM$RANDOM"
    mkdir -p "$root/.ssm"
    printf '%s\n' "$cmd" > "$root/.ssm/$cid.cmd"
    out=$(bash -c "$cmd" 2>"$root/.ssm/$cid.err")
    rc=$?
    status=Success
    [ "$rc" -eq 0 ] || status=Failed
    jq -n --arg s "$status" --arg o "$out" --rawfile e "$root/.ssm/$cid.err" \
      '{Status: $s, StandardOutputContent: $o, StandardErrorContent: $e}' > "$root/.ssm/$cid.json"
    printf '%s\n' "$cid"
    ;;
  "ssm get-command-invocation")
    cid=
    while [ "$#" -gt 0 ]; do
      case "$1" in --command-id) cid=$2; shift 2 ;; *) shift ;; esac
    done
    cat "$root/.ssm/$cid.json"
    ;;
  "ec2 stop-instances") printf '%s\n' "$*" >> "$root/.ec2-stopped" ;;
  *) echo "fake aws: unsupported $service $op" >&2; exit 2 ;;
esac
SH
chmod +x "$FAKEBIN/aws"

# runuser on the fake EC2 side: drop the user switch and the login shell, and the
# caller's home selection, so the command runs in the EC2 home it cds into.
cat > "$FAKEBIN/runuser" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ] && [ "$1" != -- ]; do shift; done
shift
[ "$1" = bash ] && [ "$2" = -lc ] && { shift 2; exec env -u FM_HOME bash -c "$1"; }
exec "$@"
SH
chmod +x "$FAKEBIN/runuser"

# Every process is a harness, so fm-lock.sh finds one in its ancestry.
cat > "$FAKEBIN/ps" <<'SH'
#!/usr/bin/env bash
pid=
prev=
for a in "$@"; do [ "$prev" = -p ] && pid=$a; prev=$a; done
case "$*" in
  *comm=*) printf '/usr/local/bin/claude\n' ;;
  *args=*) printf 'claude\n' ;;
  *ppid=*) /bin/ps -o ppid= -p "$pid" ;;
  *) exec /bin/ps "$@" ;;
esac
SH
chmod +x "$FAKEBIN/ps"

export FAKE_S3_ROOT="$S3ROOT"
export PATH="$FAKEBIN:$PATH"
export FM_HANDOFF_SSM_POLL=0

# new_home <name> <machine> [extra config lines...]: a home whose bin/ is this
# repo's bin/, so it can also stand in for the EC2 checkout the SSM command cds to.
new_home() {
  local name=$1 machine=$2 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/data" "$home/config"
  ln -s "$ROOT/bin" "$home/bin"
  shift 2
  {
    printf 'bucket=fm-test-bucket\nmachine=%s\n' "$machine"
    for l in "$@"; do printf '%s\n' "$l"; done
  } > "$home/config/handoff-s3"
  printf '%s\n' "$home"
}

hf() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" "$home/bin/fm-handoff.sh" "$@"
}

lock() {  # <home>
  FM_HOME="$1" "$ROOT/bin/fm-lock.sh"
}

# wait_outcome <home>: block until the detached backup worker the last `check`
# started has recorded its outcome and released its lock.
wait_outcome() {
  local home=$1 i=0 out="$1/state/.handoff-backup-outcome" lk="$1/state/.handoff-backup-worker.lock"
  while [ "$i" -lt 600 ]; do
    if [ -f "$out" ] && ! grep -qx 'result=running' "$out" && [ ! -e "$lk" ] && [ ! -L "$lk" ]; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  fail "the detached backup worker in $home never recorded an outcome"
}

# sync_calls: how many data/ uploads the stub aws has seen.
sync_calls() { grep -c '^s3 sync .* s3://' "$S3ROOT/.calls" 2>/dev/null || true; }

reset_bucket() { rm -rf "$S3ROOT"; mkdir -p "$S3ROOT"; }

test_excludes_and_a_large_manifest() {
  local a b out i
  reset_bucket
  a=$(new_home big-laptop laptop 'exclude=*/node_modules/*' 'exclude=*.apk')
  b=$(new_home big-ec2 ec2 'exclude=*/node_modules/*' 'exclude=*.apk')
  mkdir -p "$a/data/t/node_modules/x"
  echo dep > "$a/data/t/node_modules/x/i.js"
  echo bin > "$a/data/t/app.apk"
  ln -s /nonexistent "$a/data/t/broken"
  i=0
  while [ "$i" -lt 2000 ]; do echo "$i" > "$a/data/t/record-with-a-long-enough-name-$i.md"; i=$((i + 1)); done
  hf "$a" prendi >/dev/null || fail "prendi should seed the bucket"
  [ ! -e "$S3ROOT/fm-test-bucket/firstmate/data/t/node_modules" ] || fail "an excluded directory was uploaded"
  [ ! -e "$S3ROOT/fm-test-bucket/firstmate/data/t/app.apk" ] || fail "an excluded file was uploaded"
  [ "$(wc -c < "$a/state/.handoff-manifest")" -gt 131072 ] || fail "fixture manifest is too small to matter"
  echo changed > "$a/data/t/record-with-a-long-enough-name-7.md"
  out=$(hf "$a" status) || fail "status should succeed"
  assert_contains "$out" "modified: t/record-with-a-long-enough-name-7.md" "a change behind a large manifest must be seen"
  hf "$a" consegna >/dev/null || fail "consegna should hand over"
  mkdir -p "$b/data/t/node_modules"
  echo local > "$b/data/t/node_modules/keep.js"
  ln -s /nonexistent "$b/data/t/local-link"
  ln -s "$b/outside" "$b/data/t/record-with-a-long-enough-name-8.md"
  echo untouched > "$b/outside"
  hf "$b" prendi >/dev/null || fail "prendi should download"
  [ -f "$b/data/t/record-with-a-long-enough-name-7.md" ] || fail "data/ was not downloaded"
  [ -f "$b/data/t/node_modules/keep.js" ] || fail "an excluded local file did not survive the download"
  [ -L "$b/data/t/local-link" ] || fail "a local symlink did not survive the download"
  [ ! -L "$b/data/t/record-with-a-long-enough-name-8.md" ] || fail "a downloaded file did not replace the symlink at its path"
  [ "$(cat "$b/outside")" = untouched ] || fail "the download wrote through a symlink"
  pass "excluded paths and symlinks stay local and a large manifest still shows changes"
}

test_upload_refuses_a_root_that_would_empty_the_bucket() {
  local a out object
  reset_bucket
  a=$(new_home root-laptop laptop)
  echo keep > "$a/data/backlog.md"
  hf "$a" prendi >/dev/null || fail "prendi should seed the bucket"
  object="$S3ROOT/fm-test-bucket/firstmate/data/backlog.md"
  mv "$a/data" "$a/real-data"
  ln -s "$a/real-data" "$a/data"
  out=$(hf "$a" backup 2>&1) && fail "a symlinked data/ must not upload"
  assert_contains "$out" "data/ is a symlink" "the symlink refusal should say why"
  rm "$a/data"
  out=$(hf "$a" consegna 2>&1) && fail "a data/ without the synced files must not upload"
  assert_contains "$out" "holds none of the files of the last sync" "the empty-tree refusal should say why"
  [ -f "$object" ] || fail "a refused upload emptied the bucket"
  pass "an upload that would empty the bucket is refused"
}

test_download_never_loses_the_saved_copy() {
  local a b out
  reset_bucket
  a=$(new_home dl-laptop laptop 'exclude=*.apk')
  b=$(new_home dl-ec2 ec2 'exclude=*.apk')
  mkdir -p "$a/data/ro"
  echo one > "$a/data/ro/f"
  echo file > "$a/data/swap"
  hf "$a" prendi >/dev/null || fail "prendi should seed the bucket"
  hf "$a" consegna >/dev/null || fail "consegna should hand over"
  mkdir -p "$b/data/ro"
  echo only-here > "$b/data/mine"
  echo old > "$b/data/ro/f"
  chmod a-w "$b/data/ro"
  out=$(FM_HANDOFF_BACKUPS_KEEP=1 hf "$b" prendi --replace-local 2>&1) && fail "a read-only directory must stop the download"
  chmod u+w "$b/data/ro"
  assert_contains "$out" "nothing in data/ was changed" "the refusal should say nothing changed"
  [ -f "$b/data/mine" ] || fail "a refused download removed local files"
  mkdir "$b/data/swap"
  echo x > "$b/data/swap/x.apk"
  out=$(FM_HANDOFF_BACKUPS_KEEP=1 hf "$b" prendi --replace-local 2>&1) && fail "a download that cannot be copied in must fail"
  assert_contains "$out" "the previous data/ is saved at" "a failed download should name the saved copy"
  rm -rf "$b/data/swap"
  FM_HANDOFF_BACKUPS_KEEP=1 hf "$b" prendi --replace-local >/dev/null || fail "the rerun should succeed"
  [ -n "$(find "$b/state/handoff-backups" -name mine)" ] || fail "the only copy of an unuploaded file was pruned"
  pass "a failed download keeps data/ or its saved copy"
}

test_disabled_changes_nothing() {
  local home out
  home="$TMP_ROOT/plain"
  mkdir -p "$home/state" "$home/data" "$home/config"
  out=$(FM_HOME="$home" "$HANDOFF" gate 2>&1) || fail "gate without config should succeed"
  [ -z "$out" ] || fail "gate without config should print nothing, got: $out"
  : > "$home/state/.handoff-refused"
  out=$(lock "$home" 2>&1) || fail "lock without handoff config should ignore a stray refusal record: $out"
  assert_contains "$out" "lock acquired" "lock should be acquired when handoff is disabled"
  FM_HOME="$home" "$HANDOFF" check >/dev/null || fail "check without config should succeed"
  out=$(FM_HOME="$home" "$HANDOFF" prendi 2>&1)
  expect_code 2 "$?" "prendi without config should refuse as not enabled"
  assert_contains "$out" "not enabled" "prendi should say the handoff is not enabled"
  [ ! -e "$S3ROOT/.calls" ] || fail "disabled handoff must never call aws"
  pass "without config/handoff-s3 nothing changes and aws is never called"
}

test_first_prendi_seeds_empty_bucket_and_gate_allows() {
  local home out
  reset_bucket
  home=$(new_home seed laptop)
  printf 'captain notes\n' > "$home/data/captain.md"
  out=$(hf "$home" gate 2>&1)
  expect_code 1 "$?" "gate should refuse when nobody holds the lease"
  assert_contains "$out" "no machine holds the helm" "free lease should be explained"
  assert_contains "$out" "bin/fm-handoff.sh prendi" "free lease should name the command"
  lock "$home" >/dev/null 2>&1 && fail "fm-lock should refuse while the handoff refusal is recorded"
  out=$(hf "$home" prendi 2>&1) || fail "first prendi should seed: $out"
  assert_contains "$out" "seeded the empty bucket" "first prendi should seed from this machine"
  [ -f "$S3ROOT/fm-test-bucket/firstmate/data/captain.md" ] || fail "seed should upload data/"
  assert_grep "machine=laptop" "$S3ROOT/fm-test-bucket/firstmate/lease"
  [ -f "$home/state/handoff-backup.check.sh" ] || fail "prendi should arm the backup check"
  [ -f "$home/state/handoff-backup.check-trust" ] || fail "prendi should register the backup check"
  out=$(hf "$home" gate 2>&1) || fail "gate should allow the lease holder: $out"
  assert_contains "$out" "holds the helm" "gate should say this machine holds the helm"
  out=$(lock "$home" 2>&1) || fail "fm-lock should acquire for the lease holder: $out"
  pass "first prendi seeds an empty bucket, then gate and lock allow this machine"
}

test_consegna_prendi_moves_data_and_foreign_lease_is_read_only() {
  local laptop ec2 out
  reset_bucket
  laptop=$(new_home move-laptop laptop)
  ec2=$(new_home move-ec2 ec2)
  printf 'from laptop\n' > "$laptop/data/backlog.md"
  hf "$laptop" prendi >/dev/null 2>&1 || fail "laptop prendi"
  out=$(hf "$laptop" consegna 2>&1) || fail "consegna with nothing in flight should succeed: $out"
  [ ! -e "$S3ROOT/fm-test-bucket/firstmate/lease" ] || fail "consegna should release the lease"
  [ ! -e "$laptop/state/handoff-backup.check.sh" ] || fail "consegna should disarm the backup"
  lock "$laptop" >/dev/null 2>&1 && fail "after consegna the laptop must not take the session lock"
  assert_grep "handed over the helm" "$S3ROOT/fm-test-bucket/firstmate/data/handoff-log.md"
  out=$(hf "$ec2" prendi 2>&1) || fail "ec2 prendi after consegna should succeed: $out"
  assert_grep "from laptop" "$ec2/data/backlog.md"
  printf 'from ec2\n' >> "$ec2/data/backlog.md"
  hf "$ec2" backup >/dev/null 2>&1 || fail "ec2 backup"
  assert_grep "machine=ec2" "$S3ROOT/fm-test-bucket/firstmate/lease"
  out=$(hf "$laptop" gate 2>&1)
  expect_code 1 "$?" "laptop gate should refuse while ec2 holds the lease"
  assert_contains "$out" "the helm is on machine ec2" "gate should name the holder"
  assert_contains "$out" "last upload of data/:" "gate should give the last upload"
  assert_contains "$out" "by ec2 (backup" "gate should say who uploaded last and why"
  assert_contains "$out" "bin/fm-handoff.sh prendi --force" "gate should give the force command"
  out=$(lock "$laptop" 2>&1)
  expect_code 1 "$?" "fm-lock should refuse on the laptop"
  assert_contains "$out" "operate read-only" "lock refusal should keep the read-only wording"
  assert_contains "$out" "the helm is on machine ec2" "lock refusal should carry the handoff explanation"
  out=$(hf "$laptop" prendi 2>&1)
  expect_code 1 "$?" "prendi should refuse a lease held by another machine"
  assert_contains "$out" "prendi --force" "prendi refusal should name --force"
  pass "consegna and prendi move data/, and a foreign lease keeps the other machine read-only"
}

test_consegna_refuses_in_flight_unless_leave_and_records_backlog() {
  local home out
  reset_bucket
  home=$(new_home inflight laptop)
  printf '# Backlog\n\n## In flight\n\n- [ ] fm-busy - Busy task (repo: firstmate)\n  Original note.\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  hf "$home" prendi >/dev/null 2>&1 || fail "prendi"
  fm_write_meta "$home/state/fm-busy.meta" kind=ship project=/x/firstmate
  fm_write_secondmate_meta "$home/state/sm-one.meta" "$TMP_ROOT/sm"
  out=$(hf "$home" consegna 2>&1)
  expect_code 1 "$?" "consegna should refuse with a task in flight"
  assert_contains "$out" "fm-busy (ship, firstmate)" "consegna should list the in-flight task"
  assert_not_contains "$out" "sm-one" "a persistent secondmate is not an in-flight task"
  [ -e "$S3ROOT/fm-test-bucket/firstmate/lease" ] || fail "a refused consegna must keep the lease"
  out=$(hf "$home" consegna --leave 2>&1) || fail "consegna --leave should hand over: $out"
  [ ! -e "$S3ROOT/fm-test-bucket/firstmate/lease" ] || fail "consegna --leave should release the lease"
  if command -v tasks-axi >/dev/null 2>&1; then
    assert_grep "stays on machine laptop" "$S3ROOT/fm-test-bucket/firstmate/data/backlog.md"
    assert_grep "Original note." "$S3ROOT/fm-test-bucket/firstmate/data/backlog.md"
  fi
  assert_grep "task(s) left in flight on it: fm-busy" "$S3ROOT/fm-test-bucket/firstmate/data/handoff-log.md"
  pass "consegna refuses with tasks in flight, and --leave records where each one stays"
}

test_forced_takeover_records_it_and_returning_machine_keeps_its_changes() {
  local laptop ec2 out saved
  reset_bucket
  laptop=$(new_home force-laptop laptop)
  ec2=$(new_home force-ec2 ec2)
  printf 'base\n' > "$laptop/data/captain.md"
  hf "$laptop" prendi >/dev/null 2>&1 || fail "laptop prendi"
  # The laptop keeps working and never hands over.
  printf 'unuploaded laptop edit\n' >> "$laptop/data/captain.md"
  out=$(hf "$ec2" prendi --force 2>&1) || fail "forced prendi should succeed: $out"
  assert_contains "$out" "recorded the forced takeover" "forced prendi should say it recorded the takeover"
  assert_grep "FORCED takeover by ec2 from laptop" "$ec2/data/handoff-log.md"
  assert_grep "started from upload" "$ec2/data/handoff-log.md"
  hf "$ec2" backup >/dev/null 2>&1 || fail "ec2 backup"
  out=$(hf "$laptop" gate 2>&1)
  expect_code 1 "$?" "the returning laptop should start read-only"
  assert_contains "$out" "forced from laptop" "gate should say the lease was forced"
  assert_contains "$out" "1 local data/ change(s) not uploaded" "gate should count the unuploaded change"
  out=$(hf "$laptop" diff 2>&1) || fail "diff should run: $out"
  assert_contains "$out" "modified: captain.md" "diff should list the unuploaded change"
  hf "$ec2" consegna >/dev/null 2>&1 || fail "ec2 consegna"
  out=$(hf "$laptop" prendi 2>&1)
  expect_code 1 "$?" "prendi must not overwrite unuploaded local changes silently"
  assert_contains "$out" "modified: captain.md" "prendi refusal should list the change"
  assert_grep "unuploaded laptop edit" "$laptop/data/captain.md"
  out=$(hf "$laptop" prendi --replace-local 2>&1) || fail "prendi --replace-local should succeed: $out"
  assert_no_grep "unuploaded laptop edit" "$laptop/data/captain.md"
  saved=$(find "$laptop/state/handoff-backups" -name captain.md | head -1)
  [ -n "$saved" ] || fail "the replaced local copy should be saved"
  assert_grep "unuploaded laptop edit" "$saved"
  pass "a forced takeover is recorded and the returning machine's changes are never overwritten silently"
}

test_backup_check_uploads_when_due_and_detects_lost_lease() {
  local laptop ec2 out calls
  reset_bucket
  laptop=$(new_home check-laptop laptop)
  ec2=$(new_home check-ec2 ec2)
  printf 'one\n' > "$laptop/data/notes.md"
  hf "$laptop" prendi >/dev/null 2>&1 || fail "prendi"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "check with nothing changed should be silent: $out"
  printf 'two\n' >> "$laptop/data/notes.md"
  calls=$(wc -l < "$S3ROOT/.calls")
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "check before the interval should be silent: $out"
  [ "$(wc -l < "$S3ROOT/.calls")" -eq "$calls" ] || fail "check before the interval should not touch the bucket"
  printf 'task\n' > "$laptop/data/backlog.md"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "starting a backup should be silent: $out"
  wait_outcome "$laptop"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "a successful backup should be silent: $out"
  [ ! -e "$laptop/state/.handoff-backup-outcome" ] || fail "the next check should consume the outcome"
  assert_grep "two" "$S3ROOT/fm-test-bucket/firstmate/data/notes.md"
  assert_grep "machine=laptop" "$S3ROOT/fm-test-bucket/firstmate/lease"
  printf 'three\n' >> "$laptop/data/notes.md"
  sleep 1
  out=$(FM_HANDOFF_BACKUP_INTERVAL=1 FM_HOME="$laptop" "$HANDOFF" check 2>&1)
  [ -z "$out" ] || fail "an interval backup should be silent: $out"
  wait_outcome "$laptop"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "a finished interval backup should be silent: $out"
  assert_grep "three" "$S3ROOT/fm-test-bucket/firstmate/data/notes.md"
  hf "$ec2" prendi --force >/dev/null 2>&1 || fail "ec2 force"
  printf 'more\n' > "$laptop/data/backlog.md"
  out=$(hf "$laptop" check 2>&1)
  assert_contains "$out" "lost the helm to ec2" "check should report the lost lease"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "the same problem should be reported once: $out"
  assert_no_grep "more" "$S3ROOT/fm-test-bucket/firstmate/data/backlog.md"
  lock "$laptop" >/dev/null 2>&1 && fail "after losing the lease fm-lock must refuse"
  pass "the backup check uploads after backlog changes or the interval, and stops on a lost lease"
}

test_unreachable_bucket_allows_only_the_last_holder() {
  local laptop other out
  reset_bucket
  laptop=$(new_home offline-laptop laptop)
  other=$(new_home offline-other ec2)
  hf "$laptop" prendi >/dev/null 2>&1 || fail "prendi"
  : > "$S3ROOT/.offline"
  out=$(hf "$laptop" gate 2>&1) || fail "the last holder should proceed offline: $out"
  assert_contains "$out" "WARNING" "offline gate should warn"
  out=$(hf "$other" gate 2>&1)
  expect_code 1 "$?" "a machine that never took the lease must stay read-only offline"
  assert_contains "$out" "could not be read" "offline refusal should say why"
  rm -f "$S3ROOT/.offline"
  printf 'bucket=Not_A_Bucket\nmachine=laptop\n' > "$laptop/config/handoff-s3"
  out=$(hf "$laptop" gate 2>&1)
  expect_code 1 "$?" "an unusable config should refuse"
  lock "$laptop" >/dev/null 2>&1 && fail "an unusable config must keep fm-lock refusing"
  out=$(hf "$laptop" check 2>&1)
  assert_contains "$out" "config/handoff-s3 is invalid" "the backup check should report an unusable config"
  pass "an unreachable bucket allows only the last holder, and a bad config refuses"
}

test_backup_check_tolerates_slow_links_and_transient_failures() {
  local laptop out
  reset_bucket
  laptop=$(new_home slow-laptop laptop)
  hf "$laptop" prendi >/dev/null 2>&1 || fail "prendi"
  printf 'x\n' > "$laptop/data/backlog.md"
  printf '3\n' > "$S3ROOT/.slow"
  out=$(FM_CHECK_TIMEOUT=20 FM_HOME="$laptop" "$HANDOFF" check 2>&1)
  wait_outcome "$laptop"
  out=$(FM_CHECK_TIMEOUT=20 FM_HOME="$laptop" "$HANDOFF" check 2>&1)
  rm -f "$S3ROOT/.slow"
  [ -z "$out" ] || fail "a slow but working link must not report a failure: $out"
  assert_grep "x" "$S3ROOT/fm-test-bucket/firstmate/data/backlog.md"
  printf 'y\n' > "$laptop/data/backlog.md"
  : > "$S3ROOT/.offline"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "the first failed check should stay silent: $out"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "the second failed check should stay silent: $out"
  out=$(hf "$laptop" check 2>&1)
  assert_contains "$out" "bucket is unreachable" "the third consecutive failure should report"
  rm -f "$S3ROOT/.offline"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "recovery should be silent: $out"
  wait_outcome "$laptop"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "a finished recovery upload should be silent: $out"
  [ ! -e "$laptop/state/.handoff-backup-failures" ] || fail "a successful upload should clear the failure count"
  printf 'z\n' > "$laptop/data/backlog.md"
  : > "$S3ROOT/.offline"
  out=$(FM_HANDOFF_ALARM_AGE=4 FM_HOME="$laptop" "$HANDOFF" check 2>&1)
  [ -z "$out" ] || fail "a fresh last upload keeps one failure silent: $out"
  sleep 5
  out=$(FM_HANDOFF_ALARM_AGE=4 FM_HOME="$laptop" "$HANDOFF" check 2>&1)
  assert_contains "$out" "bucket is unreachable" "a stale last upload should report at once"
  rm -f "$S3ROOT/.offline"
  pass "the backup check gives the lease read a real share of the budget and reports only repeated or stale failures"
}

test_backup_check_starts_a_detached_single_flight_upload() {
  local laptop out t0 t1 before
  reset_bucket
  laptop=$(new_home detached-laptop laptop)
  hf "$laptop" prendi >/dev/null 2>&1 || fail "prendi"
  printf 'x\n' > "$laptop/data/backlog.md"
  printf '4\n' > "$S3ROOT/.slow-sync"
  before=$(sync_calls)
  t0=$(date +%s)
  out=$(hf "$laptop" check 2>&1)
  t1=$(date +%s)
  [ -z "$out" ] || fail "starting a detached upload should be silent: $out"
  [ $((t1 - t0)) -lt 3 ] || fail "check must not wait for the upload (took $((t1 - t0))s with a 4s sync)"
  # the worker is alive: a second check and a direct second worker start nothing
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "a check while the upload runs should be silent: $out"
  hf "$laptop" backup-worker >/dev/null 2>&1 || fail "a second worker should exit quietly"
  out=$(hf "$laptop" status 2>&1)
  assert_contains "$out" "background upload: running" "status should show the running upload"
  wait_outcome "$laptop"
  [ "$(( $(sync_calls) - before ))" -eq 1 ] || fail "exactly one upload must run, saw $(( $(sync_calls) - before ))"
  assert_grep "x" "$S3ROOT/fm-test-bucket/firstmate/data/backlog.md"
  out=$(hf "$laptop" status 2>&1)
  assert_contains "$out" "background upload: idle" "status should show the finished upload"
  rm -f "$S3ROOT/.slow-sync"
  pass "check returns at once and never runs two uploads at once"
}

test_backup_outcomes_are_reported_by_the_next_check() {
  local laptop out
  reset_bucket
  laptop=$(new_home outcome-laptop laptop)
  hf "$laptop" prendi >/dev/null 2>&1 || fail "prendi"
  : > "$S3ROOT/.fail-sync"
  printf 'a\n' > "$laptop/data/backlog.md"
  out=$(hf "$laptop" check 2>&1)
  wait_outcome "$laptop"
  assert_grep "result=failed" "$laptop/state/.handoff-backup-outcome"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "the first failed upload should stay silent: $out"
  wait_outcome "$laptop"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "the second failed upload should stay silent: $out"
  wait_outcome "$laptop"
  out=$(hf "$laptop" check 2>&1)
  assert_contains "$out" "uploading data/ failed" "the third consecutive failed upload should report"
  rm -f "$S3ROOT/.fail-sync"
  out=$(hf "$laptop" check 2>&1)
  wait_outcome "$laptop"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "a successful upload after failures should be silent: $out"
  [ ! -e "$laptop/state/.handoff-backup-failures" ] || fail "a successful upload should clear the failure count"
  # a worker that died without recording an outcome counts as one failed upload
  printf 'result=running\ndetail=\nat=x\n' > "$laptop/state/.handoff-backup-outcome"
  out=$(FM_HANDOFF_ALARM_FAILURES=1 FM_HOME="$laptop" "$HANDOFF" check 2>&1)
  assert_contains "$out" "worker stopped before finishing" "a dead worker should be reported"
  pass "the next check reports a failed or vanished upload only after repeated failures"
}

test_detached_upload_refuses_when_the_lease_was_lost() {
  local laptop ec2 out
  reset_bucket
  laptop=$(new_home lost-worker-laptop laptop)
  ec2=$(new_home lost-worker-ec2 ec2)
  printf 'base\n' > "$laptop/data/backlog.md"
  hf "$laptop" prendi >/dev/null 2>&1 || fail "prendi"
  printf 'mine\n' > "$laptop/data/backlog.md"
  hf "$ec2" prendi --force >/dev/null 2>&1 || fail "ec2 force"
  # the lease changed hands after check's read: the worker must re-verify it
  hf "$laptop" backup-worker >/dev/null 2>&1
  assert_grep "result=lost" "$laptop/state/.handoff-backup-outcome"
  assert_grep "base" "$S3ROOT/fm-test-bucket/firstmate/data/backlog.md"
  assert_no_grep "mine" "$S3ROOT/fm-test-bucket/firstmate/data/backlog.md"
  [ -f "$laptop/state/.handoff-refused" ] || fail "a lost lease should write the refusal marker"
  out=$(hf "$laptop" check 2>&1)
  assert_contains "$out" "lost the helm to ec2" "the next check should report the lost lease"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "the lost lease should be reported once: $out"
  lock "$laptop" >/dev/null 2>&1 && fail "after losing the lease fm-lock must refuse"
  pass "the detached upload re-verifies the lease and refuses when it is lost"
}

test_unfinished_prendi_never_uploads() {
  local laptop ec2 out
  reset_bucket
  laptop=$(new_home unfinished-laptop laptop)
  ec2=$(new_home unfinished-ec2 ec2)
  printf 'stale ec2 copy\n' > "$ec2/data/backlog.md"
  hf "$ec2" prendi >/dev/null 2>&1 || fail "ec2 prendi"
  hf "$ec2" consegna >/dev/null 2>&1 || fail "ec2 consegna"
  hf "$laptop" prendi >/dev/null 2>&1 || fail "laptop prendi"
  printf 'latest laptop copy\n' > "$laptop/data/backlog.md"
  hf "$laptop" consegna >/dev/null 2>&1 || fail "laptop consegna"
  printf 'stale ec2 copy\n' > "$ec2/data/backlog.md"
  : > "$S3ROOT/.fail-sync"
  out=$(hf "$ec2" prendi 2>&1)
  expect_code 1 "$?" "prendi should fail when the download fails"
  rm -f "$S3ROOT/.fail-sync"
  assert_grep "machine=ec2" "$S3ROOT/fm-test-bucket/firstmate/lease"
  out=$(hf "$ec2" consegna 2>&1)
  expect_code 1 "$?" "consegna must refuse after an unfinished prendi"
  assert_contains "$out" "rerun bin/fm-handoff.sh prendi" "consegna should point to prendi"
  out=$(hf "$ec2" backup 2>&1)
  expect_code 1 "$?" "backup must refuse after an unfinished prendi"
  assert_grep "latest laptop copy" "$S3ROOT/fm-test-bucket/firstmate/data/backlog.md"
  hf "$ec2" prendi >/dev/null 2>&1 || fail "rerunning prendi should finish"
  assert_grep "latest laptop copy" "$ec2/data/backlog.md"
  pass "a home whose prendi never finished refuses consegna and backup instead of uploading stale data/"
}

test_forced_takeover_of_an_empty_bucket_is_recorded() {
  local laptop ec2 out
  reset_bucket
  laptop=$(new_home fseed-laptop laptop)
  ec2=$(new_home fseed-ec2 ec2)
  : > "$S3ROOT/.fail-sync"
  hf "$laptop" prendi >/dev/null 2>&1 && fail "laptop seed should fail while sync fails"
  rm -f "$S3ROOT/.fail-sync"
  out=$(hf "$ec2" prendi --force 2>&1) || fail "forced prendi of an empty bucket should seed: $out"
  assert_contains "$out" "recorded the forced takeover" "forced seed should say it recorded the takeover"
  assert_grep "FORCED takeover by ec2 from laptop" "$S3ROOT/fm-test-bucket/firstmate/data/handoff-log.md"
  pass "a forced takeover that seeds an empty bucket is still recorded"
}

test_idle_probe() {
  local home out
  home=$(new_home idle ec2)
  touch -t 202001010000 "$home/data" "$home/data/." 2>/dev/null
  out=$(hf "$home" idle --minutes 1 2>&1) || fail "an empty old home should be idle: $out"
  assert_contains "$out" "idle:" "idle should say idle"
  fm_write_meta "$home/state/t1.meta" kind=ship
  out=$(hf "$home" idle --minutes 1 2>&1)
  expect_code 1 "$?" "a task in flight is busy"
  assert_contains "$out" "task(s) in flight" "busy reason should name tasks"
  rm -f "$home/state/t1.meta"
  fm_write_secondmate_meta "$home/state/sm-idle.meta" "$TMP_ROOT/sm-idle"
  out=$(hf "$home" idle --minutes 1 2>&1) || fail "a home with only a secondmate should be idle: $out"
  rm -f "$home/state/sm-idle.meta"
  printf 'x\n' > "$home/state/.wake-queue"
  out=$(hf "$home" idle --minutes 1 2>&1)
  expect_code 1 "$?" "queued wakes are busy"
  : > "$home/state/.wake-queue"
  touch -t 202001010000 "$home/state/.wake-queue"
  mkdir -p "$home/state/inbox"
  printf 'note\n' > "$home/state/inbox/n1"
  out=$(hf "$home" idle --minutes 1 2>&1)
  expect_code 1 "$?" "a pending inbox note is busy"
  rm -f "$home/state/inbox/n1"
  printf 'fresh\n' > "$home/data/fresh.md"
  out=$(hf "$home" idle --minutes 1 2>&1)
  expect_code 1 "$?" "recent data/ activity is busy"
  assert_contains "$out" "activity in the last 1 minute" "busy reason should name activity"
  touch -t 202001010000 "$home/data/fresh.md" "$home/data"
  mkdir -p "$TMP_ROOT/activity"
  printf 'idle_activity=%s\n' "$TMP_ROOT/activity" >> "$home/config/handoff-s3"
  printf 'x\n' > "$TMP_ROOT/activity/session.jsonl"
  out=$(hf "$home" idle --minutes 1 2>&1)
  expect_code 1 "$?" "a configured idle_activity path is busy"
  pass "the idle probe reports tasks, wakes, inbox notes, and recent activity as busy"
}

test_riprendi_runs_consegna_on_ec2_then_prendi_then_stops() {
  local laptop ec2 out
  reset_bucket
  ec2=$(new_home rip-ec2 ec2)
  laptop=$(new_home rip-laptop laptop ec2_instance_id=i-0123 ec2_machine=ec2 "ec2_home=$TMP_ROOT/rip-ec2" ec2_user=firstmate)
  printf 'ec2 work\n' > "$ec2/data/backlog.md"
  hf "$ec2" prendi >/dev/null 2>&1 || fail "ec2 prendi"
  out=$(hf "$laptop" gate 2>&1)
  assert_contains "$out" "bin/fm-handoff.sh riprendi" "gate should offer riprendi when EC2 holds the lease"
  fm_write_meta "$ec2/state/ec2-task.meta" kind=scout project=/x/aws-goplanner
  out=$(hf "$laptop" riprendi 2>&1)
  expect_code 1 "$?" "riprendi should stop when EC2 has tasks in flight"
  assert_contains "$out" "ec2-task (scout, aws-goplanner)" "riprendi should list the EC2 tasks first"
  assert_grep "machine=ec2" "$S3ROOT/fm-test-bucket/firstmate/lease"
  [ ! -e "$S3ROOT/.ec2-stopped" ] || fail "a refused riprendi must not stop the instance"
  rm -f "$ec2/state/ec2-task.meta"
  printf 'laptop edit\n' > "$laptop/data/local.md"
  out=$(hf "$laptop" riprendi 2>&1)
  expect_code 1 "$?" "riprendi should refuse over unuploaded local changes"
  assert_contains "$out" "added: local.md" "riprendi should list the local change"
  assert_grep "machine=ec2" "$S3ROOT/fm-test-bucket/firstmate/lease"
  rm -f "$laptop/data/local.md"
  out=$(hf "$laptop" riprendi 2>&1) || fail "riprendi should succeed: $out"
  assert_grep "machine=laptop" "$S3ROOT/fm-test-bucket/firstmate/lease"
  assert_grep "ec2 work" "$laptop/data/backlog.md"
  assert_grep "i-0123" "$S3ROOT/.ec2-stopped"
  grep -q 'runuser -u firstmate' "$S3ROOT"/.ssm/*.cmd || fail "the SSM command should run as ec2_user"
  out=$(hf "$laptop" gate 2>&1) || fail "the laptop should hold the helm after riprendi: $out"
  pass "riprendi lists EC2 tasks, hands over on EC2 through SSM, takes the helm here, and stops EC2"
}

test_session_start_lands_in_existing_read_only_mode() {
  local laptop ec2 root out
  reset_bucket
  laptop=$(new_home ss-laptop laptop)
  ec2=$(new_home ss-ec2 ec2)
  hf "$ec2" prendi >/dev/null 2>&1 || fail "ec2 prendi"
  root="$TMP_ROOT/ss-root"
  git init -q -b main "$root"
  git -C "$root" commit -q --allow-empty -m init
  out=$(env -u CLAUDECODE FM_HOME="$laptop" FM_ROOT_OVERRIDE="$root" FM_SESSION_START_TIMEOUT=60 \
    "$ROOT/bin/fm-session-start.sh" 2>&1)
  assert_contains "$out" "READ-ONLY SESSION - FLEET LOCK OWNERSHIP WAS NOT VERIFIED" "session start should use the existing read-only banner"
  assert_contains "$out" "the helm is on machine ec2" "the banner should carry the handoff explanation"
  assert_contains "$out" "prendi --force" "the banner should give the force command"
  [ ! -e "$laptop/state/.lock" ] || fail "a refused session must not write the session lock"
  pass "session start on a machine without the lease lands in the existing read-only mode"
}

test_session_start_fails_closed_when_gate_cannot_decide() {
  local home root out
  reset_bucket
  home=$(new_home ss-closed laptop)
  hf "$home" prendi >/dev/null 2>&1 || fail "prendi"
  [ ! -e "$home/state/.handoff-refused" ] || fail "the holder should have no refusal record"
  root="$TMP_ROOT/ss-closed-root"
  git init -q -b main "$root"
  git -C "$root" commit -q --allow-empty -m init
  out=$(env -u CLAUDECODE FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_SESSION_START_TIMEOUT=60 FM_HANDOFF_TIMEOUT=0 \
    "$ROOT/bin/fm-session-start.sh" 2>&1)
  assert_contains "$out" "READ-ONLY SESSION - FLEET LOCK OWNERSHIP WAS NOT VERIFIED" "a gate that cannot decide should leave the session read-only"
  assert_contains "$out" "FM_HANDOFF_TIMEOUT must be a positive whole number" "the banner should say why"
  [ ! -e "$home/state/.lock" ] || fail "a gate failure must not let the session write the lock"
  pass "session start fails closed when the handoff gate exits without a verdict"
}

test_explicit_interval_uploads_only_the_backlog_between_full_backups() {
  local laptop ec2 out s0 old
  reset_bucket
  laptop=$(new_home interval-laptop laptop 'backup_interval=3600')
  ec2=$(new_home interval-ec2 ec2)
  printf 'notes\n' > "$laptop/data/notes.md"
  printf 'first\n' > "$laptop/data/backlog.md"
  hf "$laptop" prendi >/dev/null 2>&1 || fail "prendi"
  sleep 1
  s0=$(sync_calls)
  cp "$S3ROOT/fm-test-bucket/firstmate/last-upload" "$TMP_ROOT/last-upload.before"
  cp "$laptop/state/.handoff-last-upload" "$TMP_ROOT/epoch.before"
  printf 'second\n' > "$laptop/data/backlog.md"
  printf 'changed\n' > "$laptop/data/notes.md"
  out=$(hf "$laptop" check 2>&1)
  [ -z "$out" ] || fail "a backlog upload should start silently: $out"
  wait_outcome "$laptop"
  assert_grep "second" "$S3ROOT/fm-test-bucket/firstmate/data/backlog.md"
  assert_no_grep "changed" "$S3ROOT/fm-test-bucket/firstmate/data/notes.md"
  [ "$(sync_calls)" -eq "$s0" ] || fail "the backlog upload must not run a full sync"
  cmp -s "$S3ROOT/fm-test-bucket/firstmate/last-upload" "$TMP_ROOT/last-upload.before" || fail "the last-upload record must still describe the last full upload"
  cmp -s "$laptop/state/.handoff-last-upload" "$TMP_ROOT/epoch.before" || fail "the interval clock must not move"
  [ -f "$laptop/state/.handoff-backlog-upload" ] || fail "the backlog upload should leave its marker"
  hf "$laptop" check >/dev/null 2>&1
  s0=$(wc -l < "$S3ROOT/.calls")
  hf "$laptop" check >/dev/null 2>&1
  [ "$(wc -l < "$S3ROOT/.calls")" -eq "$s0" ] || fail "an unchanged backlog must not touch the bucket again"
  sleep 1
  printf 'third\n' > "$laptop/data/backlog.md"
  hf "$laptop" check >/dev/null 2>&1
  wait_outcome "$laptop"
  assert_grep "third" "$S3ROOT/fm-test-bucket/firstmate/data/backlog.md"
  # the interval elapsing runs the full sync, which also clears the marker
  out=$(FM_HANDOFF_BACKUP_INTERVAL=1 FM_HOME="$laptop" "$HANDOFF" check 2>&1)
  [ -z "$out" ] || fail "a full backup should start silently: $out"
  wait_outcome "$laptop"
  assert_grep "changed" "$S3ROOT/fm-test-bucket/firstmate/data/notes.md"
  [ ! -e "$laptop/state/.handoff-backlog-upload" ] || fail "a full upload should clear the backlog marker"
  # a takeover on the other machine gets the backlog and the full copy
  hf "$ec2" prendi --force >/dev/null 2>&1 || fail "ec2 force"
  assert_grep "third" "$ec2/data/backlog.md"
  # leftovers of interrupted workers: only those older than a day go
  old="$laptop/state/.handoff-manifest.abcdef"
  : > "$old"; : > "$laptop/state/.handoff-started.abcdef"; : > "$laptop/state/.handoff-started.fresh1"
  touch -d '2 days ago' "$old" "$laptop/state/.handoff-started.abcdef"
  hf "$laptop" prendi --force >/dev/null 2>&1
  hf "$laptop" check >/dev/null 2>&1
  [ ! -e "$old" ] && [ ! -e "$laptop/state/.handoff-started.abcdef" ] || fail "day-old temporary files should be removed"
  [ -e "$laptop/state/.handoff-started.fresh1" ] || fail "a recent temporary file must stay"
  pass "an explicit interval uploads only the backlog between full backups, and old temporary files are cleaned"
}

test_default_interval_still_uploads_in_full_on_a_backlog_change() {
  local laptop s0
  reset_bucket
  laptop=$(new_home noint-laptop laptop)
  printf 'notes\n' > "$laptop/data/notes.md"
  hf "$laptop" prendi >/dev/null 2>&1 || fail "prendi"
  sleep 1
  s0=$(sync_calls)
  printf 'x\n' > "$laptop/data/backlog.md"
  hf "$laptop" check >/dev/null 2>&1
  wait_outcome "$laptop"
  [ "$(sync_calls)" -eq "$((s0 + 1))" ] || fail "without an explicit interval a backlog change should still run a full sync"
  pass "without an explicit interval a backlog change still starts a full upload"
}

test_backup_interval_config_validation_and_precedence() {
  local laptop out
  reset_bucket
  laptop=$(new_home badint-laptop laptop 'backup_interval=abc')
  out=$(hf "$laptop" status 2>&1) && fail "a bad backup_interval should be refused"
  assert_contains "$out" "backup_interval must be a positive whole number" "the bad value should be named"
  laptop=$(new_home okint-laptop laptop 'backup_interval=3600')
  printf 'n\n' > "$laptop/data/notes.md"
  hf "$laptop" prendi >/dev/null 2>&1 || fail "prendi"
  sleep 1
  printf 'm\n' > "$laptop/data/notes.md"
  out=$(hf "$laptop" check 2>&1)
  [ "$(sed -n 's/^result=//p' "$laptop/state/.handoff-backup-outcome" 2>/dev/null)" = "" ] || fail "config interval of 3600 should keep a notes change waiting"
  out=$(FM_HANDOFF_BACKUP_INTERVAL=1 FM_HOME="$laptop" "$HANDOFF" check 2>&1)
  wait_outcome "$laptop"
  assert_grep "m" "$S3ROOT/fm-test-bucket/firstmate/data/notes.md"
  pass "backup_interval is validated and the environment variable wins over it"
}

test_disabled_changes_nothing
test_excludes_and_a_large_manifest
test_upload_refuses_a_root_that_would_empty_the_bucket
test_download_never_loses_the_saved_copy
test_first_prendi_seeds_empty_bucket_and_gate_allows
test_consegna_prendi_moves_data_and_foreign_lease_is_read_only
test_consegna_refuses_in_flight_unless_leave_and_records_backlog
test_forced_takeover_records_it_and_returning_machine_keeps_its_changes
test_backup_check_uploads_when_due_and_detects_lost_lease
test_unreachable_bucket_allows_only_the_last_holder
test_backup_check_tolerates_slow_links_and_transient_failures
test_backup_check_starts_a_detached_single_flight_upload
test_backup_outcomes_are_reported_by_the_next_check
test_detached_upload_refuses_when_the_lease_was_lost
test_unfinished_prendi_never_uploads
test_forced_takeover_of_an_empty_bucket_is_recorded
test_idle_probe
test_riprendi_runs_consegna_on_ec2_then_prendi_then_stops
test_session_start_lands_in_existing_read_only_mode
test_session_start_fails_closed_when_gate_cannot_decide
test_explicit_interval_uploads_only_the_backlog_between_full_backups
test_default_interval_still_uploads_in_full_on_a_backlog_change
test_backup_interval_config_validation_and_precedence
