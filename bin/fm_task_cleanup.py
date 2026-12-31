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
            if code and (not missing or not all(re.search("no such|not found", line, re.I) for line in missing)):
                raise DockerUnavailable("docker %s inspect failed: %s" % (kind, first_line(err)))
        return rows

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

    def __init__(self, device, deadline):
        self.device = device
        self.deadline = deadline
        self.freed = 0
        self.failed = 0

    def erase(self, parent, name):
        if time.monotonic() > self.deadline:
            raise OutOfTime()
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
                    self.erase(fd, child)
            finally:
                os.close(fd)
            os.rmdir(name, dir_fd=parent)
            self.freed += info.st_blocks * 512
        except FileNotFoundError:
            pass
        except (OSError, RecursionError):
            self.failed += 1


def birth_time(path):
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


def holds_repository(path):
    base = path.count("/")
    for folder, names, files in os.walk(path):
        if ".git" in names or ".git" in files or ("HEAD" in files and "objects" in names):
            return True
        if folder.count("/") - base >= 3:
            names[:] = []
    return False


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
        self.started = record["started"]
        self.entries = record["entries"]
        self.config, self.others, self.deadline, self.report = config, others, deadline, report
        self.keep = {(r.get("what"), r.get("value")) for r in self.entries if r.get("kind") == "keep"}
        self.guarded = list(DEFAULT_PROTECTED) + config_lines(config, "cleanup-protected")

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

    def since_start(self, text):
        when = parse_time(text)
        return when is not None and when >= self.started

    def keeps(self, kind, name, why):
        self.report.kept.append((kind, name, why))

    def uses_docker(self):
        return any(r.get("kind") in ("docker-used", "container", "volume", "network", "image") for r in self.entries)

    def docker_objects(self):
        docker = Docker(self.deadline)
        if not docker_is_local(docker.env):
            raise DockerUnavailable("the active docker context is not on this machine")
        everything = {row["Id"]: row for row in docker.inspect("container", docker.lines("ps", "-aq", "--no-trunc"))}
        before = docker.free_space()
        try:
            anonymous = self.containers(docker, everything)
            self.networks(docker, everything)
            self.volumes(docker, everything, anonymous)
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
            if by_record and not (by_label or by_project) and not self.since_start(row.get("Created")):
                self.keeps("container", name, "older than the task")
            elif labels.get(LABEL_KEEP) or ("container", name) in self.keep or ("container", cid) in self.keep:
                self.keeps("container", name, "the task asked to keep it")
            elif any(key.startswith("com.docker.swarm.") for key in labels):
                self.keeps("container", name, "managed by a service")
            elif self.is_protected(name, (row.get("Config") or {}).get("Image")):
                self.keeps("container", name, "protected shared service")
            else:
                own[cid] = row
        anonymous = set()
        for cid, row in own.items():
            name = container_name(row)
            user = next((container_name(o) for i, o in everything.items() if i not in own and leans_on(o, cid, name)), None)
            if user:
                self.keeps("container", name, "used by container %s" % user)
                continue
            volumes = container_volumes(row)
            if self.remove(docker, "container", name, "rm", "-f", "-v", cid):
                anonymous.update(volumes)
                everything[cid] = None
        for cid in [i for i, row in everything.items() if row is None]:
            del everything[cid]
        return anonymous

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
            if not (self.marked(labels) or labels.get(COMPOSE_PROJECT) == self.project):
                if name not in recorded and row["Id"] not in recorded:
                    continue
                if not self.since_start(row.get("Created")):
                    self.keeps("network", name, "older than the task")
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

    def volumes(self, docker, everything, anonymous):
        recorded = {r["value"]: r for r in self.of("volume")}
        names = list(dict.fromkeys(self.named(docker, "volume") + list(recorded) + sorted(anonymous)))
        present = {row["Name"]: row for row in docker.inspect("volume", names)}
        for name in names:
            row = present.get(name)
            if row is None:
                if name in anonymous:  # removed together with its container
                    self.report.removed.append(("volume", name[:12], None))
                continue
            labels, shown = labels_of(row), name[:12] if ANONYMOUS in labels_of(row) else name
            if self.foreign(labels):
                continue
            if not (self.marked(labels) or labels.get(COMPOSE_PROJECT) == self.project):
                entry = recorded.get(name)
                if entry is None:
                    # Seen only as a mount of a removed container: a named volume
                    # without the mark existed before, so it is not this task's.
                    if ANONYMOUS not in labels:
                        continue
                elif entry.get("by") == "shim" and ANONYMOUS not in labels:
                    continue
                if not self.since_start(row.get("CreatedAt")):
                    self.keeps("volume", shown, "older than the task")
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
            if entry.get("by") != "shim":
                if not self.since_start((row.get("Metadata") or {}).get("LastTagTime")):
                    self.keeps("image", entry["value"], "older than the task")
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
        rows = [(r["value"], False) for r in self.of("path")]
        rows.append(("/tmp/fm-%s" % self.task, True))
        for path, standard in dict(rows).items():
            if not os.path.lexists(path):
                continue
            if not others_known and not (standard and self.closing):
                self.report.pending.append(("path", path, "other homes could not be read"))
                continue
            if ("path", path) in self.keep:
                self.keeps("path", path, "the task asked to keep it")
                continue
            try:
                self.erase(path, standard)
            except Refused as reason:
                self.keeps("path", path, str(reason))
            except OutOfTime:
                self.report.pending.append(("path", path, "the time limit was reached"))
            except OSError as error:
                self.report.pending.append(("path", path, error.strerror))

    def erase(self, path, standard):
        root, rel = locate(path, self.config, self.others.paths)
        full = root + "/" + "/".join(rel)
        parent, info = open_parent(root, rel)
        try:
            if not standard:
                born = birth_time(full)
                if born is not None and born < int(self.started):
                    raise Refused("older than the task")
                if holds_repository(full):
                    raise Refused("contains a git repository")
            # At task close the endpoint is gone and its processes were ended;
            # a retry runs later, when the folder may have a new user.
            pid = None if standard and self.closing else process_using(full)
            if pid:
                raise Refused("in use by process %s" % pid)
            eraser = Eraser(info.st_dev, self.deadline)
            try:
                eraser.erase(parent, rel[-1])
            finally:
                left = os.path.lexists(full)
                if eraser.freed or not left:
                    self.report.removed.append(("path", path + (" (part)" if left else ""), eraser.freed))
            if left:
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
    if record.get("bad"):
        cleaner.keeps("record", "%d lines" % record["bad"], "unreadable")
    for entry in cleaner.of("foreign-project"):
        cleaner.keeps("compose project", entry["value"], "not marked as this task's")
    if cleaner.uses_docker():
        if not known:
            report.pending.append(("docker", "objects", "other homes could not be read"))
        else:
            try:
                cleaner.docker_objects()
            except DockerUnavailable as reason:
                report.pending.append(("docker", "objects", str(reason)))
    cleaner.paths(known)
    if report.pending:
        record["attempts"] = record.get("attempts", 0) + 1
        record["last_error"] = "; ".join("%s %s: %s" % row for row in report.pending)
        write_json(queued, record)
    else:
        os.unlink(queued)
    return report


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
    record = {"id": task, "home": token, "state": state, "started": header["started"], "entries": entries, "bad": bad}
    queue = os.path.join(options["queue"], "cleanup-retry")
    os.makedirs(queue, mode=0o700, exist_ok=True)
    queued = os.path.join(queue, "%s.%d.json" % (task, int(header["started"])))
    # Written before the first removal, so an interrupted cleanup is retried.
    write_json(queued, record)
    with Locked(queue, 30) as held:
        if not held:
            print("cleanup %s: nothing removed; another cleanup is running, to retry at the next heartbeat" % task)
            return 3
        report = settle(record, queued, options, closing=True)
    print(report.line())
    return 3 if report.pending else 0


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
            except (OSError, ValueError, KeyError, TypeError):
                print("cleanup retry: %s is unreadable" % queued)
                status = 3
                continue
            if live:  # the id is in use, so its marks may name live objects
                continue
            report = settle(record, queued, options, closing=False)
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
    if header is None or header.get("id") != task:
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
    else:
        append_manifest(manifest, {"kind": kind, "value": value, "by": "worker"})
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
    """(named volumes, image, whether a volume driver is chosen) of a run."""
    volumes, driver, i = [], False, 0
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
    return volumes, args[i] if i < len(args) else None, driver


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
        if word == "rm":
            self.remember_volumes([a for a in rest if not a.startswith("-")])
        if word == "tag" and len(rest) == 2:
            return args, self.after_tag(rest[1])
        return args, None

    def labelled(self, at):
        marks = ["--label", "%s=%s" % (LABEL_TASK, self.header["id"]), "--label", "%s=%s" % (LABEL_HOME, self.header["home"])]
        return self.args[:at] + marks + self.args[at:]

    def run(self, start, rest):
        self.note("docker-used", "yes")
        volumes, image, driver = parse_run(rest)
        after = None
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
                    self.note("volume", volume["Name"])

    def compose(self, args, at):
        pairs, used = split_options(args[at:], COMPOSE_VALUES)
        given = dict(pairs)
        if any(name in given for name in ("-H", "--host", "-c", "--context")):
            return args, None
        word = args[at + used] if at + used < len(args) else ""
        files = given.get("-f") or given.get("--file") or os.environ.get("COMPOSE_FILE", "").split(":")[0]
        folder = given.get("--project-directory") or (os.path.dirname(files) if files and files != "-" else "") or "."
        folder = os.path.realpath(folder)
        own = project_name(self.header["id"], self.header["home"])
        name = given.get("-p") or given.get("--project-name") or os.environ.get("COMPOSE_PROJECT_NAME")
        inside = any(folder == base or folder.startswith(base + "/") for base in
                     (self.header.get("worktree") or "/nonexistent", os.path.realpath("/tmp"), os.path.realpath("/var/tmp")))
        if not name and inside:
            name = self.child_env["COMPOSE_PROJECT_NAME"] = own
        creates = word in ("up", "run", "create", "pull", "build")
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
