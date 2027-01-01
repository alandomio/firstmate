#!/usr/bin/env bash
# fm-task-cleanup.sh - remove what one finished task left on this machine:
# Docker containers, volumes, networks, and images, and temporary folders.
#
# This header owns the ownership marks, the manifest, the removal rules, and the
# commands; bin/fm_task_cleanup.py is the engine.
#
# Usage:
#   fm-task-cleanup.sh prepare <task-id> <worktree>
#       Called by bin/fm-spawn.sh before launch. Creates the manifest and, where
#       Docker is installed, the marking docker and docker-compose commands.
#   fm-task-cleanup.sh record path|container|volume|network|image <name>
#   fm-task-cleanup.sh keep path|container|volume|network|image <name>
#       Called by a worker from its own shell. record adds something the task
#       made that could not be marked by itself: it must exist, because its
#       identity is written down, and is recorded again if it is made again.
#       keep protects something that must outlive the task.
#   fm-task-cleanup.sh clean <task-id> [--teleported]
#       Called by bin/fm-teardown.sh once the landed-work checks have passed and
#       the endpoint is closed. Prints one line: what was removed, the space
#       freed, what was kept and why, and what is still to retry. Exits 3 when
#       something is to be retried, and 4 when the caller must also leave
#       /tmp/fm-<id> alone: it holds a clone with commits on no remote, or could
#       not be searched for one, in time or because another cleanup was running.
#       --teleported removes nothing, because the task goes on in another home.
#   fm-task-cleanup.sh retry
#       Repeats the unfinished cleanups in state/cleanup-retry/. bin/fm-watch.sh
#       starts it at every heartbeat that finds one. After
#       FM_CLEANUP_RETRY_LIMIT seconds (default 259200, three days) it gives up:
#       the file is renamed to .gave-up and the leftovers command names it.
#   fm-task-cleanup.sh leftovers [--json] [--sizes]
#       Read-only. Lists containers, volumes, networks, images, and temporary
#       folders with size, age, probable task, and whether that task is live or
#       closed, plus the cleanups still waiting. It deletes nothing.
#       --sizes also has Docker measure volumes and containers, up to
#       FM_CLEANUP_SIZE_TIMEOUT seconds (default 3600): Docker reads every volume
#       for it, so it can load the disk for many minutes.
#
# Marks. A worker's PATH starts with state/<id>.shims/, whose docker command
# hands every call to the real one after adding what makes ownership provable:
#   - containers, volumes, and networks get the labels fm.task=<id> and
#     fm.home=<first 12 hex digits of the SHA-256 of the home path>; a volume
#     first named by "docker run -v" is created with them;
#   - a compose stack in the task's worktree or a temporary folder, with no
#     project name given by -p, the environment, .env, or the compose file, gets
#     a project name unique to the task. This holds for every compose command, so
#     exec, logs, or down there reach the task's own stack; -p <name> reaches
#     another one;
#   - an image that a build, pull, run, or compose brings in goes to the manifest
#     by id, never by label, so a published image carries no mark; an image, or a
#     name, that was there before is recorded as used, not as made;
#   - nameless volumes of a container removed without -v go to the manifest;
#   - containers, volumes, and networks that exist at launch without this task's
#     mark, including another task's and those of an earlier task with this id, and
#     again before each call that creates, stops, or removes one, are written
#     down as someone else's. A container run again under such a name gets no
#     mark: it is a service the task updated, not one it made.
# A call aimed at another host or context passes through untouched, and a failure
# while marking never stops the call. A compose stack elsewhere or with an
# explicit project name is not marked, and the report says so. The absolute path
# of docker and the Docker API skip the marking: use record for those.
# Claude workers get CLAUDE_CODE_TMPDIR=/tmp/fm-<id>, so the agent's own scratch
# folders sit inside the one folder that belongs to the task.
#
# Manifest: state/<id>.leftovers, one JSON object per line, first the task's id,
# home, start time, and worktree. Workers write it only through record and keep.
# A recorded object is known by its id, a volume by its creation time, a path by
# its inode and creation time.
#
# Removal rules. Each object is removed alone, by exact id, name, or path; no
# prune command and no wildcard is ever used. Ownership is proved again at every
# removal, first attempt or retry. Kept, with the reason reported:
#   - an object older than the task, of unknown age, or made after the task
#     closed; a recorded one that is no longer the same object; a folder in which
#     anything changed after the task closed;
#   - a container, volume, or network whose name someone else's object had before
#     the task made its own; a container that took over the mounts, or outside
#     compose the image, of someone else's container that is now gone or stopped;
#     a container outside compose that restarts by itself, unless recorded;
#   - anything a remaining container uses, an image or volume another live task
#     of any local home uses, and an image that also has a name this task did not
#     give it;
#   - whatever carries the label fm.keep or a keep record;
#   - names matching a built-in list of shared services (llama, osrm, nominatim,
#     agentmemory, runners, buildx builders) or a pattern in the optional
#     config/cleanup-protected (one shell pattern per line, # comments), where a
#     home lists its shared databases. The list as it was at the close stays
#     with a queued cleanup;
#   - build cache, which Docker cannot attribute to a task;
#   - a path outside /tmp, /var/tmp, ~/.android/avd, and the folders listed in
#     the optional config/cleanup-roots; one of those folders itself; a path
#     reached through a symbolic link, on another filesystem, owned by another
#     user, in use by a process, holding a Git repository at any depth, or
#     overlapping the home directory, this home, or another live task;
#   - inside /tmp/fm-<id>, each clone of a remote repository with commits on no
#     remote; the rest of that folder goes.
# The task's own running containers are stopped and removed.
#
# Limits: FM_CLEANUP_LOCK_TIMEOUT (default 30) seconds to wait for another
# cleanup of this home, FM_CLEANUP_DOCKER_TIMEOUT (default 20) for each docker
# call, and FM_CLEANUP_TOTAL_TIMEOUT (default 120) for the Docker part of one
# task; its folders get at least 60 more. When Docker is absent, stopped, or too
# slow, its client is killed and the Docker part waits for a retry; a task that
# never created anything with Docker does not call it at all. A retry skips a task
# whose id is live again. A home whose sibling homes cannot be read removes only
# the task's own temporary folder and retries the rest.
#
# Environment: FM_HOME and the FM_*_OVERRIDE variables resolve the home as in the
# other bin/ scripts. FM_TASK_LEFTOVERS, exported to workers, names the manifest.
# FM_CLEANUP_SURVEY_ROOT replaces /tmp as the folder leftovers lists, for tests.
# FM_CLEANUP_QUEUE_STATE holds retries in another state directory, for a home
# that is being removed.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}
usage_error() {
  echo "error: invalid request; see fm-task-cleanup.sh --help" >&2
  exit 2
}

