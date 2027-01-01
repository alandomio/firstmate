#!/usr/bin/env bash
# Behavior tests for bin/fm-task-cleanup.sh: what a finished task left on the
# machine is removed only on proof of ownership. Docker is always
# tests/fake-docker.py and every folder is this suite's own.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CLEANUP="$ROOT/bin/fm-task-cleanup.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-cleanup)
unset DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG COMPOSE_PROJECT_NAME COMPOSE_FILE FM_TASK_LEFTOVERS
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_CLEANUP_QUEUE_STATE

# new_case <name>: a home, a user home, a scratch folder, and an empty Docker.
new_case() {
  CASE="$TMP_ROOT/$1"
  export HOME="$CASE/user" FM_HOME="$CASE/home" FAKE_DOCKER="$CASE/docker"
  export FM_CLEANUP_SURVEY_ROOT="$CASE/scratch"
  TASK="cleanup-$1-$$"
  WT="$CASE/wt"
  OUTSIDE="$CASE/scratch"
  mkdir -p "$HOME" "$FM_HOME/state" "$FM_HOME/config" "$FM_HOME/data" "$FAKE_DOCKER" "$WT" "$OUTSIDE" "$CASE/bin"
  cp "$ROOT/tests/fake-docker.py" "$CASE/bin/docker"
  cp "$ROOT/tests/fake-docker.py" "$CASE/bin/docker-compose"
  chmod +x "$CASE/bin/docker" "$CASE/bin/docker-compose"
  # The suite's temp root need not be under /tmp (TMPDIR, macOS).
  printf '%s\n' "$OUTSIDE" > "$FM_HOME/config/cleanup-roots"
  PATH="$CASE/bin:$BASE_PATH_FOR_TEST"
  echo '{"container": [], "volume": [], "network": [], "image": []}' > "$FAKE_DOCKER/state.json"
  "$CLEANUP" prepare "$TASK" "$WT" || fail "$1: prepare failed"
  : > "$FAKE_DOCKER/calls"
  export FM_TASK_LEFTOVERS="$FM_HOME/state/$TASK.leftovers"
  SHIMS="$FM_HOME/state/$TASK.shims"
}
BASE_PATH_FOR_TEST=$PATH
PATH_WITHOUT_DOCKER="$TMP_ROOT/no-docker"
mkdir -p "$PATH_WITHOUT_DOCKER"
for tool in awk bash cat cksum cp cut date dirname env git grep head id ln mkdir mktemp mv ps python3 readlink rm sed sh \
  shasum sha256sum sort stat tail touch tr uname wc; do
  ! command -v "$tool" >/dev/null || ln -s "$(command -v "$tool")" "$PATH_WITHOUT_DOCKER/$tool"
done

# at_start <python statement over d>: what was there before the task began.
at_start() {
  db "$1"
  rm "$FM_TASK_LEFTOVERS"
  "$CLEANUP" prepare "$TASK" "$WT" || fail "prepare with objects failed"
}

worker() { (cd "$WT" && PATH="$SHIMS:$PATH" "$@"); }
clean() { "$CLEANUP" clean "$TASK" 2>&1; }

# db <python statement over d>: change the pretend Docker's objects.
db() {
  python3 - "$FAKE_DOCKER/state.json" "$1" <<'PY'
import json, sys, time
path, code = sys.argv[1:]
d = json.load(open(path))
now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
later = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 600))
def drop(kind, *names): d[kind] = [r for r in d[kind] if r["Name"].lstrip("/") not in names]
def box(name, image="sha256:base", labels=None, volumes=(), created="2026-01-01T00:00:00Z", **more):
    row = {"Id": (name.encode().hex() * 20)[:64], "Name": "/" + name, "Created": created, "Image": image,
           "Config": {"Image": "base:1", "Labels": labels or {}}, "HostConfig": {}, "NetworkSettings": {"Networks": {}},
           "Mounts": [{"Type": "volume", "Name": v} for v in volumes]}
    row.update(more)
    d["container"].append(row)
def vol(name, labels=None, created="2026-01-01T00:00:00Z"):
    d["volume"].append({"Name": name, "Labels": labels or {}, "CreatedAt": created})
exec(code)
json.dump(d, open(path, "w"))
PY
}

has() {  # <kind> <name>
  python3 - "$FAKE_DOCKER/state.json" "$1" "$2" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1]))[sys.argv[2]]
sys.exit(0 if any(sys.argv[3] in [str(r.get("Name", "")).lstrip("/"), r.get("Id")] + r.get("RepoTags", []) for r in rows) else 1)
PY
}
assert_has() { has "$1" "$2" || fail "$3"; }
assert_lacks() { ! has "$1" "$2" || fail "$3"; }

assert_no_prune() {
  ! grep -Eq 'prune( |$)|\*' "$FAKE_DOCKER/calls" || ! grep -Ev -- '--no-prune' "$FAKE_DOCKER/calls" | grep -Eq 'prune|\*' \
    || fail "a prune or a wildcard reached docker"
}

