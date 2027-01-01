"""Engine of bin/fm-task-cleanup.sh, whose header owns the contract.

Every removal is by exact name or id, and only for an object that carries the
task's mark or is listed in its manifest. No prune command, wildcard, or
followed symbolic link appears anywhere in this file.
"""

import errno
import fcntl
import fnmatch
import glob
import hashlib
import json
import os
import re
import signal
import stat
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

LABEL_TASK = "fm.task"
LABEL_HOME = "fm.home"
LABEL_KEEP = "fm.keep"
COMPOSE_PROJECT = "com.docker.compose.project"
COMPOSE_NUMBER = "com.docker.compose.container-number"
ANONYMOUS = "com.docker.volume.anonymous"
KINDS = ("path", "container", "volume", "network", "image")
DEFAULT_PROTECTED = ("*llama*", "*osrm*", "*nominatim*", "*agentmemory*", "*runner*", "buildx_*", "*buildkit*")
DEFAULT_ROOTS = ("/tmp", "/var/tmp", "~/.android/avd")
SMALL = 10 * 1000 * 1000
# Mounts many unrelated containers share, so they tell nothing about a service.
COMMON_MOUNTS = ("/var/run", "/run", "/etc", "/dev", "/proc", "/sys", "/tmp/.X11-unix")
COMPOSE_FILES = ("compose.yaml", "compose.yml", "docker-compose.yml", "docker-compose.yaml")
DENIED_TMP = (".*", "tmux-*", "ssh-*", "systemd-*", "dbus-*", "snap*")


def env_seconds(name, default):
    value = os.environ.get(name, "")
    return int(value) if value.isdigit() and int(value) > 0 else default


def home_token(home):
    return hashlib.sha256(os.path.realpath(home).encode()).hexdigest()[:12]


def project_name(task, token):
    slug = re.sub(r"[^a-z0-9_-]", "-", task.lower())
    if slug != task:
        slug += "-" + hashlib.sha256(task.encode()).hexdigest()[:6]
    return "fm-%s-%s" % (slug, token[:6])


def parse_time(text):
    """Epoch seconds of a Docker timestamp, or None when it cannot be read."""
    text = re.sub(r"\.\d+", "", (text or "").strip()).replace("Z", "+00:00")
    try:
        when = datetime.fromisoformat(text)
    except ValueError:
        return None
    if when.tzinfo is None:
        when = when.replace(tzinfo=timezone.utc)
    return when.timestamp() if when.year > 1970 else None


def parse_size(text):
    match = re.match(r"\s*([\d.]+)\s*([kKMGT]?)B", text or "")
    if not match:
        return None
    return int(float(match.group(1)) * 1000 ** " KMGT".index(match.group(2).upper() or " "))


def human(size):
    if size is None:
        return "?"
    value = float(size)
    for unit in ("B", "KB", "MB", "GB"):
        if value < 1000 or unit == "GB":
            return ("%d %s" if unit == "B" else "%.1f %s") % (value, unit)
        value /= 1000


# --- manifest ---------------------------------------------------------------


def read_manifest(path):
    """(header, entries, bad line count); header is None without a usable one."""
    header, entries, bad = None, [], 0
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return None, [], 0
    with os.fdopen(fd, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            if not line.strip():
                continue
            try:
                row = json.loads(line)
                kind = row["kind"]
            except (ValueError, KeyError, TypeError):
                bad += 1
                continue
            refs = row.get("refs", [])
            if kind == "task":
                header = header or row
            elif isinstance(row.get("value"), str) and isinstance(refs, list) and all(isinstance(r, str) for r in refs):
                entries.append(row)
            else:
                bad += 1
    return header, entries, bad


def append_manifest(path, row):
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW)
    try:
        os.write(fd, (json.dumps(row) + "\n").encode())
    finally:
        os.close(fd)


# --- docker -----------------------------------------------------------------


class DockerUnavailable(Exception):
    """Docker is absent, stopped, or too slow: stop asking and retry later."""


def docker_is_local(env=None):
    """True when a plain docker command here reaches this machine's daemon."""
    env = os.environ if env is None else env
    if env.get("DOCKER_HOST") or env.get("DOCKER_CONTEXT"):
        return False
    base = env.get("DOCKER_CONFIG") or os.path.expanduser("~/.docker")
    try:
        with open(os.path.join(base, "config.json"), encoding="utf-8") as handle:
            name = json.load(handle).get("currentContext") or "default"
    except (OSError, ValueError, AttributeError):
        return True
    if name == "default":
        return True
    meta = os.path.join(base, "contexts", "meta", hashlib.sha256(name.encode()).hexdigest(), "meta.json")
    try:
        with open(meta, encoding="utf-8") as handle:
            host = json.load(handle)["Endpoints"]["docker"]["Host"]
    except (OSError, ValueError, KeyError, TypeError):
        return False
    return host.startswith(("unix://", "npipe://"))


