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
  : > "$FAKE_DOCKER/calls"
  "$CLEANUP" prepare "$TASK" "$WT" || fail "$1: prepare failed"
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

worker() { (cd "$WT" && PATH="$SHIMS:$PATH" "$@"); }
clean() { "$CLEANUP" clean "$TASK" 2>&1; }

# db <python statement over d>: change the pretend Docker's objects.
db() {
  python3 - "$FAKE_DOCKER/state.json" "$1" <<'PY'
import json, sys
path, code = sys.argv[1:]
d = json.load(open(path))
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