test_removes_its_own_and_nothing_else() {
  local out
  new_case own
  db 'box("other-task", labels={"fm.task": "someone", "fm.home": "x"}, volumes=["other-data"]); vol("other-data", {"fm.task": "someone", "fm.home": "x"}); vol("captain-data"); box("captain-db", volumes=["captain-data"])
d["image"].append({"Id": "sha256:base", "RepoTags": ["base:1"], "Config": {}})'
  worker docker run -d --name mine -v mine-data:/d -v captain-data:/c fresh:1 >/dev/null || fail "own: run failed"
  worker docker network create mine-net >/dev/null
  worker docker build -t mine-app . >/dev/null
  assert_has image fresh:1 "own: the run did not pull"
  out=$(clean) || fail "own: clean failed: $out"
  assert_lacks container mine "own: the task's container survived"
  assert_lacks volume mine-data "own: the task's volume survived"
  assert_lacks network mine-net "own: the task's network survived"
  assert_lacks image fresh:1 "own: the image the task pulled survived"
  assert_lacks image mine-app:latest "own: the image the task built survived"
  assert_has container other-task "own: another task's container was removed"
  assert_has volume other-data "own: another task's volume was removed"
  assert_has container captain-db "own: an unmarked container was removed"
  assert_has volume captain-data "own: a volume that was there before was removed"
  assert_has image base:1 "own: an unrelated image was removed"
  assert_contains "$out" "1 container (mine)" "own: the report does not name the container"
  assert_contains "$out" "freed" "own: the report does not say what was freed"
  assert_no_prune
  assert_absent "$FM_HOME/state/cleanup-retry/$TASK"* "own: a finished cleanup stayed queued"
  pass "a task's marked objects go; another task's and unmarked ones stay"
}

test_same_id_in_another_home_is_not_owned() {
  new_case home
  db "box('twin', labels={'fm.task': '$TASK', 'fm.home': 'anotherhome1'})"
  worker docker volume create touched >/dev/null
  clean >/dev/null
  assert_has container twin "home: a same-named task of another home lost its container"
  pass "the mark includes the home, so an equal task id elsewhere is safe"
}

test_shared_images_stay() {
  local out other
  new_case images
  db 'd["image"] += [{"Id": "sha256:old", "RepoTags": ["shared:1"], "Config": {}}]'
  worker docker pull shared:1 >/dev/null
  worker docker pull used:1 >/dev/null
  worker docker pull tagged:1 >/dev/null
  worker docker pull lent:1 >/dev/null
  db 'used = next(r for r in d["image"] if "used:1" in r["RepoTags"]); box("captain-app", image=used["Id"])
next(r for r in d["image"] if "tagged:1" in r["RepoTags"])["RepoTags"].append("captain:keep")'
  other="$FM_HOME/state/other-task"
  printf 'worktree=%s\n' "$CASE/other-wt" > "$other.meta"
  printf '%s\n' '{"kind": "task", "id": "other-task"}' '{"kind": "uses-image", "value": "x", "refs": ["lent:1"]}' > "$other.leftovers"
  out=$(clean) || fail "images: clean failed: $out"
  assert_has image shared:1 "images: a name that existed before the task was removed"
  assert_has image used:1 "images: an image in use was removed"
  assert_has image captain:keep "images: an image with someone else's name was removed"
  assert_has image tagged:1 "images: a name of a kept image was removed"
  assert_has image lent:1 "images: an image another live task uses was removed"
  assert_contains "$out" "used by container captain-app" "images: the reason in use is missing"
  assert_contains "$out" "also tagged captain:keep" "images: the reason tagged is missing"
  assert_contains "$out" "used by task other-task" "images: the reason other task is missing"
  pass "an image anyone else uses or names is kept, with the reason"
}

test_objects_in_use_stay() {
  local out
  new_case inuse
  worker docker run -d --name mine -v mine-data:/d base:1 >/dev/null
  worker docker run -d --name net-owner base:1 >/dev/null
  db 'box("captain-reader", volumes=["mine-data"]); box("captain-sidecar", HostConfig={"NetworkMode": "container:net-owner"})'
  out=$(clean) || fail "inuse: clean failed: $out"
  assert_has volume mine-data "inuse: a volume another container mounts was removed"
  assert_has container net-owner "inuse: a container another one depends on was removed"
  assert_lacks container mine "inuse: the free container stayed"
  assert_contains "$out" "volume mine-data (used by container captain-reader)" "inuse: the volume's reason is missing"
  assert_contains "$out" "container net-owner (used by container captain-sidecar)" "inuse: the container's reason is missing"
  pass "an object someone else is using is kept, with the reason"
}