class Docker:
    def __init__(self, deadline, binary="docker"):
        self.binary = binary
        self.deadline = deadline
        self.limit = env_seconds("FM_CLEANUP_DOCKER_TIMEOUT", 20)
        self.env = {k: v for k, v in os.environ.items() if k not in ("DOCKER_HOST", "DOCKER_CONTEXT")}

    def run(self, *args):
        bound = min(self.limit, self.deadline - time.monotonic())
        if bound <= 0:
            raise DockerUnavailable("the time limit was reached")
        try:
            child = subprocess.Popen(
                [self.binary, *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, env=self.env, start_new_session=True,
            )
        except OSError as error:
            raise DockerUnavailable("docker is not available (%s)" % error.strerror)
        try:
            out, err = child.communicate(timeout=bound)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except OSError:
                pass
            child.wait()
            raise DockerUnavailable("docker did not answer within %d s" % max(1, bound))
        err = err.decode(errors="replace")
        if child.returncode and re.search(r"cannot connect|daemon running|connection refused|no such host|permission denied while", err, re.I):
            raise DockerUnavailable("the docker service is not reachable")
        return child.returncode, out.decode(errors="replace"), err

    def lines(self, *args):
        code, out, err = self.run(*args)
        if code:
            raise DockerUnavailable("docker %s failed: %s" % (" ".join(args[:2]), first_line(err)))
        return [line for line in out.splitlines() if line.strip()]

    def inspect(self, kind, names):
        """Inspect rows of the named objects; objects already gone are left out."""
        rows = []
        for start in range(0, len(names), 100):
            code, out, err = self.run(kind, "inspect", *names[start:start + 100])
            try:
                rows += json.loads(out or "[]")
            except ValueError:
                raise DockerUnavailable("docker %s inspect gave unreadable output" % kind)
            missing = [line for line in err.splitlines() if line.strip()]
            if code and (not missing or not all(re.search("no such|not found|invalid reference format", line, re.I) for line in missing)):
                raise DockerUnavailable("docker %s inspect failed: %s" % (kind, first_line(err)))
        return rows

    def all(self, kind):
        """Inspect rows of every container, volume, or network there is."""
        if kind == "container":
            return self.inspect(kind, self.lines("ps", "-aq", "--no-trunc"))
        return self.inspect(kind, self.lines(kind, "ls", "-q"))

    def one(self, kind, name):
        rows = self.inspect(kind, [name])
        return rows[0] if rows else None

    def free_space(self):
        """Free bytes where Docker keeps its data, or None when out of sight."""
        code, out, _ = self.run("info", "--format", "{{.DockerRootDir}}")
        try:
            info = os.statvfs(out.strip()) if not code and out.startswith("/") else None
        except OSError:
            return None
        return info.f_bavail * info.f_frsize if info else None

    def sizes(self):
        """Disk use by object. Docker reads every volume for it: minutes, not seconds."""
        found = {}
        self.limit = env_seconds("FM_CLEANUP_SIZE_TIMEOUT", 3600)
        self.deadline = time.monotonic() + self.limit
        code, out, err = self.run("system", "df", "-v", "--format", "{{json .}}")
        try:
            data = json.loads(out) if not code else None
        except ValueError:
            data = None
        if data is None:
            raise DockerUnavailable("docker could not measure: %s" % first_line(err))
        for row in data.get("Images") or []:
            found["image", row.get("ID", "").replace("sha256:", "")[:12]] = parse_size(row.get("UniqueSize"))
        for row in data.get("Containers") or []:
            found["container", row.get("ID", "")[:12]] = parse_size(row.get("Size"))
        for row in data.get("Volumes") or []:
            found["volume", row.get("Name")] = parse_size(row.get("Size"))
        return found


def first_line(text):
    return (text.strip().splitlines() or ["no detail"])[0][:200]


def labels_of(row):
    return (row.get("Labels") if "Labels" in row else (row.get("Config") or {}).get("Labels")) or {}


def container_name(row):
    return (row.get("Name") or row["Id"][:12]).lstrip("/")


def container_volumes(row):
    return [m["Name"] for m in row.get("Mounts") or [] if m.get("Type") == "volume" and m.get("Name")]


def container_mounts(row):
    """Named volumes and host folders that tell which service a container is."""
    found = [v for v in container_volumes(row) if not re.fullmatch(r"[0-9a-f]{64}", v)]
    for mount in row.get("Mounts") or []:
        source = mount.get("Source") or ""
        if mount.get("Type") == "bind" and not any(source == c or source.startswith(c + "/") for c in COMMON_MOUNTS):
            found.append(source)
    return sorted(set(found))


def image_repository(row):
    name = ((row.get("Config") or {}).get("Image") or "").split("@")[0]
    return name[:name.rfind(":")] if ":" in name.rsplit("/", 1)[-1] else name


def is_running(row):
    return bool((row.get("State") or {}).get("Running"))


def identity(kind, row):
    """(what only this very object has, when it was made) of an inspected one.

    A volume has no id, so its creation time stands in for one.
    """
    if kind == "volume":
        return row.get("CreatedAt") or "", row.get("CreatedAt")
    if kind == "image":
        return row["Id"], (row.get("Metadata") or {}).get("LastTagTime")
    return row["Id"], row.get("Created")


def folder_identity(path, info):
    """(identity, creation time or None): an inode number alone is reused."""
    born = birth_time(path, info)
    return "%d:%s" % (info.st_ino, born), born


# --- paths ------------------------------------------------------------------


class Refused(Exception):
    """The path is not one this command may remove."""


class OutOfTime(Exception):
    pass


def overlaps(path, other):
    other = os.path.realpath(other)
    return path == other or path.startswith(other + "/") or other.startswith(path + "/")


def allowed_roots(config):
    home = os.path.realpath(os.path.expanduser("~"))
    roots = []
    for root in list(DEFAULT_ROOTS) + config_lines(config, "cleanup-roots"):
        root = os.path.expanduser(root)
        if not os.path.isabs(root) or not os.path.isdir(root):
            continue
        real = os.path.realpath(root)
        # A root that holds the whole home directory would allow anything in it.
        if real != "/" and not (home + "/").startswith(real + "/") or root in ("/tmp", "/var/tmp"):
            roots.append((os.path.normpath(root), real))
    return roots


def config_lines(config, name):
    try:
        with open(os.path.join(config, name), encoding="utf-8") as handle:
            rows = [line.strip() for line in handle]
    except OSError:
        return []
    return [row for row in rows if row and not row.startswith("#")]


def locate(path, config, protected):
    """(canonical root, components below it) of a removable path, else Refused."""
    if not isinstance(path, str) or not path.startswith("/") or re.search(r"[\x00-\x1f]", path):
        raise Refused("not an absolute path")
    parts = [p for p in path.split("/") if p]
    if ".." in parts or "." in parts:
        raise Refused("the path contains . or ..")
    path = "/" + "/".join(parts)
    for root, real in allowed_roots(config):
        base = next((b for b in (root, real) if path.startswith(b + "/")), None)
        if base is None:
            continue
        rel = path[len(base) + 1:].split("/")
        full = real + "/" + "/".join(rel)
        if real in (os.path.realpath("/tmp"), os.path.realpath("/var/tmp")):
            if any(fnmatch.fnmatchcase(rel[0], pattern) for pattern in DENIED_TMP):
                raise Refused("a system folder")
            if fnmatch.fnmatchcase(rel[0], "claude-*") and len(rel) < 3:
                raise Refused("shared by every agent session")
        for other, why in [(os.path.expanduser("~"), "the home directory")] + protected:
            if other and overlaps(full, other) and not (
                why == "the home directory" and full.startswith(os.path.realpath(other) + "/")
            ):
                raise Refused("overlaps %s" % why)
        if any(r == full or r.startswith(full + "/") for _, r in allowed_roots(config)):
            raise Refused("one of the allowed folders itself")
        return real, rel
    raise Refused("outside the allowed folders")


def open_parent(root, rel):
    """Descriptor of the last component's folder, following no link below root."""
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    device = os.fstat(fd).st_dev
    try:
        for part in rel[:-1]:
            step = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = step
            if os.fstat(fd).st_dev != device:
                raise Refused("on another filesystem")
        info = os.stat(rel[-1], dir_fd=fd, follow_symlinks=False)
        if stat.S_ISLNK(info.st_mode):
            raise Refused("a symbolic link")
        if not (stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode)):
            raise Refused("not a file or folder")
        if info.st_uid != os.geteuid():
            raise Refused("owned by another user")
        if info.st_dev != device:
            raise Refused("on another filesystem")
        return fd, info
    except OSError as error:
        os.close(fd)
        if error.errno in (errno.ELOOP, errno.ENOTDIR):
            raise Refused("a symbolic link is on the path")
        raise
    except Refused:
        os.close(fd)
        raise


class Eraser:
    """Removes one tree through directory descriptors, so a link is never followed."""

    def __init__(self, device, deadline, spared=()):
        self.device = device
        self.deadline = deadline
        self.spared = spared
        self.freed = 0
        self.failed = 0

    def erase(self, parent, name, path):
        if time.monotonic() > self.deadline:
            raise OutOfTime()
        if path in self.spared:
            return
        try:
            info = os.stat(name, dir_fd=parent, follow_symlinks=False)
            if not stat.S_ISDIR(info.st_mode):
                os.unlink(name, dir_fd=parent)
                if info.st_nlink == 1:
                    self.freed += info.st_blocks * 512
                return
            if info.st_dev != self.device:
                self.failed += 1
                return
            try:
                fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            except PermissionError:
                os.chmod(name, 0o700, dir_fd=parent)
                fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
            try:
                if info.st_uid == os.geteuid() and info.st_mode & 0o700 != 0o700:
                    os.fchmod(fd, 0o700)
                for child in os.listdir(fd):
                    self.erase(fd, child, path + "/" + child)
            finally:
                os.close(fd)
            if any(s.startswith(path + "/") for s in self.spared):
                return
            os.rmdir(name, dir_fd=parent)
            self.freed += info.st_blocks * 512
        except FileNotFoundError:
            pass
        except (OSError, RecursionError):
            self.failed += 1