need_states=0
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  prepare|record|keep) [ "$#" -eq 3 ] || usage_error ;;
  clean)
    [ "$#" -eq 2 ] || { [ "$#" -eq 3 ] && [ "$3" = --teleported ]; } || usage_error
    need_states=1
    ;;
  retry) [ "$#" -eq 1 ] || usage_error; need_states=1 ;;
  leftovers)
    need_states=1
    for arg in "${@:2}"; do
      case "$arg" in --json|--sizes) ;; *) usage_error ;; esac
    done
    ;;
  *) usage_error ;;
esac
case "$1" in
  prepare|clean)
    # shellcheck source=bin/fm-pr-lib.sh
    . "$SCRIPT_DIR/fm-pr-lib.sh"
    fm_task_id_path_safe "$2" || usage_error
    ;;
esac
command -v python3 >/dev/null 2>&1 || {
  echo "error: task cleanup needs python3; nothing was changed" >&2
  exit 1
}

FM_CLEANUP_STATES=$STATE
FM_CLEANUP_STATES_KNOWN=0
if [ "$need_states" = 1 ]; then
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-secondmate-registry-lib.sh
  . "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
  if fm_local_firstmate_state_dirs "$STATE"; then
    FM_CLEANUP_STATES=$(printf '%s\n' "${FM_LOCAL_FIRSTMATE_STATES[@]}")
    FM_CLEANUP_STATES_KNOWN=1
  fi
fi
export FM_CLEANUP_HOME=$FM_HOME FM_CLEANUP_STATE=$STATE FM_CLEANUP_CONFIG=$CONFIG
export FM_CLEANUP_STATES FM_CLEANUP_STATES_KNOWN
exec python3 -I "$SCRIPT_DIR/fm_task_cleanup.py" "$@"