test_kept_and_protected_objects_stay() {
  local out
  new_case keep
  printf '# shared databases\nshared-mysql*\n' > "$FM_HOME/config/cleanup-protected"
  worker docker run -d --name long-lived --label fm.keep=1 base:1 >/dev/null
  worker docker run -d --name osrm-italy base:1 >/dev/null
  worker docker run -d --name shared-mysql-8 base:1 >/dev/null
  worker docker volume create wanted >/dev/null
  worker "$CLEANUP" keep volume wanted || fail "keep: keep failed"
  out=$(clean) || fail "keep: clean failed: $out"
  assert_has container long-lived "keep: a container labelled fm.keep was removed"
  assert_has container osrm-italy "keep: a named shared service was removed"
  assert_has container shared-mysql-8 "keep: a service protected by config was removed"
  assert_has volume wanted "keep: a volume the task asked to keep was removed"
  assert_contains "$out" "protected shared service" "keep: the protected reason is missing"
  pass "kept and protected objects stay"
}

test_nameless_volumes_are_remembered() {
  local nameless
  new_case nameless
  nameless=$(printf 'f%.0s' {1..64})
  FAKE_RUN=--nameless worker docker run -d --name mine base:1 >/dev/null
  worker docker rm mine
  assert_has volume "$nameless" "nameless: the fixture lost the volume"
  clean >/dev/null || fail "nameless: clean failed"
  assert_lacks volume "$nameless" "nameless: a volume orphaned by a plain rm survived"
  pass "a nameless volume left by docker rm without -v is removed"
}

test_recorded_older_object_stays() {
  local out
  new_case older
  db 'box("captain-app"); vol("captain-data")'
  worker "$CLEANUP" record container captain-app
  worker "$CLEANUP" record volume captain-data
  out=$(clean)
  assert_has container captain-app "older: a container older than the task was removed"
  assert_has volume captain-data "older: a volume older than the task was removed"
  assert_contains "$out" "older than the task" "older: the reason is missing"
  pass "a hand-written record cannot claim what existed before the task"
}

test_folders() {
  local out
  new_case folders
  mkdir -p "$OUTSIDE/build/deep/.x" "$OUTSIDE/clone/.git" "$OUTSIDE/precious" "/tmp/fm-$TASK/gotmp"
  echo data > "$OUTSIDE/build/deep/file"
  echo keep > "$OUTSIDE/precious/file"
  ln -s "$OUTSIDE/precious" "$OUTSIDE/build/link"
  ln -s "$OUTSIDE/precious" "$OUTSIDE/linked"
  chmod 500 "$OUTSIDE/build/deep"
  worker "$CLEANUP" record path "$OUTSIDE/build" || fail "folders: record failed"
  worker "$CLEANUP" record path "$OUTSIDE/linked"
  worker "$CLEANUP" record path "$OUTSIDE/linked/file"
  worker "$CLEANUP" record path "$OUTSIDE/clone"
  out=$(clean) || fail "folders: clean failed: $out"
  assert_absent "$OUTSIDE/build" "folders: the recorded folder survived"
  assert_absent "/tmp/fm-$TASK" "folders: the task's own temp folder survived"
  assert_present "$OUTSIDE/precious/file" "folders: a link was followed"
  assert_present "$OUTSIDE/clone/.git" "folders: a Git repository was removed"
  assert_contains "$out" "a symbolic link" "folders: the link's reason is missing"
  assert_contains "$out" "contains a git repository" "folders: the repository's reason is missing"
  [ ! -s "$FAKE_DOCKER/calls" ] || fail "folders: docker was called for a task that never used it"
  pass "recorded folders go without following any link, and docker is not called"
}

test_dangerous_paths_stay() {
  local out path
  new_case danger
  mkdir -p "$CASE/other-wt/sub" "$HOME/stuff"
  printf 'worktree=%s\n' "$CASE/other-wt" > "$FM_HOME/state/other-task.meta"
  for path in / "$HOME" "$(dirname "$HOME")" /tmp /tmp/ /tmp/../etc /etc /etc/hosts "/tmp/claude-$(id -u)" \
    "$FM_HOME" "$CASE" "$CASE/other-wt" "$CASE/other-wt/sub" "$ROOT" relative '' '/tmp/*'; do
    printf '{"kind": "path", "value": "%s", "by": "worker"}\n' "$path" >> "$FM_TASK_LEFTOVERS"
  done
  printf 'not json\n{"kind": "path", "value": 7}\n{"kind": "image", "value": "x", "refs": 5}\n' >> "$FM_TASK_LEFTOVERS"
  out=$(clean) || fail "danger: clean failed: $out"
  for path in "$HOME/stuff" "$FM_HOME/state" "$CASE/other-wt/sub" "$ROOT/bin" /etc/hosts /tmp; do
    assert_present "$path" "danger: $path was removed"
  done
  assert_contains "$out" "nothing removed" "danger: something was removed"
  assert_contains "$out" "outside the allowed folders" "danger: the reason is missing"
  assert_contains "$out" "record 3 lines (unreadable)" "danger: unreadable lines are not reported"
  if worker "$CLEANUP" record path "$HOME" 2>/dev/null; then fail "danger: record accepted the home directory"; fi
  if worker "$CLEANUP" record path / 2>/dev/null; then fail "danger: record accepted /"; fi
  pass "a manifest naming /, the home directory, or another task's folder removes nothing"
}