def birth_time(path, info):
    if hasattr(info, "st_birthtime"):
        return int(info.st_birthtime) or None
    try:
        out = subprocess.run(["stat", "-c", "%W", path], capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return None
    return int(out) if out.isdigit() and int(out) > 0 else None


def process_using(path):
    """Pid of a process working in, holding open, or emulating from the path."""
    avd = os.path.basename(path)[:-4] if path.endswith(".avd") else None
    for entry in glob.glob("/proc/[0-9]*"):
        if entry == "/proc/%d" % os.getpid():
            continue
        try:
            links = [entry + "/cwd"] + [entry + "/fd/" + fd for fd in os.listdir(entry + "/fd")]
        except OSError:
            continue
        for link in links:
            try:
                target = os.readlink(link)
            except OSError:
                continue
            if target == path or target.startswith(path + "/"):
                return entry[6:]
        if avd:
            try:
                with open(entry + "/cmdline", "rb") as handle:
                    words = handle.read().decode(errors="replace").split("\0")
            except OSError:
                continue
            if "@" + avd in words or any(a == "-avd" and b == avd for a, b in zip(words, words[1:])):
                return entry[6:]
    return None


def look_through(path, deadline, whole, files_after=None, folders_after=None):
    """(repositories, first entry changed after the given times) of a tree.

    Looks at every level; with whole, refuses a tree it could not read in full.
    """
    def unreadable(error):
        if whole:
            raise Refused("part of it cannot be read")

    repositories = []
    for folder, names, files in os.walk(path, onerror=unreadable):
        if time.monotonic() > deadline:
            raise OutOfTime()
        if ".git" in names or ".git" in files or ("HEAD" in files and "objects" in names and os.path.basename(folder) != ".git"):
            repositories.append(folder)
        if files_after is None:
            continue
        for name, limit in [(f, files_after) for f in files] + [("", folders_after)]:
            try:
                changed = os.lstat(os.path.join(folder, name)).st_ctime
            except FileNotFoundError:
                continue
            if changed > limit:
                return repositories, os.path.join(folder, name)
    return repositories, None


def has_unpushed_work(repository):
    """True for a clone of a remote repository with commits on no remote.

    A repository without a remote host, such as a test fixture, has nowhere to
    push and is scratch.
    """
    base = os.path.join(repository, ".git")
    base = base if os.path.isdir(base) else repository
    try:
        with open(os.path.join(base, "config"), encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError:
        return False
    if not re.search(r"^\s*url\s*=\s*(?!file:)(?:[a-z+]+://|[^/\s:]+:)", text, re.M):
        return False
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    git = ["git", "--git-dir", base, "-c", "core.fsmonitor=false"]
    known = ["--remotes"] + (["FETCH_HEAD"] if os.path.exists(os.path.join(base, "FETCH_HEAD")) else [])
    for known in (known, ["--remotes"]):  # an empty FETCH_HEAD is not a revision
        try:
            head = subprocess.run([*git, "rev-parse", "-q", "--verify", "HEAD"], env=env, capture_output=True, timeout=10)
            own = ["--branches", "--glob=refs/stash"] + (["HEAD"] if head.returncode == 0 else [])
            found = subprocess.run([*git, "rev-list", "-n1", *own, "--not", *known], env=env, capture_output=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            return True
        if found.returncode == 0:
            return bool(found.stdout.strip())
    return True


# --- cleaning ---------------------------------------------------------------


class Report:
    def __init__(self, task):
        self.task = task
        self.removed, self.kept, self.pending = [], [], []
        self.docker_freed = None

    def line(self):
        parts = []
        if self.removed:
            by_kind = {}
            for kind, name, _ in self.removed:
                by_kind.setdefault(kind, []).append(name)
            shown = []
            for kind, names in by_kind.items():
                more = " and %d more" % (len(names) - 4) if len(names) > 4 else ""
                shown.append("%d %s%s (%s%s)" % (len(names), kind, "s" if len(names) > 1 else "", ", ".join(names[:4]), more))
            freed = []
            if "path" in by_kind:
                freed.append(human(sum(size for kind, _, size in self.removed if kind == "path")))
            if set(by_kind) - {"path"}:
                freed.append("docker space not measurable" if self.docker_freed is None else "about %s in docker" % human(self.docker_freed))
            parts.append("removed %s; freed %s" % (", ".join(shown), " and ".join(freed)))
        else:
            parts.append("nothing removed")
        if self.kept:
            parts.append("kept " + ", ".join("%s %s (%s)" % row for row in self.kept))
        if self.pending:
            parts.append("to retry " + ", ".join("%s %s (%s)" % row for row in self.pending))
        return "cleanup %s: %s" % (self.task, "; ".join(parts))


class OtherTasks:
    """What the live tasks of every local home hold, so none of it is removed."""

    def __init__(self, states, own_state, own_task):
        self.paths, self.images, self.volumes, self.ids = [], {}, {}, {}
        for state in states:
            for meta in glob.glob(os.path.join(glob.escape(state), "*.meta")):
                task = os.path.basename(meta)[:-5]
                fields = read_meta(meta)
                self.ids[task] = fields
                if task == own_task and os.path.realpath(state) == os.path.realpath(own_state or ""):
                    continue
                for key in ("worktree", "home", "project", "tasktmp"):
                    if fields.get(key, "").startswith("/"):
                        self.paths.append((fields[key], "task %s" % task))
                _, entries, _ = read_manifest(meta[:-5] + ".leftovers")
                for row in entries:
                    value = str(row.get("value", ""))
                    if row.get("kind") in ("image", "uses-image"):
                        for name in [value] + list(row.get("refs") or []):
                            self.images[name] = task
                    elif row.get("kind") in ("volume", "uses-volume"):
                        self.volumes[value] = task
                    elif row.get("kind") == "path" and value.startswith("/"):
                        self.paths.append((value, "task %s" % task))


def read_meta(path):
    fields = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            for line in handle:
                key, sep, value = line.rstrip("\n").partition("=")
                if sep:
                    fields[key] = value
    except OSError:
        pass
    return fields


class Cleaner:
    def __init__(self, record, config, others, deadline, report, closing):
        self.closing = closing
        self.task, self.token = record["id"], record["home"]
        self.project = project_name(self.task, self.token)
        self.started, self.closed = record["started"], record["closed"]
        self.tried = record.get("tried", self.closed)
        self.own_folder = record.get("own_folder")
        self.entries = record["entries"]
        self.spared = False
        self.config, self.others, self.deadline, self.report = config, others, deadline, report
        self.keep = {(r.get("what"), r.get("value")) for r in self.entries if r.get("kind") == "keep"}
        self.guarded = list(DEFAULT_PROTECTED) + config_lines(config, "cleanup-protected") + record["protected"]

    def of(self, kind):
        return [r for r in self.entries if r.get("kind") == kind and isinstance(r.get("value"), str)]

    def is_protected(self, *names):
        for name in names:
            name = (name or "").lower()
            if name.startswith(self.project):
                name = name[len(self.project):]
            if any(fnmatch.fnmatchcase(name, pattern.lower()) for pattern in self.guarded):
                return True
        return False

    def marked(self, labels):
        return labels.get(LABEL_TASK) == self.task and labels.get(LABEL_HOME) == self.token

    def foreign(self, labels):
        return LABEL_TASK in labels and not self.marked(labels)

    def own(self, labels):
        return self.marked(labels) or labels.get(COMPOSE_PROJECT) == self.project

    def not_its_time(self, text):
        """Why an object made at this time cannot be the task's, or None."""
        when = parse_time(text)
        if when is None:
            return "its age cannot be read"
        if when < self.started:
            return "older than the task"
        # While the task is closing its own last objects are this recent.
        if not self.closing and when > self.closed:
            return "made after the task closed"
        return None

    def not_recorded(self, kind, row, *names):
        """Why a hand-written record does not prove this object, or None."""
        rows = [r for r in self.of(kind) if r["value"] in names]
        if not any(r.get("id") for r in rows):
            return "recorded without proof of which one it is"
        if not any(r.get("id") == identity(kind, row)[0] for r in rows):
            return "not the one the task recorded"
        return None

    def predecessor(self, kind, name, same):
        """Why this name belongs to someone else, or None: an unmarked object
        had it, so the task at most made that one again."""
        for row in self.of("before"):
            if row.get("what") == kind and row["value"] == name and (row.get("start") or row.get("id") != same):
                return "was there before the task made it again"
        return None

    def stand_in(self, row, everything):
        """Name of the vanished or stopped service this container replaces."""
        single = COMPOSE_PROJECT not in labels_of(row)
        for old in self.of("before"):
            if old.get("what") != "container" or old.get("id") == row["Id"]:
                continue
            there = everything.get(old.get("id"))
            if there and (is_running(there) or not old.get("running")):
                continue
            if set(old.get("mounts") or []) & set(container_mounts(row)):
                return old["value"]
            if single and old.get("image") and old["image"] == image_repository(row):
                return old["value"]
        return None

    def keeps(self, kind, name, why):
        self.report.kept.append((kind, name, why))

    def uses_docker(self):
        return any(r.get("kind") in ("docker-used", "container", "volume", "network", "image") for r in self.entries)

    def docker_objects(self):
        docker = Docker(self.deadline)
        if not docker_is_local(docker.env):
            raise DockerUnavailable("the active docker context is not on this machine")
        everything = {row["Id"]: row for row in docker.all("container")}
        before = docker.free_space()
        try:
            self.containers(docker, everything)
            self.networks(docker, everything)
            self.volumes(docker, everything)
            self.images(docker, everything)
        finally:
            if before is not None and any(kind != "path" for kind, _, _ in self.report.removed):
                try:
                    after = docker.free_space()
                    self.report.docker_freed = None if after is None else max(0, after - before)
                except DockerUnavailable:
                    pass

    def remove(self, docker, kind, name, *command):
        code, _, err = docker.run(*command)
        if code == 0:
            self.report.removed.append((kind, name, None))
            return True
        if re.search("no such|not found", err, re.I):
            return True
        if re.search("in use|conflict|active endpoints|is using|being used", err, re.I):
            self.keeps(kind, name, "in use")
        else:
            self.report.pending.append((kind, name, first_line(err)))
        return False

    def containers(self, docker, everything):
        recorded = {r["value"] for r in self.of("container")}
        for name in [container_name(r) for r in everything.values()]:
            if any(r.get("what") == "container" and r["value"] == name for r in self.of("again")):
                self.keeps("container", name, "was there before the task made it again")
        own = {}
        for cid, row in everything.items():
            labels, name = labels_of(row), container_name(row)
            if self.foreign(labels):
                continue
            by_label = self.marked(labels)
            # Compose sets the number only on containers, so an image built by
            # this project cannot hand its label on to someone else's container.
            by_project = labels.get(COMPOSE_PROJECT) == self.project and COMPOSE_NUMBER in labels
            by_record = cid in recorded or name in recorded
            if not (by_label or by_project or by_record):
                continue
            if by_label and not by_project and not by_record:
                image = docker.one("image", row.get("Image", ""))
                if image and LABEL_TASK in labels_of(image):
                    self.keeps("container", name, "its mark comes from its image")
                    continue
            restart = ((row.get("HostConfig") or {}).get("RestartPolicy") or {}).get("Name")
            old = self.stand_in(row, everything)
            why = self.not_its_time(row.get("Created")) or self.predecessor("container", name, cid)
            if not why and not (by_label or by_project):
                why = self.not_recorded("container", row, name, cid)
            if why:
                self.keeps("container", name, why)
            elif old:
                self.keeps("container", name, "takes the place of %s" % old)
            elif labels.get(LABEL_KEEP) or ("container", name) in self.keep or ("container", cid) in self.keep:
                self.keeps("container", name, "the task asked to keep it")
            elif any(key.startswith("com.docker.swarm.") for key in labels):
                self.keeps("container", name, "managed by a service")
            elif self.is_protected(name, (row.get("Config") or {}).get("Image")):
                self.keeps("container", name, "protected shared service")
            elif restart in ("always", "unless-stopped") and not by_record and COMPOSE_PROJECT not in labels:
                self.keeps("container", name, "restarts by itself, like a service")
            else:
                own[cid] = row
        leaving = {}
        for cid, row in own.items():
            name = container_name(row)
            user = next((container_name(o) for i, o in everything.items() if i not in own and leans_on(o, cid, name)), None)
            if user:
                self.keeps("container", name, "used by container %s" % user)
            else:
                leaving[cid] = row
        # Nothing names these volumes once their container is gone, so they are
        # written down first, for this pass and for a retry.
        nameless = sorted({v for row in leaving.values() for v in container_volumes(row)})
        for volume in docker.inspect("volume", nameless) if nameless else []:
            if ANONYMOUS in labels_of(volume):
                self.entries.append({"kind": "volume", "value": volume["Name"], "by": "shim", "id": identity("volume", volume)[0]})
        self.save()
        for cid, row in leaving.items():
            if self.remove(docker, "container", container_name(row), "rm", "-f", cid):
                del everything[cid]

    def named(self, docker, kind):
        names = []
        for key, value in ((LABEL_TASK, self.task), (COMPOSE_PROJECT, self.project)):
            names += docker.lines(kind, "ls", "-q", "--filter", "label=%s=%s" % (key, value))
        return list(dict.fromkeys(names))

    def networks(self, docker, everything):
        recorded = [r["value"] for r in self.of("network")]
        for row in docker.inspect("network", list(dict.fromkeys(self.named(docker, "network") + recorded))):
            labels, name = labels_of(row), row["Name"]
            if self.foreign(labels):
                continue
            why = self.not_its_time(row.get("Created")) or self.predecessor("network", name, row["Id"])
            if not self.own(labels):
                if name not in recorded and row["Id"] not in recorded:
                    continue
                why = why or self.not_recorded("network", row, name, row["Id"])
            if why:
                self.keeps("network", name, why)
                continue
            user = next((
                container_name(c) for c in everything.values()
                if name in ((c.get("NetworkSettings") or {}).get("Networks") or {})
            ), None)
            if name in ("bridge", "host", "none") or self.is_protected(name):
                self.keeps("network", name, "protected shared service")
            elif labels.get(LABEL_KEEP) or ("network", name) in self.keep:
                self.keeps("network", name, "the task asked to keep it")
            elif user:
                self.keeps("network", name, "used by container %s" % user)
            else:
                self.remove(docker, "network", name, "network", "rm", row["Id"])

    def volumes(self, docker, everything):
        recorded = [r["value"] for r in self.of("volume")]
        by_hand = {r["value"] for r in self.of("volume") if r.get("by") != "shim"}
        for row in docker.inspect("volume", list(dict.fromkeys(self.named(docker, "volume") + recorded))):
            labels, name = labels_of(row), row["Name"]
            shown = name[:12] if ANONYMOUS in labels else name
            if self.foreign(labels):
                continue
            why = self.not_its_time(row.get("CreatedAt")) or self.predecessor("volume", name, identity("volume", row)[0])
            if not self.own(labels):
                if name not in by_hand and ANONYMOUS not in labels:
                    continue
                why = why or self.not_recorded("volume", row, name)
            if why:
                self.keeps("volume", shown, why)
                continue
            user = next((container_name(c) for c in everything.values() if name in container_volumes(c)), None)
            if self.is_protected(name):
                self.keeps("volume", shown, "protected shared service")
            elif labels.get(LABEL_KEEP) or ("volume", name) in self.keep:
                self.keeps("volume", shown, "the task asked to keep it")
            elif user:
                self.keeps("volume", shown, "used by container %s" % user)
            elif name in self.others.volumes:
                self.keeps("volume", shown, "used by task %s" % self.others.volumes[name])
            else:
                self.remove(docker, "volume", shown, "volume", "rm", name)

    def images(self, docker, everything):
        owned = {}
        for entry in self.of("image"):
            row = docker.one("image", entry["value"])
            if row is None:
                continue
            tags = [t for t in row.get("RepoTags") or [] if t != "<none>:<none>"]
            tagged = parse_time(identity("image", row)[1])
            if not self.closing and (tagged is None or tagged > self.closed):
                self.keeps("image", entry["value"], "tagged again after the task closed")
                continue
            if entry.get("by") != "shim":
                why = self.not_recorded("image", row, entry["value"]) or self.not_its_time(entry.get("made"))
                if why:
                    self.keeps("image", entry["value"], why)
                    continue
                value = entry["value"]
                refs = [value] + ([value + ":latest"] if ":" not in value.rsplit("/", 1)[-1] else [])
            else:
                refs = list(entry.get("refs") or [])
            owned.setdefault(row["Id"], (tags, []))[1].extend(refs)
        for image, (tags, refs) in owned.items():
            shown = tags[0] if tags else image.replace("sha256:", "")[:12]
            user = next((container_name(c) for c in everything.values() if c.get("Image") == image), None)
            task = next((self.others.images[n] for n in [image] + tags if n in self.others.images), None)
            alien = [t for t in tags if t not in refs]
            if self.is_protected(*tags):
                self.keeps("image", shown, "protected shared service")
            elif any(("image", n) in self.keep for n in [image] + tags):
                self.keeps("image", shown, "the task asked to keep it")
            elif user:
                self.keeps("image", shown, "used by container %s" % user)
            elif task:
                self.keeps("image", shown, "used by task %s" % task)
            elif alien:
                self.keeps("image", shown, "also tagged %s" % alien[0])
            else:
                names = tags or [image]
                gone = all(docker.run("image", "rm", "--no-prune", name)[0] == 0 for name in names[:-1])
                if gone:
                    self.remove(docker, "image", shown, "image", "rm", "--no-prune", names[-1])
                else:
                    self.report.pending.append(("image", shown, "a name could not be removed"))

    def paths(self, others_known):
        rows = {r["value"]: r.get("id") for r in self.of("path")}  # the last record wins
        mine = "/tmp/fm-%s" % self.task
        rows.pop(mine, None)
        if self.own_folder:
            rows[mine] = self.own_folder
        for path, known in rows.items():
            standard = path == mine
            if not os.path.lexists(path):
                continue
            if not others_known and not (standard and self.closing):
                self.report.pending.append(("path", path, "other homes could not be read"))
                continue
            if ("path", path) in self.keep:
                self.keeps("path", path, "the task asked to keep it")
                continue
            try:
                self.erase(path, known, standard)
            except Refused as reason:
                self.keeps("path", path, str(reason))
            except OutOfTime:
                self.report.pending.append(("path", path, "the time limit was reached"))
            except OSError as error:
                self.report.pending.append(("path", path, error.strerror))

    def erase(self, path, known, standard):
        root, rel = locate(path, self.config, self.others.paths)
        full = root + "/" + "/".join(rel)
        parent, info = open_parent(root, rel)
        try:
            same, born = folder_identity(full, info)
            if not (standard and self.closing):
                if not known:
                    raise Refused("recorded without proof of which one it is")
                if known != same:
                    raise Refused("not the one the task left")
            if not standard:
                if born is None:
                    raise Refused("its age cannot be read")
                if born < int(self.started):
                    raise Refused("older than the task")
            # Removing a part of it changed its folders up to the last attempt,
            # but a file never changes unless someone else writes it.
            limits = () if self.closing else (self.closed, self.tried)
            self.spared = self.spared or standard  # until the search has an answer
            repositories, changed = look_through(full, self.deadline, not standard, *limits)
            if changed:
                raise Refused("changed after the task closed: %s" % changed)
            if repositories and not standard:
                raise Refused("contains a git repository")
            spared = {r for r in repositories if has_unpushed_work(r)}
            # At task close the endpoint is gone and its processes were ended;
            # a retry runs later, when the folder may have a new user.
            pid = None if standard and self.closing else process_using(full)
            if pid:
                raise Refused("in use by process %s" % pid)
            now = os.stat(rel[-1], dir_fd=parent, follow_symlinks=False)
            if (now.st_ino, now.st_dev) != (info.st_ino, info.st_dev):
                raise Refused("replaced while it was checked")
            for repository in sorted(spared):
                self.keeps("repository", repository, "has commits that are on no remote")
            self.spared = bool(spared) if standard else self.spared
            eraser = Eraser(info.st_dev, self.deadline, spared)
            try:
                eraser.erase(parent, rel[-1], full)
            finally:
                left = os.path.lexists(full)
                if eraser.freed or not left:
                    self.report.removed.append(("path", path + (" (part)" if left else ""), eraser.freed))
            if left and (eraser.failed or not spared):
                raise Refused("%d entries could not be removed" % max(1, eraser.failed))
        finally:
            os.close(parent)


def leans_on(row, cid, name):
    host = row.get("HostConfig") or {}
    targets = [str(host.get(k) or "") for k in ("NetworkMode", "PidMode", "IpcMode")]
    targets = [t[len("container:"):] for t in targets if t.startswith("container:")]
    targets += [str(v).split(":")[0] for v in host.get("VolumesFrom") or []]
    return any(t == name or (len(t) >= 12 and cid.startswith(t)) for t in targets)


class Locked:
    def __init__(self, folder, wait):
        self.path, self.wait, self.fd = os.path.join(folder, ".lock"), wait, None

    def __enter__(self):
        self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        until = time.monotonic() + self.wait
        while True:
            try:
                fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except OSError:
                if time.monotonic() >= until:
                    return False
                time.sleep(0.2)

    def __exit__(self, *_):
        os.close(self.fd)


def write_json(path, data):
    fd, temporary = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".new-")
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(data, handle)
    os.replace(temporary, path)


def settle(record, queued, options, closing):
    """Clean one task and drop its queued record once nothing is left to retry."""
    report = Report(record["id"])
    deadline = time.monotonic() + env_seconds("FM_CLEANUP_TOTAL_TIMEOUT", 120)
    config, known = options["config"], options["known"]
    others = OtherTasks(options["states"], record["state"], record["id"])
    others.paths += [(p, "firstmate's own files") for p in (options["home"], record["state"], os.path.dirname(os.path.realpath(__file__)))]
    cleaner = Cleaner(record, config, others, deadline, report, closing)
    cleaner.save = lambda: write_json(queued, record)
    if record.get("bad"):
        cleaner.keeps("record", "%d lines" % record["bad"], "unreadable")
    for entry in cleaner.of("foreign-project"):
        cleaner.keeps("compose project", entry["value"], "not marked as this task's")
    docker_done = True
    if cleaner.uses_docker():
        if not known:
            docker_done = False
            report.pending.append(("docker", "objects", "other homes could not be read"))
        else:
            try:
                cleaner.docker_objects()
            except DockerUnavailable as reason:
                report.pending.append(("docker", "objects", str(reason)))
            docker_done = not any(kind != "path" for kind, _, _ in report.pending)
    # Docker may have used up the time; the folders do not depend on it.
    cleaner.deadline = max(deadline, time.monotonic() + 60)
    cleaner.paths(known)
    if report.pending:
        # What was handled is over: the same name later is someone else's.
        late = {value for kind, value, _ in report.pending if kind == "path"}
        record["entries"] = [r for r in record["entries"]
                             if (r["value"] in late if r.get("kind") == "path" else r.get("kind") == "keep" or not docker_done)]
        record["own_folder"] = record["own_folder"] if "/tmp/fm-%s" % record["id"] in late else None
        record["tried"], record["bad"] = time.time(), 0
        record["attempts"] = record.get("attempts", 0) + 1
        record["last_error"] = "; ".join("%s %s: %s" % row for row in report.pending)
        write_json(queued, record)
    else:
        os.unlink(queued)
    return report, cleaner.spared


def command_clean(options, task):
    state = options["state"]
    header, entries, bad = read_manifest(os.path.join(state, task + ".leftovers"))
    token = home_token(options["home"])
    if options["teleported"]:
        print("cleanup %s: nothing removed; the task continues in another home" % task)
        return 0
    if header is None or header.get("id") != task or header.get("home") != token or not isinstance(header.get("started"), (int, float)):
        # Without a trustworthy record only the task's own folder is provably its.
        entries, bad, header = [], 0, {"started": 0}
    try:
        own_folder = folder_identity("/tmp/fm-" + task, os.lstat("/tmp/fm-" + task))[0]
    except OSError:
        own_folder = None
    record = {"id": task, "home": token, "state": state, "started": header["started"], "closed": time.time(),
              "entries": entries, "bad": bad, "own_folder": own_folder,
              "protected": config_lines(options["config"], "cleanup-protected")}
    queue = os.path.join(options["queue"], "cleanup-retry")
    os.makedirs(queue, mode=0o700, exist_ok=True)
    queued = os.path.join(queue, "%s.%d.json" % (task, int(header["started"])))
    # Written before the first removal, so an interrupted cleanup is retried.
    write_json(queued, record)
    with Locked(queue, env_seconds("FM_CLEANUP_LOCK_TIMEOUT", 30)) as held:
        if not held:
            print("cleanup %s: nothing removed; another cleanup is running, to retry at the next heartbeat" % task)
            return 4  # the task's folder was not searched either
        report, spared = settle(record, queued, options, closing=True)
    print(report.line())
    return 4 if spared else 3 if report.pending else 0


def command_retry(options):
    queue = os.path.join(options["queue"], "cleanup-retry")
    if not os.path.isdir(queue):
        return 0
    status = 0
    with Locked(queue, 0) as held:
        if not held:
            return 0
        for queued in sorted(glob.glob(os.path.join(glob.escape(queue), "*.json"))):
            try:
                with open(queued, encoding="utf-8") as handle:
                    record = json.load(handle)
                task = record["id"]
                live = os.path.lexists(os.path.join(record["state"], task + ".meta"))
                waited = time.time() - record["closed"]
                record["own_folder"], record["protected"], record["started"], record["entries"]  # all or none
            except (OSError, ValueError, KeyError, TypeError):
                print("cleanup retry: %s is unreadable" % queued)
                status = 3
                continue
            if live:  # the id is in use, so its marks may name live objects
                continue
            if waited > env_seconds("FM_CLEANUP_RETRY_LIMIT", 3 * 86400):
                os.replace(queued, queued[:-5] + ".gave-up")
                print("cleanup %s: given up after %d h; still there: %s" % (task, waited // 3600, record.get("last_error", "not tried")))
                continue
            report, _ = settle(record, queued, options, closing=False)
            print(report.line())
            if report.pending:
                status = 3
    return status


# --- worker side ------------------------------------------------------------


def command_prepare(options, task, worktree):
    """Create the manifest and, where Docker exists, the marking docker command."""
    state = options["state"]
    manifest = os.path.join(state, task + ".leftovers")
    shims = os.path.join(state, task + ".shims")
    reals = {}
    for name in ("docker", "docker-compose"):
        for folder in os.environ.get("PATH", "").split(os.pathsep):
            found = os.path.join(folder, name)
            if folder and os.access(found, os.X_OK) and os.path.isfile(found) and not os.path.exists(os.path.join(folder, ".fm-task-shims")):
                reals[name] = os.path.abspath(found)
                break
    token = home_token(options["home"])
    header, _, _ = read_manifest(manifest)
    first = header is None or header.get("id") != task
    if first:
        row = {"kind": "task", "id": task, "home": token, "started": int(time.time()), "worktree": os.path.realpath(worktree)}
        fd, temporary = tempfile.mkstemp(dir=state, prefix=".leftovers-")
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(json.dumps(row) + "\n")
        os.replace(temporary, manifest)
    if "docker" not in reals:
        return 0
    os.makedirs(shims, mode=0o700, exist_ok=True)
    with open(os.path.join(shims, ".fm-task-shims"), "w", encoding="utf-8"):
        pass
    engine = os.path.realpath(__file__)
    for name, real in reals.items():
        target = os.path.join(shims, name)
        with open(target + ".new", "w", encoding="utf-8") as handle:
            handle.write(
                "#!/bin/sh\n"
                "# Marks what this task creates; bin/fm-task-cleanup.sh owns it.\n"
                "if [ -r {e} ] && command -v python3 >/dev/null 2>&1; then\n"
                "  exec python3 -I {e} shim {n} {r} {d} {m} \"$@\"\n"
                "fi\nexec {r} \"$@\"\n".format(
                    e=quote(engine), n=name, r=quote(real), d=quote(reals["docker"]), m=quote(manifest))
            )
        os.chmod(target + ".new", 0o700)
        os.replace(target + ".new", target)
    watcher = Shim("docker", reals["docker"], reals["docker"], manifest, [])
    watcher.docker.deadline = time.monotonic() + 5
    try:
        if docker_is_local():
            watcher.see("container", "volume", "network", start=first)
    except DockerUnavailable:
        pass  # the marking command looks again before each change
    return 0


def quote(text):
    return "'" + text.replace("'", "'\"'\"'") + "'"


def command_record(options, verb, kind, value):
    manifest = os.environ.get("FM_TASK_LEFTOVERS", "")
    if not manifest or read_manifest(manifest)[0] is None:
        print("error: this is not a task worker's shell (FM_TASK_LEFTOVERS names no record)", file=sys.stderr)
        return 1
    if kind not in KINDS or not value or value.startswith("-"):
        print("error: use %s %s NAME" % (verb, "|".join(KINDS)), file=sys.stderr)
        return 2
    if kind == "path":
        value = os.path.normpath(os.path.join(os.getcwd(), value))
        if verb == "record":
            try:
                locate(value, options["config"], [])
            except Refused as reason:
                print("error: %s cannot be recorded: %s" % (value, reason), file=sys.stderr)
                return 1
    if verb == "keep":
        append_manifest(manifest, {"kind": "keep", "what": kind, "value": value})
        return 0
    try:
        if kind == "path":
            same, made = folder_identity(value, os.lstat(value))
        elif not docker_is_local():
            raise DockerUnavailable("the active docker context is not on this machine")
        else:
            row = Docker(time.monotonic() + 20).one(kind, value)
            same, made = identity(kind, row) if row else (None, None)
    except (OSError, DockerUnavailable) as reason:
        print("error: %s %s is not recorded: %s" % (kind, value, reason), file=sys.stderr)
        return 1
    if not same:
        print("error: there is no %s %s; record it after creating it" % (kind, value), file=sys.stderr)
        return 1
    append_manifest(manifest, {"kind": kind, "value": value, "by": "worker", "id": same, "made": made})
    return 0


RUN_FLAGS = {"--detach", "--init", "--interactive", "--no-healthcheck", "--oom-kill-disable", "--privileged",
             "--publish-all", "--quiet", "--read-only", "--rm", "--sig-proxy", "--tty", "--disable-content-trust",
             "--use-api-socket", "--help"}
DOCKER_VALUES = {"--config", "-c", "--context", "-H", "--host", "-l", "--log-level", "--tlscacert", "--tlscert", "--tlskey"}
COMPOSE_VALUES = {"-f", "--file", "-p", "--project-name", "--profile", "--env-file", "--project-directory",
                  "--ansi", "--progress", "--parallel", "-H", "--host", "-c", "--context"}


def split_options(args, values):
    """(options as (name, value) pairs, index of the first plain word)."""
    pairs, i = [], 0
    while i < len(args) and args[i].startswith("-") and args[i] != "-":
        name, sep, value = args[i].partition("=")
        if sep:
            pairs.append((name, value))
        elif name in values and i + 1 < len(args):
            i += 1
            pairs.append((name, args[i]))
        elif not name.startswith("--") and name[:2] in values and len(name) > 2:
            pairs.append((name[:2], name[2:]))
        else:
            pairs.append((name, None))
        i += 1
    return pairs, i


def parse_run(args):
    """(named volumes, image, whether a volume driver is chosen, name) of a run."""
    volumes, driver, given, i = [], False, None, 0
    while i < len(args) and args[i].startswith("-"):
        word = args[i]
        i += 1
        if word.startswith("--"):
            name, sep, value = word.partition("=")
            if not sep:
                if name in RUN_FLAGS:
                    continue
                value = args[i] if i < len(args) else ""
                i += 1
        else:
            letters = word[1:].lstrip("diPqt")
            if not letters:
                continue
            name, value = "-" + letters[0], letters[1:].lstrip("=")
            if not value:
                value = args[i] if i < len(args) else ""
                i += 1
        if name in ("-v", "--volume"):
            source = value.split(":")[0]
            if ":" in value and re.match(r"^[A-Za-z0-9][A-Za-z0-9_.-]+$", source):
                volumes.append(source)
        elif name == "--mount":
            fields = dict(f.partition("=")[::2] for f in value.split(","))
            source = fields.get("source") or fields.get("src")
            if fields.get("type", "volume") == "volume" and source and "volume-opt" not in fields and "volume-driver" not in fields:
                volumes.append(source)
        elif name == "--volume-driver":
            driver = True
        elif name == "--name":
            given = value
    return volumes, args[i] if i < len(args) else None, driver, given


def declared_project(files, folder):
    """Project name that the compose files or their .env file give, or None."""
    if not files:
        while True:
            files = [os.path.join(folder, n) for n in COMPOSE_FILES if os.path.isfile(os.path.join(folder, n))]
            if files or folder == os.path.dirname(folder):
                break
            folder = os.path.dirname(folder)
    for path, pattern in [(os.path.join(folder, ".env"), r"^\s*(?:export\s+)?COMPOSE_PROJECT_NAME\s*=\s*[\"']?([^\s\"'#]+)")] + [
            (f, r"^name:\s*[\"']?([^\s\"'#]+)") for f in files]:
        try:
            with open(path, encoding="utf-8", errors="replace") as handle:
                found = re.search(pattern, handle.read(), re.M)
        except OSError:
            continue
        if found:
            return found.group(1)
    return None


class Shim:
    """Marks what one docker call creates, then hands over to the real command."""

    def __init__(self, name, real, docker, manifest, args):
        self.name, self.real, self.args, self.manifest = name, real, args, manifest
        self.header, self.entries, _ = read_manifest(manifest)
        self.docker = Docker(time.monotonic() + 30, docker)
        self.docker.limit = 10
        self.child_env = dict(os.environ)

    def note(self, kind, value, **more):
        row = dict({"kind": kind, "value": value, "by": "shim"}, **more)
        if row not in self.entries:
            append_manifest(self.manifest, row)
            self.entries.append(row)

    def see(self, *kinds, start=False):
        """Write down what is there without this task's mark, before a change.

        A name someone else had stays theirs, even if the task makes it again.
        Someone else includes another task, whose service may have to outlive
        it, and an earlier task with this id.
        """
        mark = (self.header["id"], self.header["home"])
        own = project_name(*mark)
        known = {(r.get("what"), r["value"], r.get("id")) for r in self.entries if r.get("kind") == "before"}
        for kind in kinds:
            for row in self.docker.all(kind):
                labels = labels_of(row)
                name = container_name(row) if kind == "container" else row["Name"]
                same, made = identity(kind, row)
                mine = (labels.get(LABEL_TASK), labels.get(LABEL_HOME)) == mark or labels.get(COMPOSE_PROJECT) == own
                if mine and (parse_time(made) or 0) >= self.header["started"]:
                    continue
                if ANONYMOUS in labels or (kind, name, same) in known:
                    continue
                more = {"start": True} if start else {}
                if kind == "container":
                    more.update(mounts=container_mounts(row), running=is_running(row))
                    # Tasks often run the same test database at the same time, so
                    # an image alone says nothing about another task's container.
                    if LABEL_TASK not in labels or labels.get(LABEL_KEEP):
                        more["image"] = image_repository(row)
                self.note("before", name, what=kind, id=same, **more)

    def plan(self):
        """(arguments to run, callback after it or None)."""
        args = self.args
        if self.header is None or not docker_is_local():
            return args, None
        if self.name == "docker-compose":
            return self.compose(args, 0)
        pairs, at = split_options(args, DOCKER_VALUES)
        if any(name in ("-c", "--context", "-H", "--host") for name, _ in pairs) or at >= len(args):
            return args, None
        word, rest = args[at], args[at + 1:]
        if word == "compose":
            return self.compose(args, at + 1)
        start = at + 1
        if word in ("container", "image", "buildx", "builder") and rest:
            word, start = rest[0], at + 2
        elif word in ("volume", "network"):
            if rest[:1] and rest[0] in ("create", "rm", "remove"):
                self.see(word)
            if rest[:1] == ["create"]:
                self.note("docker-used", "yes")
                return self.labelled(at + 2), None
            return args, None
        rest = args[start:]
        if word in ("run", "create"):
            return self.run(start, rest)
        if word in ("build", "b"):
            return self.build(start, rest)
        if word == "pull":
            _, plain = split_options(rest, {"--platform"})
            return args, self.after_images(rest[plain:plain + 1])
        if word in ("rm", "remove", "stop", "kill", "rename"):
            self.see("container")
        if word in ("rm", "remove"):
            self.remember_volumes([a for a in rest if not a.startswith("-")])
        if word == "tag" and len(rest) == 2:
            return args, self.after_tag(rest[1])
        return args, None

    def labelled(self, at):
        marks = ["--label", "%s=%s" % (LABEL_TASK, self.header["id"]), "--label", "%s=%s" % (LABEL_HOME, self.header["home"])]
        return self.args[:at] + marks + self.args[at:]

    def run(self, start, rest):
        self.note("docker-used", "yes")
        volumes, image, driver, given = parse_run(rest)
        after = None
        # When Docker cannot tell what was there, this fails and nothing is marked.
        self.see("container")
        if any(r.get("what") == "container" and r["value"] == given for r in self.entries if r.get("kind") == "before"):
            # Someone else's service made again: not marked, so not the task's.
            self.note("again", given, what="container")
            return self.args, None
        try:
            for name in volumes:
                if self.docker.one("volume", name) is not None:
                    self.note("uses-volume", name)
                elif not driver:  # what the run would do by itself, plus the mark
                    self.docker.run("volume", "create", "--label", "%s=%s" % (LABEL_TASK, self.header["id"]),
                                    "--label", "%s=%s" % (LABEL_HOME, self.header["home"]), name)
            if image:
                after = self.after_images([image], only_missing=True)
        except DockerUnavailable:
            pass  # the container itself still gets its mark
        return self.labelled(start), after

    def build(self, start, rest):
        tags = []
        for i, word in enumerate(rest):
            if word.startswith("--tag="):
                tags.append(word[6:])
            elif (word == "--tag" or re.match(r"^-[qD]*t$", word)) and i + 1 < len(rest):
                tags.append(rest[i + 1])
            elif re.match(r"^-t.", word):
                tags.append(word[2:].lstrip("="))
        if tags:
            return self.args, self.after_images(tags)
        given = next((rest[i + 1] for i, w in enumerate(rest[:-1]) if w == "--iidfile"), None)
        given = given or next((w[10:] for w in rest if w.startswith("--iidfile=")), None)
        folder = None if given else tempfile.mkdtemp(prefix="fm-iid-")
        path = given or os.path.join(folder, "id")
        before = self.present_images()

        def after():
            try:
                with open(path, encoding="utf-8") as handle:
                    self.own_images([handle.read().strip()], before)
            finally:
                if folder:
                    if os.path.exists(path):
                        os.unlink(path)
                    os.rmdir(folder)

        return self.args if given else self.args[:start] + ["--iidfile", path] + self.args[start:], after

    def present_images(self):
        """Image id by reference, and every id, before the command runs."""
        found = {}
        for line in self.docker.lines("image", "ls", "--no-trunc", "--format", "{{.ID}}\t{{.Repository}}:{{.Tag}}"):
            image, _, ref = line.partition("\t")
            found[ref] = image
            found[image] = image
        return found

    def after_images(self, refs, only_missing=False):
        if not refs:
            return None
        if only_missing:
            row = self.docker.one("image", refs[0])
            if row is not None:
                self.note("uses-image", row["Id"], refs=[refs[0]])
                return None
        before = self.present_images()
        return lambda: self.own_images(refs, before)

    def own_images(self, refs, before):
        """Record images that are new; a name others already had stays theirs."""
        mine = {row["value"] for row in self.entries if row.get("kind") == "image"}
        for ref in refs:
            row = self.docker.one("image", ref) if ref else None
            if row is None:
                continue
            image, tags = row["Id"], row.get("RepoTags") or []
            full = [t for t in tags if t in (ref, ref + ":latest", "docker.io/" + ref) or ref.endswith("/" + t)]
            had = [before[t] for t in full if t in before]
            if (image in before and image not in mine) or any(old not in mine for old in had if old != image):
                self.note("uses-image", image, refs=full)
            else:
                self.note("image", image, refs=full)

    def after_tag(self, ref):
        mine = {row["value"] for row in self.entries if row.get("kind") == "image"}
        before = self.present_images() if mine else {}
        if not mine:
            return None

        def after():
            row = self.docker.one("image", ref)
            if row is not None and row["Id"] in mine:
                self.own_images([ref], before)

        return after

    def remember_volumes(self, names):
        """Keep the names of nameless volumes that a plain rm leaves behind."""
        for row in self.docker.inspect("container", names) if names else []:
            labels = labels_of(row)
            own = project_name(self.header["id"], self.header["home"])
            if labels.get(LABEL_TASK) != self.header["id"] and labels.get(COMPOSE_PROJECT) != own:
                continue
            for volume in self.docker.inspect("volume", container_volumes(row)):
                if ANONYMOUS in labels_of(volume):
                    self.note("volume", volume["Name"], id=identity("volume", volume)[0])

    def compose(self, args, at):
        pairs, used = split_options(args[at:], COMPOSE_VALUES)
        given = dict(pairs)
        chosen = [v for n, v in pairs if n in ("-f", "--file") and v] or [f for f in os.environ.get("COMPOSE_FILE", "").split(":") if f]
        if any(name in given for name in ("-H", "--host", "-c", "--context")):
            return args, None
        word = args[at + used] if at + used < len(args) else ""
        folder = given.get("--project-directory") or (os.path.dirname(chosen[0]) if chosen and chosen[0] != "-" else "") or "."
        folder = os.path.realpath(folder)
        own = project_name(self.header["id"], self.header["home"])
        name = given.get("-p") or given.get("--project-name") or os.environ.get("COMPOSE_PROJECT_NAME") or declared_project(chosen, folder)
        inside = any(folder == base or folder.startswith(base + "/") for base in
                     (self.header.get("worktree") or "/nonexistent", os.path.realpath("/tmp"), os.path.realpath("/var/tmp")))
        if not name and inside:
            name = self.child_env["COMPOSE_PROJECT_NAME"] = own
        creates = word in ("up", "run", "create", "pull", "build")
        if word in ("up", "run", "create", "down", "rm", "stop", "kill"):
            self.see("container", "volume", "network")
        if creates:
            self.note("docker-used", "yes")
            if name != own and word in ("up", "run", "create"):
                self.note("foreign-project", name or folder)
        if name == own and word in ("down", "rm", "up"):
            self.remember_volumes(self.docker.lines("ps", "-aq", "--no-trunc", "--filter", "label=%s=%s" % (COMPOSE_PROJECT, own)))
        if not creates:
            return args, None
        before = self.present_images()

        def after():
            result = subprocess.run([self.real, *args[:at + used], "config", "--images"], env=self.child_env,
                                    stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20)
            self.own_images(sorted(set(result.stdout.split())), before)

        return args, after

    def main(self):
        args, after = self.args, None
        try:
            args, after = self.plan()
        except Exception:  # marking must never stop the worker's own command
            args, after = self.args, None
        if after is None:
            os.execve(self.real, [self.name, *args], self.child_env)
        child = subprocess.Popen([self.name, *args], executable=self.real, env=self.child_env)
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        for number in (signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT):
            signal.signal(number, lambda which, _: child.send_signal(which))
        code = child.wait()
        try:
            self.docker.deadline = time.monotonic() + 30
            after()
        except Exception:
            pass
        return code if code >= 0 else 128 - code


# --- leftovers listing ------------------------------------------------------


class Survey:
    """Read-only list of what carries no usable mark, for a person to judge."""

    def __init__(self, options):
        self.live = OtherTasks(options["states"], None, None).ids
        self.known = set(self.live)
        for state in options["states"]:
            data = os.path.join(os.path.dirname(state), "data")
            try:
                self.known.update(n for n in os.listdir(data) if os.path.exists(os.path.join(data, n, "brief.md")))
            except OSError:
                pass
        self.names = sorted(self.known, key=len, reverse=True)
        self.deadline = time.monotonic() + env_seconds("FM_CLEANUP_TOTAL_TIMEOUT", 60)
        self.rows, self.notes = [], []

    def guess(self, *texts):
        for text in texts:
            for name in self.names:
                if len(name) >= 5 and name in (text or "") and re.search(r"(^|[^A-Za-z0-9])%s($|[^A-Za-z0-9])" % re.escape(name), text):
                    return name
        return None

    def add(self, kind, name, size, when, task, note=""):
        state = "unknown" if not task else "live" if task in self.live else "closed"
        self.rows.append({"kind": kind, "name": name, "bytes": size, "since": int(when) if when else None,
                          "task": task, "state": state, "note": note})

    def docker(self, measure):
        docker = Docker(self.deadline)
        if not docker_is_local(docker.env):
            raise DockerUnavailable("the active docker context is not on this machine")
        containers = docker.inspect("container", docker.lines("ps", "-aq", "--no-trunc"))
        volumes = docker.inspect("volume", docker.lines("volume", "ls", "-q"))
        networks = docker.inspect("network", docker.lines("network", "ls", "-q", "--no-trunc"))
        images = docker.inspect("image", list(dict.fromkeys(docker.lines("image", "ls", "-q", "--no-trunc"))))
        sizes = {("image", row["Id"].replace("sha256:", "")[:12]): row.get("Size") for row in images}
        if measure:
            try:
                sizes = docker.sizes()
            except DockerUnavailable as reason:
                self.notes.append("volumes and containers are not measured: %s" % reason)
        for row in containers:
            labels, name = labels_of(row), container_name(row)
            running = (row.get("State") or {}).get("Running")
            self.add("container", name, sizes.get(("container", row["Id"][:12])), parse_time(row.get("Created")),
                     labels.get(LABEL_TASK) or self.guess(name, labels.get("com.docker.compose.project.working_dir")),
                     "running" if running else "stopped")
        for row in volumes:
            user = next((container_name(c) for c in containers if row["Name"] in container_volumes(c)), None)
            labels = labels_of(row)
            self.add("volume", row["Name"], sizes.get(("volume", row["Name"])), parse_time(row.get("CreatedAt")),
                     labels.get(LABEL_TASK) or self.guess(row["Name"], labels.get(COMPOSE_PROJECT)),
                     "used by %s" % user if user else "unused")
        for row in networks:
            if row["Name"] in ("bridge", "host", "none"):
                continue
            used = any(row["Name"] in ((c.get("NetworkSettings") or {}).get("Networks") or {}) for c in containers)
            labels = labels_of(row)
            self.add("network", row["Name"], 0, parse_time(row.get("Created")),
                     labels.get(LABEL_TASK) or self.guess(row["Name"]), "used" if used else "unused")
        for row in images:
            short = row["Id"].replace("sha256:", "")[:12]
            user = next((container_name(c) for c in containers if c.get("Image") == row["Id"]), None)
            tags = row.get("RepoTags") or []
            self.add("image", tags[0] if tags else short, sizes.get(("image", short)), parse_time(row.get("Created")),
                     self.guess(*tags), "used by %s" % user if user else "unused")

    def folders(self):
        root = os.path.realpath(os.environ.get("FM_CLEANUP_SURVEY_ROOT") or "/tmp")
        found = []
        for name in sorted(os.listdir(root)):
            path = os.path.join(root, name)
            if name.startswith("claude-"):
                found += glob.glob(glob.escape(path) + "/*/*")
            elif not any(fnmatch.fnmatchcase(name, pattern) for pattern in DENIED_TMP):
                found.append(path)
        slugs = {re.sub(r"[^A-Za-z0-9]", "-", f["worktree"]): t for t, f in self.live.items() if f.get("worktree")}
        sessions = self.sessions()
        rows = []
        for path in found:
            try:
                info = os.lstat(path)
            except OSError:
                continue
            if stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid():
                rows.append((path, info.st_mtime))
        # Agent scratch first: it is the bulk, and the measuring time is limited.
        rows.sort(key=lambda r: (not r[0].startswith(root + "/claude-"), r[1]))
        sizes = self.measure([path for path, _ in rows])
        for path, when in rows:
            slug, session = path.split("/")[-2:]
            match = re.match(r"^fm-([^+]+)", session)
            task = match.group(1) if match and match.group(1) in self.known else None
            task = task or sessions.get(session) or self.guess(session)
            self.add("folder", path, sizes.get(path), when, task,
                     "pool copy now held by %s" % slugs[slug] if not task and slug in slugs else "")

    def sessions(self):
        """Task by agent session id and by numbered scratch folder.

        A worker's transcript opens with both its scratch folder and the record
        paths of its task, so its first part links one to the other.
        """
        found = {}
        until = time.monotonic() + 20
        for path in glob.glob(os.path.expanduser("~/.claude/projects/*/*.jsonl")):
            if time.monotonic() > until:
                self.notes.append("not every agent session was read, so some folders show no task")
                break
            try:
                with open(path, "rb") as handle:
                    head = handle.read(200000).decode(errors="replace")
            except OSError:
                continue
            task = re.search(r"/state/([A-Za-z0-9][\w.-]*?)\.(?:inbox|status)\b", head)
            if task:
                found[os.path.basename(path)[:-6]] = task.group(1)
                number = re.search(r"/claude-\d+/s/(\d+)/", head)
                if number:
                    found[number.group(1)] = task.group(1)
        return found

    def measure(self, paths):
        """Bytes on disk by path, for as many paths as the time limit allows."""
        sizes = {}
        until = time.monotonic() + 45
        for start in range(0, len(paths), 200):
            bound = until - time.monotonic()
            if bound <= 0:
                break
            child = subprocess.Popen(["du", "-skx", "--", *paths[start:start + 200]], stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
            try:
                out, _ = child.communicate(timeout=bound)
            except subprocess.TimeoutExpired:
                child.kill()
                out, _ = child.communicate()
            for line in out.decode(errors="replace").splitlines():
                size, _, path = line.partition("\t")
                if size.isdigit():
                    sizes[path] = int(size) * 1024
        return sizes


def command_leftovers(options, as_json, measure):
    survey = Survey(options)
    if not options["known"]:
        survey.notes.append("other homes could not be read: a task shown as closed may be live there")
    try:
        survey.docker(measure)
    except DockerUnavailable as reason:
        survey.notes.append("docker objects are not listed: %s" % reason)
    survey.folders()
    survey.rows.sort(key=lambda r: -(r["bytes"] or 0))
    pending = []
    for queued in glob.glob(os.path.join(glob.escape(options["queue"]), "cleanup-retry", "*.json")):
        try:
            with open(queued, encoding="utf-8") as handle:
                row = json.load(handle)
            pending.append({"task": row["id"], "attempts": row.get("attempts", 0), "error": row.get("last_error", "not tried yet")})
        except (OSError, ValueError, KeyError):
            pending.append({"task": queued, "attempts": 0, "error": "unreadable"})
    if as_json:
        print(json.dumps({"leftovers": survey.rows, "waiting": pending, "notes": survey.notes}, indent=1))
        return 0
    print("%-10s %10s %8s %-8s %-28s %s" % ("KIND", "SIZE", "AGE", "TASK IS", "PROBABLE TASK", "NAME"))
    for path in sorted(glob.glob(os.path.join(glob.escape(options["queue"]), "cleanup-retry", "*.gave-up"))):
        survey.notes.append("given up, still there: %s" % path)
    if not config_lines(options["config"], "cleanup-protected"):
        survey.notes.append("config/cleanup-protected lists no service of this machine; docs/configuration.md says what belongs there")
    small = [r for r in survey.rows if r["kind"] == "folder" and r["bytes"] is not None and r["bytes"] < SMALL]
    unmeasured = [r for r in survey.rows if r["kind"] == "folder" and r["bytes"] is None]
    for row in survey.rows:
        if row in small or row in unmeasured:
            continue
        age = "%d d" % ((time.time() - row["since"]) // 86400) if row["since"] else "?"
        print("%-10s %10s %8s %-8s %-28s %s%s" % (row["kind"], human(row["bytes"]), age, row["state"], row["task"] or "-",
                                                 row["name"], " [%s]" % row["note"] if row["note"] else ""))
    if small:
        print("folders under %s: %d, %s in all (--json lists them)" % (human(SMALL), len(small), human(sum(r["bytes"] for r in small))))
    if unmeasured:
        print("folders not measured within the time limit: %d (--json lists them)" % len(unmeasured))
    for row in pending:
        print("waiting for retry: task %s, %d attempts, %s" % (row["task"], row["attempts"], row["error"]))
    for note in survey.notes:
        print("note: " + note)
    if not measure:
        print("note: image sizes include layers shared with other images; --sizes measures volumes and containers too, which can take many minutes")
    print("Nothing was deleted.")
    return 0


def main(argv):
    if argv[:1] == ["shim"]:
        return Shim(argv[1], argv[2], argv[3], argv[4], argv[5:]).main()
    env = os.environ
    options = {
        "home": env["FM_CLEANUP_HOME"], "state": env["FM_CLEANUP_STATE"], "config": env["FM_CLEANUP_CONFIG"],
        "queue": env.get("FM_CLEANUP_QUEUE_STATE") or env["FM_CLEANUP_STATE"],
        "states": [s for s in env.get("FM_CLEANUP_STATES", "").split("\n") if s],
        "known": env.get("FM_CLEANUP_STATES_KNOWN") == "1", "teleported": "--teleported" in argv,
    }
    command = argv[0]
    if command == "prepare":
        return command_prepare(options, argv[1], argv[2])
    if command in ("record", "keep"):
        return command_record(options, command, argv[1], argv[2])
    if command == "clean":
        return command_clean(options, argv[1])
    if command == "retry":
        return command_retry(options)
    return command_leftovers(options, "--json" in argv, "--sizes" in argv)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