test_folder_in_use_stays() {
  local out pid
  new_case busy
  mkdir -p "$OUTSIDE/busy"
  worker "$CLEANUP" record path "$OUTSIDE/busy"
  [ -d /proc/self/fd ] || { pass "folder in use: not checked without /proc"; return; }
  (cd "$OUTSIDE/busy" && exec sleep 30) &
  pid=$!
  sleep 0.3
  out=$(clean)
  kill "$pid"
  wait "$pid" 2>/dev/null
  assert_present "$OUTSIDE/busy" "busy: a folder in use was removed"
  assert_contains "$out" "in use by process $pid" "busy: the reason is missing"
  pass "a folder a process works in is kept"
}

test_slow_docker_is_retried() {
  local out rc started
  new_case slow
  worker docker run -d --name mine base:1 >/dev/null
  mkdir -p "$OUTSIDE/build"
  worker "$CLEANUP" record path "$OUTSIDE/build"
  touch "$FAKE_DOCKER/hang"
  started=$SECONDS
  out=$(FM_CLEANUP_DOCKER_TIMEOUT=1 clean); rc=$?
  expect_code 3 "$rc" "slow: a cleanup with work left should say so"
  [ $((SECONDS - started)) -lt 15 ] || fail "slow: a hanging docker held the cleanup"
  assert_contains "$out" "did not answer" "slow: the reason is missing"
  assert_absent "$OUTSIDE/build" "slow: folders waited for docker"
  rm "$FAKE_DOCKER/hang"
  touch "$FAKE_DOCKER/down"
  out=$("$CLEANUP" retry); rc=$?
  expect_code 3 "$rc" "slow: a retry with docker stopped should stay pending"
  assert_contains "$out" "not reachable" "slow: the stopped service is not named"
  assert_contains "$("$CLEANUP" leftovers)" "waiting for retry: task $TASK, 2 attempts" "slow: the listing hides the queue"
  rm "$FAKE_DOCKER/down"
  printf 'worktree=%s\n' "$WT" > "$FM_HOME/state/$TASK.meta"
  "$CLEANUP" retry >/dev/null
  assert_has container mine "slow: a retry touched an id that is live again"
  rm "$FM_HOME/state/$TASK.meta" "$FM_TASK_LEFTOVERS"
  out=$("$CLEANUP" retry) || fail "slow: the retry failed: $out"
  assert_lacks container mine "slow: the retry left the container"
  assert_absent "$FM_HOME/state/cleanup-retry/$TASK"* "slow: a finished retry stayed queued"
  pass "a slow or stopped docker never holds the cleanup, and the retry finishes it"
}

test_missing_docker_is_retried() {
  local out rc
  new_case gone
  worker docker volume create mine >/dev/null
  out=$(PATH="$PATH_WITHOUT_DOCKER" clean); rc=$?
  expect_code 3 "$rc" "gone: a missing docker should leave work queued"
  assert_contains "$out" "docker is not available" "gone: the reason is missing"
  pass "a docker that disappeared leaves the work queued"
}

test_marking_command() {
  local out own rc
  new_case shim
  own=$(worker docker compose up -d)
  assert_contains "$own" "project=fm-cleanup-shim-" "shim: a stack in the worktree has no task project name"
  assert_equals "$own" "$(worker docker-compose up -d)" "shim: docker-compose differs from docker compose"
  assert_equals "project=" "$(worker docker compose --project-directory /etc up -d)" \
    "shim: a stack outside the task's copy was renamed"
  assert_contains "$(clean)" "compose project /etc (not marked as this task's)" "shim: the unmarked stack is not reported"
  assert_equals "project=theirs" "$(COMPOSE_PROJECT_NAME=theirs worker docker compose up -d)" \
    "shim: a chosen project name was replaced"
  assert_equals "args=-H ssh://prod run app" "$(worker docker -H ssh://prod run app)" "shim: a remote call was changed"
  : > "$FAKE_DOCKER/calls"
  DOCKER_HOST=ssh://prod worker docker run --name far app:1 >/dev/null
  assert_equals "run --name far app:1" "$(cat "$FAKE_DOCKER/calls")" "shim: a DOCKER_HOST call was changed"
  FAKE_RUN_EXIT=7 worker docker run --name failing brand-new:1; rc=$?
  expect_code 7 "$rc" "shim: the real exit code was lost"
  printf 'garbage' > "$FM_TASK_LEFTOVERS"
  out=$(worker docker something --else)
  assert_equals "args=something --else" "$out" "shim: a broken manifest stopped the call"
  pass "the marking command changes only local creations and never blocks a call"
}

test_listing_deletes_nothing() {
  local out before
  new_case list
  db 'box("old-closed-task-db", volumes=["old-data"]); vol("old-data")'
  mkdir -p "$FM_HOME/data/old-closed-task" "$HOME/.claude/projects/p"
  touch "$FM_HOME/data/old-closed-task/brief.md"
  before=$(cat "$FAKE_DOCKER/state.json")
  out=$("$CLEANUP" leftovers) || fail "list: failed"
  assert_equals "$before" "$(cat "$FAKE_DOCKER/state.json")" "list: an object changed"
  ! grep -Eq '(^| )(rm|stop|kill|prune)( |$)' "$FAKE_DOCKER/calls" || fail "list: a removal was sent"
  printf '%s\n' "$out" | grep -Eq '^container .* closed +old-closed-task +old-closed-task-db' \
    || fail "list: the probable task and its state are missing: $out"
  assert_contains "$out" "Nothing was deleted." "list: the closing line is missing"
  touch "$FAKE_DOCKER/down"
  assert_contains "$("$CLEANUP" leftovers)" "docker objects are not listed" "list: a stopped docker is not reported"
  pass "the listing names the probable task and deletes nothing"
}

test_prepare_without_docker() {
  new_case bare
  rm -rf "$SHIMS" "$FM_TASK_LEFTOVERS"
  PATH="$PATH_WITHOUT_DOCKER" "$CLEANUP" prepare "$TASK" "$WT" || fail "bare: prepare failed"
  assert_absent "$SHIMS" "bare: a docker command was invented on a machine without docker"
  assert_present "$FM_TASK_LEFTOVERS" "bare: the manifest is missing"
  pass "a machine without docker gets a manifest and no docker command"
}

# The pretend Docker is down when the task closes, and others reuse its names
# before the retry.
test_late_retry_spares_newer_objects() {
  local out rc
  new_case late
  db 'box("pg", created=now); vol("pgdata", created=now); d["network"].append({"Id": "n1", "Name": "pgnet", "Labels": {}, "Created": now})'
  mkdir -p "$OUTSIDE/build" "$OUTSIDE/waiting" "$OUTSIDE/shared/sub"
  echo mine > "$OUTSIDE/shared/sub/file"
  worker docker run -d --name marked -v marked-data:/d mine:1 >/dev/null
  worker "$CLEANUP" record container pg || fail "late: record failed"
  worker "$CLEANUP" record volume pgdata
  worker "$CLEANUP" record network pgnet
  worker "$CLEANUP" record path "$OUTSIDE/build"
  touch "$FAKE_DOCKER/down"
  out=$(clean); rc=$?
  expect_code 3 "$rc" "late: the docker part should wait"
  assert_absent "$OUTSIDE/build" "late: the folder waited for docker"
  rm "$FAKE_DOCKER/down"
  mkdir "$OUTSIDE/build"
  echo theirs > "$OUTSIDE/build/file"
  db 'drop("container", "pg"); drop("volume", "pgdata"); drop("network", "pgnet")
box("pg", created=later, Id="e" * 64); vol("pgdata", created=later); d["network"].append({"Id": "n2", "Name": "pgnet", "Labels": {}, "Created": later})
box("newer", labels=d["container"][0]["Config"]["Labels"], created=later)'
  out=$("$CLEANUP" retry) || fail "late: the retry failed: $out"
  assert_lacks container marked "late: the task's own container stayed"
  assert_lacks volume marked-data "late: the task's own volume stayed"
  assert_has container pg "late: a container made after the close was removed"
  assert_has volume pgdata "late: a volume made after the close was removed"
  assert_has network pgnet "late: a network made after the close was removed"
  assert_has container newer "late: a marked container made after the close was removed"
  assert_present "$OUTSIDE/build/file" "late: a folder made after the close was removed"
  assert_contains "$out" "container pg (made after the task closed)" "late: the reason is missing"
  assert_not_contains "$out" "$OUTSIDE/build" "late: a folder already handled was looked at again"
  assert_absent "$FM_HOME/state/cleanup-retry/$TASK"* "late: a finished retry stayed queued"
  pass "a late retry removes only the task's objects, not newer ones with the same names"
}

test_late_retry_spares_changed_folders() {
  local out rc
  new_case changed
  mkdir -p "$OUTSIDE/quiet/sub" "$OUTSIDE/written/sub" "$OUTSIDE/remade" "/tmp/fm-$TASK"
  echo mine | tee "$OUTSIDE/quiet/sub/file" "$OUTSIDE/written/sub/file" >/dev/null
  worker "$CLEANUP" record path "$OUTSIDE/quiet"
  worker "$CLEANUP" record path "$OUTSIDE/written"
  worker "$CLEANUP" record path "$OUTSIDE/remade"
  mkdir "$FM_HOME/data/secondmates.md"  # sibling homes unreadable: folders wait
  out=$(clean); rc=$?
  expect_code 3 "$rc" "changed: the folders should wait"
  assert_absent "/tmp/fm-$TASK" "changed: the task's own folder waited"
  sleep 0.1
  echo theirs > "$OUTSIDE/written/sub/new"
  rmdir "$OUTSIDE/remade"
  mkdir "$OUTSIDE/other" "$OUTSIDE/remade" "/tmp/fm-$TASK"
  rmdir "$FM_HOME/data/secondmates.md"
  out=$("$CLEANUP" retry) || fail "changed: the retry failed: $out"
  assert_absent "$OUTSIDE/quiet" "changed: the untouched folder stayed"
  assert_present "$OUTSIDE/written/sub/new" "changed: a folder someone wrote in after the close was removed"
  assert_present "$OUTSIDE/remade" "changed: a folder made again after the close was removed"
  assert_present "/tmp/fm-$TASK" "changed: a later folder with the task's name was removed"
  assert_contains "$out" "$OUTSIDE/written (changed after the task closed" "changed: the reason is missing"
  assert_contains "$out" "$OUTSIDE/remade (not the one the task left)" "changed: the remade folder's reason is missing"
  rmdir "/tmp/fm-$TASK"
  pass "a late retry keeps a folder that changed or was made again after the close"
}

test_retry_ends() {
  local out queued
  new_case ends
  worker docker run -d --name mine base:1 >/dev/null
  touch "$FAKE_DOCKER/down"
  clean >/dev/null
  rm "$FAKE_DOCKER/down"
  for queued in "$FM_HOME/state/cleanup-retry/$TASK"*.json; do
    python3 -c 'import json, sys; p = sys.argv[1]; r = json.load(open(p)); r["closed"] -= 4 * 86400; json.dump(r, open(p, "w"))' "$queued"
  done
  out=$("$CLEANUP" retry) || fail "ends: giving up should not fail: $out"
  assert_has container mine "ends: an expired retry still removed something"
  assert_contains "$out" "given up after 96 h" "ends: giving up is not reported"
  assert_absent "$queued" "ends: the expired cleanup is still retried"
  assert_contains "$("$CLEANUP" leftovers)" "given up, still there" "ends: the listing hides what was given up"
  pass "a cleanup is retried for three days, then only listed"
}

# A normal update of a live service by a worker: remove it, then run it again.
test_recreated_service_is_not_the_tasks() {
  local out name
  new_case service
  at_start 'for n in ("photo-server", "knowledge-db", "osrm", "nominatim", "agentmemory", "renamed-db", "quiet-db"):
    box(n, volumes=[n + "-data"], State={"Running": True}); vol(n + "-data")
vol("loose-data")'
  for name in photo-server knowledge-db osrm nominatim agentmemory; do
    worker docker rm -f "$name" >/dev/null
    worker docker run -d --name "$name" -v "$name-data:/d" "$name:2" >/dev/null
  done
  # Under another name, on the data of the service it replaces.
  worker docker stop renamed-db
  worker docker run -d --name renamed-db-v2 -v renamed-db-data:/d other:1 >/dev/null
  # Removed behind the marking command's back.
  db 'drop("container", "quiet-db")'
  worker docker run -d --name quiet-db other:1 >/dev/null
  worker docker run -d --restart always --name brand-new-service other:1 >/dev/null
  worker docker volume rm loose-data
  worker docker volume create loose-data >/dev/null
  worker docker run -d --name scratch -v scratch-data:/d other:1 >/dev/null
  worker "$CLEANUP" record container photo-server
  out=$(clean) || fail "service: clean failed: $out"
  for name in photo-server knowledge-db osrm nominatim agentmemory renamed-db-v2 quiet-db brand-new-service; do
    assert_has container "$name" "service: $name was removed"
    assert_contains "$out" "container $name (" "service: $name is not reported"
  done
  for name in photo-server-data knowledge-db-data osrm-data nominatim-data agentmemory-data renamed-db-data loose-data; do
    assert_has volume "$name" "service: volume $name was removed"
  done
  assert_contains "$out" "photo-server (was there before the task made it again)" "service: the reason is missing"
  assert_contains "$out" "renamed-db-v2 (takes the place of renamed-db)" "service: the replaced service is not named"
  assert_lacks container scratch "service: the task's own container stayed"
  assert_lacks volume scratch-data "service: the task's own volume stayed"
  python3 - "$FAKE_DOCKER/state.json" <<'PY' || fail "service: a recreated service carries the task's mark"
import json, sys
rows = {r["Name"]: r["Config"]["Labels"] for r in json.load(open(sys.argv[1]))["container"]}
sys.exit(1 if "fm.task" in rows["/photo-server"] else 0)
PY
  pass "a service that was there before stays when the task updates or replaces it"
}

# The same update, when the service was made by another task or by an earlier
# one with this id.
test_service_made_by_another_task_stays() {
  local out name home
  new_case heirs
  home=$(python3 -c 'import json, sys; print(json.loads(open(sys.argv[1]).readline())["home"])' "$FM_TASK_LEFTOVERS")
  at_start "theirs = {'fm.task': 'earlier', 'fm.home': '$home'}
box('kept', labels=dict(theirs, **{'fm.keep': '1'}), volumes=['kept-data'], State={'Running': True}); vol('kept-data', theirs)
box('plain', labels=theirs); box('swapped', labels=theirs); box('same-id', labels={'fm.task': '$TASK', 'fm.home': '$home'})
box('their-test-db', labels=theirs, State={'Running': True}, Config={'Image': 'mysql:8', 'Labels': theirs})"
  for name in kept plain same-id; do
    worker docker rm -f "$name" >/dev/null
    worker docker run -d --restart on-failure --name "$name" "$name:2" >/dev/null
  done
  worker docker run -d --name swapped-new swapped:2 >/dev/null
  worker docker rm -f swapped >/dev/null
  worker docker rename swapped-new swapped
  # Another task's ordinary database ends while this task runs its own.
  worker docker run -d --name my-test-db mysql:8 >/dev/null
  db 'drop("container", "their-test-db")'
  out=$(clean) || fail "heirs: clean failed: $out"
  for name in kept plain same-id swapped; do
    assert_has container "$name" "heirs: $name was removed"
    assert_contains "$out" "container $name (was there before the task made it again)" "heirs: $name is not reported"
  done
  assert_has volume kept-data "heirs: the earlier task's volume was removed"
  assert_lacks container my-test-db "heirs: a database like another task's was taken for a service"
  pass "a service made by another task, or an earlier one with this id, stays when a task updates it"
}

test_service_in_a_task_stack_stays() {
  local out project
  new_case stack
  at_start 'box("photo-server", State={"Running": True})'
  project=$(worker docker compose up -d)
  project=${project#project=}
  db "drop('container', 'photo-server')
own = {'com.docker.compose.project': '$project', 'com.docker.compose.container-number': '1'}
box('photo-server', labels=own, created=now, Id='a' * 64); box('stack-db', labels=own, created=now, HostConfig={'RestartPolicy': {'Name': 'always'}})"
  out=$(clean) || fail "stack: clean failed: $out"
  assert_has container photo-server "stack: a service recreated by the task's stack was removed"
  assert_lacks container stack-db "stack: the stack's own container stayed"
  pass "a service recreated inside the task's compose stack stays"
}

test_hand_record_needs_proof() {
  local out
  new_case proof
  if worker "$CLEANUP" record container missing 2>/dev/null; then fail "proof: a missing container was recorded"; fi
  if worker "$CLEANUP" record image 'Bad Name' 2>/dev/null; then fail "proof: an invalid image name was recorded"; fi
  if worker "$CLEANUP" record path "$OUTSIDE/missing" 2>/dev/null; then fail "proof: a missing folder was recorded"; fi
  db 'box("swapped", created=now); box("unproven", created=now)'
  worker "$CLEANUP" record container swapped
  db 'drop("container", "swapped"); box("swapped", created=now, Id="d" * 64)'
  mkdir "$OUTSIDE/unproven"
  printf '%s\n' '{"kind": "container", "value": "unproven", "by": "worker"}' '{"kind": "image", "value": "Bad Name", "by": "worker"}' \
    "{\"kind\": \"path\", \"value\": \"$OUTSIDE/unproven\", \"by\": \"worker\"}" >> "$FM_TASK_LEFTOVERS"
  worker docker pull own:1 >/dev/null
  out=$(clean) || fail "proof: an invalid name blocked the cleanup: $out"
  assert_has container swapped "proof: another container with the recorded name was removed"
  assert_has container unproven "proof: a name alone was taken as proof"
  assert_present "$OUTSIDE/unproven" "proof: a path alone was taken as proof"
  assert_lacks image own:1 "proof: an invalid image name blocked the task's image"
  pass "a hand-written record removes only the very object that was recorded"
}

test_hostile_names() {
  local out long id path
  new_case names
  long="${TASK}3"
  db "own = {'fm.home': '$(python3 -c 'import json, sys; print(json.loads(open(sys.argv[1]).readline())["home"])' "$FM_TASK_LEFTOVERS")'}
box('a-3', labels=dict(own, **{'fm.task': '$long'}), created=now); vol('v-3', dict(own, **{'fm.task': '$long'}), created=now)
d['network'].append({'Id': 'n-3', 'Name': 'n-3', 'Labels': dict(own, **{'fm.task': '$long'}), 'Created': now})
box('c-3', labels={'com.docker.compose.project': 'fm-$long-abcdef', 'com.docker.compose.container-number': '1'}, created=now)
box('empty', labels=dict(own, **{'fm.task': ''}), created=now)"
  mkdir -p "/tmp/fm-$TASK" "/tmp/fm-$long" "$OUTSIDE/with space *" "$OUTSIDE/with" "$OUTSIDE/space" "$OUTSIDE/with space star"
  worker docker run -d --name mine base:1 >/dev/null
  worker "$CLEANUP" record path "$OUTSIDE/with space *" || fail "names: record failed"
  for id in '' '../x' 'a b' '*' '.' '..' "$TASK/.." '-x y'; do
    "$CLEANUP" clean "$id" >/dev/null 2>&1
    expect_code 2 "$?" "names: the id '$id' was accepted"
  done
  assert_has container mine "names: a refused id removed something"
  out=$(clean) || fail "names: clean failed: $out"
  assert_lacks container mine "names: the task's container stayed"
  for id in a-3 c-3 empty; do assert_has container "$id" "names: $id of another task was removed"; done
  assert_has volume v-3 "names: a volume of a longer task id was removed"
  assert_has network n-3 "names: a network of a longer task id was removed"
  assert_present "/tmp/fm-$long" "names: the folder of a longer task id was removed"
  rmdir "/tmp/fm-$long"
  assert_absent "$OUTSIDE/with space *" "names: the exact folder stayed"
  for path in with space "with space star"; do assert_present "$OUTSIDE/$path" "names: $path was matched by a wildcard"; done
  assert_no_prune
  pass "prefix, empty, and hostile names never reach another task's objects"
}

test_repositories() {
  local out rc own repo
  new_case repos
  own="/tmp/fm-$TASK"
  mkdir -p "$OUTSIDE/build/a/b/c/d/e" "$own/scratch/trash" "$own/fixture" "$own/unpushed"
  git init -q "$OUTSIDE/build/a/b/c/d/e"
  for repo in "$own/fixture" "$own/unpushed"; do
    git init -q "$repo"
    git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m work || fail "repos: fixture commit failed"
  done
  git -C "$own/unpushed" remote add origin https://example.invalid/x.git
  cp -r "$own/unpushed" "$own/pushed"
  git -C "$own/pushed" update-ref refs/remotes/origin/main HEAD
  worker "$CLEANUP" record path "$OUTSIDE/build"
  out=$(clean); rc=$?
  expect_code 4 "$rc" "repos: teardown is not told to leave the folder: $out"
  assert_present "$OUTSIDE/build/a/b/c/d/e/.git" "repos: a deep repository was removed"
  assert_present "$own/unpushed/.git/HEAD" "repos: a clone with unpushed commits was removed"
  assert_contains "$out" "repository $own/unpushed (has commits that are on no remote)" "repos: the unpushed clone is not reported"
  for repo in scratch fixture pushed; do assert_absent "$own/$repo" "repos: $repo stayed"; done
  rm -rf "$own"
  pass "a deep repository and a clone with unpushed commits are kept and reported"
}

test_allowed_folder_itself_stays() {
  new_case root
  mkdir -p "$OUTSIDE/nested/build"
  printf '%s\n' "$OUTSIDE/nested" >> "$FM_HOME/config/cleanup-roots"
  if worker "$CLEANUP" record path "$OUTSIDE/nested" 2>/dev/null; then fail "root: an allowed folder was recorded"; fi
  worker "$CLEANUP" record path "$OUTSIDE/nested/build" || fail "root: record failed"
  clean >/dev/null || fail "root: clean failed"
  assert_present "$OUTSIDE/nested" "root: an allowed folder was removed"
  assert_absent "$OUTSIDE/nested/build" "root: the folder below it stayed"
  pass "an allowed folder below another one is never removed itself"
}

test_protected_list_travels_with_the_retry() {
  new_case travel
  echo 'shared-mysql*' > "$FM_HOME/config/cleanup-protected"
  worker docker run -d --name shared-mysql-8 base:1 >/dev/null
  touch "$FAKE_DOCKER/down"
  clean >/dev/null
  rm "$FAKE_DOCKER/down" "$FM_HOME/config/cleanup-protected"
  "$CLEANUP" retry >/dev/null || fail "travel: the retry failed"
  assert_has container shared-mysql-8 "travel: a retry from another home forgot the protected list"
  pass "the protected list stays with a queued cleanup"
}

test_declared_compose_name_is_respected() {
  local out
  new_case declared
  printf 'name: captain-stack\nservices: {}\n' > "$WT/compose.yaml"
  out=$(worker docker compose up -d)
  assert_equals "project=" "$out" "declared: a name in the compose file was replaced"
  assert_contains "$(clean)" "compose project captain-stack (not marked as this task's)" "declared: the stack is not reported"
  printf 'services:\n  app:\n    name: inner\n' > "$WT/compose.yaml"
  echo 'COMPOSE_PROJECT_NAME=captain-env' > "$WT/.env"
  assert_equals "project=" "$(worker docker compose up -d)" "declared: a name in .env was replaced"
  rm "$WT/.env"
  assert_contains "$(worker docker compose up -d)" "project=fm-" "declared: a stack with no name of its own was not marked"
  pass "a compose stack that declares its name keeps it"
}

test_removes_its_own_and_nothing_else
test_same_id_in_another_home_is_not_owned
test_shared_images_stay
test_objects_in_use_stay
test_kept_and_protected_objects_stay
test_nameless_volumes_are_remembered
test_recorded_older_object_stays
test_folders
test_dangerous_paths_stay
test_folder_in_use_stays
test_slow_docker_is_retried
test_missing_docker_is_retried
test_marking_command
test_listing_deletes_nothing
test_prepare_without_docker
test_late_retry_spares_newer_objects
test_late_retry_spares_changed_folders
test_retry_ends
test_recreated_service_is_not_the_tasks
test_service_made_by_another_task_stays
test_service_in_a_task_stack_stays
test_hand_record_needs_proof
test_hostile_names
test_repositories
test_allowed_folder_itself_stays
test_protected_list_travels_with_the_retry
test_declared_compose_name_is_respected
