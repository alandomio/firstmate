"""Implementation of bin/fm-task-feed.sh, which owns the commands and config.

Nothing here calls a model. drain imports mcp when it has a card to ingest;
every other command uses the standard library only.
"""

import asyncio
import datetime as dt
import fcntl
import fnmatch
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import time

REPORT_HEAD, REPORT_TAIL = 45000, 15000
CARD_MAX = 4000
RETRY_AFTER = 1800
REALERT_AFTER = 86400
MAX_CONSECUTIVE_FAILURES = 3
MATERIAL_FILES = ("portolano.md", "report.md", "brief.md")
NEEDS_CARD_EVERY = 86400
BUILTIN_REDACTIONS = (
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|\Z)",
    r"\b(?:sk|pk|rk)-[A-Za-z0-9_-]{16,}",
    r"\b(?:ghp|gho|ghs|github_pat|glpat|xox[abprs])[-_][A-Za-z0-9_-]{16,}",
    r"\bAKIA[0-9A-Z]{16}\b",
    r"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]+",
    r"(?i)\b(?:password|passwd|pwd|secret|token|api[_-]?key)\b\s*[=:]\s*[^\s,;`]+",
    r"(?i)\bbearer\s+[A-Za-z0-9._~+/-]{16,}=*",
    r"://[^/\s:@]+:[^/\s@]+@",
    r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b",
    r"\b[A-Z]{6}\d{2}[A-Z]\d{2}[A-Z]\d{3}[A-Z]\b",
)


class Home:
    def __init__(self):
        root = os.environ.get("FM_ROOT_OVERRIDE") or os.path.dirname(
            os.path.dirname(os.path.abspath(__file__)))
        self.path = os.environ.get("FM_HOME") or root
        self.state = os.environ.get("FM_STATE_OVERRIDE") or os.path.join(self.path, "state")
        self.data = os.environ.get("FM_DATA_OVERRIDE") or os.path.join(self.path, "data")
        config_dir = os.environ.get("FM_CONFIG_OVERRIDE") or os.path.join(self.path, "config")
        self.config_file = os.path.join(config_dir, "task-feed.json")
        self.dir = os.path.join(self.data, "task-feed")
        self.queue = os.path.join(self.dir, "queue")
        self.ledger = os.path.join(self.dir, "fed.jsonl")
        self.failures = os.path.join(self.dir, "failures.json")
        self.alerts = os.path.join(self.dir, "alerts")
        self.cards = os.path.join(self.dir, "cards")
        self.nagged = os.path.join(self.dir, "needs-card.stamp")

    def config(self):
        with open(self.config_file, encoding="utf-8") as handle:
            return json.load(handle)


def read(path, default=""):
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            return handle.read()
    except OSError:
        return default


def write_json(path, value):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    temporary = f"{path}.{os.getpid()}.tmp"
    with open(temporary, "w", encoding="utf-8") as handle:
        json.dump(value, handle, ensure_ascii=False, indent=1)
    os.replace(temporary, path)


def read_json(path, default):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return default


def ledger_entries(home):
    entries = {}
    for line in read(home.ledger).splitlines():
        try:
            entry = json.loads(line)
            entries[entry["key"]] = entry
        except (ValueError, KeyError):
            continue
    return entries


def home_label(path):
    return read(os.path.join(path, ".fm-secondmate-home")).strip() or "main"


def local_homes(home):
    """This home plus every secondmate home on this machine, as (label, data, state)."""
    homes = [(home_label(home.path), home.data, home.state)]
    for line in read(os.path.join(home.data, "secondmates.md")).splitlines():
        found = re.match(r"- (\S+) - .*\((?P<fields>(?:host|home):.*)\)\s*$", line)
        if not found or "host:" in found["fields"].split("scope:")[0]:
            continue
        path = re.search(r"home: ([^;)]+)", found["fields"])
        if path and os.path.isdir(path[1].strip()):
            path = path[1].strip()
            homes.append((found[1], os.path.join(path, "data"), os.path.join(path, "state")))
    return homes


def entry_name(key):
    return key.replace("/", "~") + ".json"


def excluded(task, config):
    return any(fnmatch.fnmatch(task, pattern) for pattern in config.get("exclude", []))


def clip(text):
    if len(text) <= REPORT_HEAD + REPORT_TAIL:
        return text
    return text[:REPORT_HEAD] + "\n\n[... parte centrale omessa ...]\n\n" + text[-REPORT_TAIL:]


def well_formed(path):
    """A task-card skill card at path, or "" when absent or malformed."""
    text = read(path).strip()
    return text if len(re.findall(r"^## ", text, re.M)) >= 4 else ""


def card_path(home, key):
    """Where a card written after the task ended goes."""
    return os.path.join(home.cards, entry_name(key)[:-len(".json")] + ".md")


def card_of(home, entry, homes):
    """The entry's card: written later, captured, or in its own home's task directory."""
    data = next((data for label, data, _ in homes if label == entry["label"]), None)
    return (well_formed(card_path(home, entry["key"])) or entry.get("card")
            or (well_formed(os.path.join(data, entry["id"], "portolano.md")) if data else ""))


def card_field(card, name):
    found = re.search(rf"^{name}:[ \t]*(.+)$", card, re.M)
    return found[1].strip() if found else ""


def captain_intent(brief):
    found = re.search(r"^#+ (?:Captain's intent|Task)\s*$(.*?)(?=^# |^## Firstmate spec|\Z)",
                      brief, re.M | re.S)
    return (found[1].strip() if found else brief.strip())[:6000]


def build_entry(label, task, data, state, backlog_note=""):
    meta = dict(line.split("=", 1) for line in read(os.path.join(state, task + ".meta")).splitlines()
                if "=" in line)
    status = [line for line in read(os.path.join(state, task + ".status")).splitlines()
              if re.match(r"(done|failed|working|note|blocked|needs-decision)\b", line)]
    report = read(os.path.join(data, task, "report.md"))
    brief = read(os.path.join(data, task, "brief.md"))
    card = well_formed(os.path.join(data, task, "portolano.md"))
    material = "\n".join([card, report, brief, backlog_note, "\n".join(status),
                          meta.get("pr", "")])
    links = sorted(set(re.findall(
        r"https://(?:github\.com|gitlab\.com|[\w.-]*atlassian\.net)/[^\s)>\]\"'`]+",
        "\n".join([meta.get("pr", ""), card, backlog_note, "\n".join(status),
                   report[:4000]]))))
    project = os.path.basename(meta.get("project", "").rstrip("/"))
    if not project:
        found = re.search(r"\(repo: ([^)]+)\)", backlog_note)
        found = found or re.search(r"disposable git worktree of (?:\S*/)?([\w.-]+),", brief)
        found = found or re.search(r"(?<![\w-])projects/(\w[\w.-]*)", brief)
        project = found[1].rstrip(".") if found else ""
    project = card_field(card, "Project") or project
    written = [p for p in (os.path.join(data, task, name) for name in MATERIAL_FILES[:2])
               if os.path.exists(p)]
    when = dt.date.fromtimestamp(os.path.getmtime(written[0])) if written else dt.date.today()
    stated = re.match(r"\d{4}-\d\d-\d\d", card_field(card, "Date"))
    if stated:
        try:
            when = dt.date.fromisoformat(stated[0])
        except ValueError:
            pass
    return {
        "key": f"{label}/{task}", "label": label, "id": task,
        "spawn_gen": meta.get("spawn_gen", ""), "kind": meta.get("kind", ""),
        "project": project, "date": when.isoformat(), "pr": meta.get("pr", ""),
        "links": [link.rstrip(".,;:") for link in links][:10],
        "intent": captain_intent(brief), "status": status[-8:], "backlog": backlog_note,
        "card": card,
        "report": clip(report), "digest": hashlib.sha256(material.encode()).hexdigest(),
    }


def has_material(entry):
    return any(entry[name] for name in ("card", "report", "intent", "status", "backlog"))


def enqueue(home, entry):
    write_json(os.path.join(home.queue, entry_name(entry["key"])), entry)


def capture(home, task):
    """Snapshot a task's inputs while its records still exist (called by teardown)."""
    config = home.config()
    label = home_label(home.path)
    entry = build_entry(label, task, home.data, home.state)
    if excluded(task, config) or entry["kind"] == "secondmate" or not has_material(entry):
        return
    fed = ledger_entries(home).get(entry["key"])
    if fed and fed.get("spawn_gen") == entry["spawn_gen"] and fed.get("digest") == entry["digest"]:
        return
    enqueue(home, entry)


def backlog_done(data):
    """task id -> (closing date, its backlog lines) for every finished backlog item."""
    done = {}
    for name in ("done-archive.md", "backlog.md"):
        current = None
        for line in read(os.path.join(data, name)).splitlines():
            found = re.match(r"- \[x\] (\S+) ", line)
            if found:
                current = found[1]
                date = re.findall(r"\((?:done|merged|reported) (\d{4}-\d\d-\d\d)\)", line)
                done[current] = [date[-1] if date else "", line]
            elif current and line.startswith("  "):
                done[current][1] += "\n" + line.strip()
            else:
                current = None
    return done


def sweep(home):
    """Queue completed tasks that no capture recorded, and adopt secondmate captures."""
    config = home.config()
    since = config.get("since", "")
    fed = ledger_entries(home)
    queued = set(os.listdir(home.queue)) if os.path.isdir(home.queue) else set()
    homes = local_homes(home)

    def known(key):
        return key in fed or entry_name(key) in queued

    for label, data, state in homes[1:]:
        for path in glob.glob(os.path.join(data, "task-feed", "queue", "*.json")):
            entry = read_json(path, None)
            try:
                if not entry or excluded(entry["id"], config) or entry_name(entry["key"]) in queued:
                    continue
                old = fed.get(entry["key"])
                if old and (old.get("spawn_gen") == entry["spawn_gen"] or not entry["spawn_gen"]):
                    continue
            except Exception as error:  # noqa: BLE001 - one bad entry must not stop the feed
                note_failure(home, f"{label}/{os.path.basename(path)}", error)
                continue
            enqueue(home, entry)
            queued.add(entry_name(entry["key"]))
    if not since:
        return
    for label, data, state in homes:
        done = backlog_done(data)
        candidates = {os.path.basename(os.path.dirname(p)): None
                      for name in MATERIAL_FILES[:2]
                      for p in glob.glob(os.path.join(data, "*", name))
                      if dt.date.fromtimestamp(os.path.getmtime(p)).isoformat() >= since}
        candidates.update({task: None for task, (date, _) in done.items()
                           if date >= since and os.path.isdir(os.path.join(data, task))})
        for task in candidates:
            key = f"{label}/{task}"
            if known(key) or excluded(task, config) or os.path.exists(os.path.join(state, task + ".meta")):
                continue
            try:
                entry = build_entry(label, task, data, state, done.get(task, ["", ""])[1])
            except Exception as error:  # noqa: BLE001 - one bad task must not stop the feed
                note_failure(home, key, error)
                continue
            if has_material(entry):
                enqueue(home, entry)
                queued.add(entry_name(key))


def pending(home):
    """(ready, cardless): queued entries to ingest now, and those still lacking a card."""
    fed = ledger_entries(home)
    homes = local_homes(home)
    failures = read_json(home.failures, {})
    due, cardless = [], []
    for path in sorted(glob.glob(os.path.join(home.queue, "*.json"))):
        entry = read_json(path, None)
        if not entry:
            continue
        old = fed.get(entry["key"])
        if old and old.get("digest") == entry["digest"]:
            os.remove(path)
            continue
        entry["card"] = card_of(home, entry, homes)
        if not entry["card"]:
            cardless.append((path, entry))
        elif time.time() - failures.get(entry["key"], {}).get("at", 0) >= RETRY_AFTER:
            due.append((path, entry))
    return due, cardless


def redact(text):
    for pattern in BUILTIN_REDACTIONS:
        text = re.sub(pattern, "[rimosso]", text, flags=re.S)
    return text


def slug_of(text):
    return re.sub(r"-+", "-", re.sub(r"[^a-z0-9_-]+", "-", text.lower())).strip("-")


class Portolano:
    """The configured RAG MCP server, reached the way agents reach it."""

    def __init__(self, config):
        self.roles = config.get("roles") or ["admin", "infra"]
        if "public" in self.roles:
            raise RuntimeError("task-feed cards are never public: remove 'public' from roles")
        self.config = config
        self.present = set()

    def server(self):
        data = read_json(os.path.expanduser(self.config.get("mcp_config", "~/.claude.json")), {})
        name = self.config.get("mcp_server", "rag_qdrant_server")
        for scope in [data, *data.get("projects", {}).values()]:
            if name in scope.get("mcpServers", {}):
                return scope["mcpServers"][name]
        raise RuntimeError(f"MCP server {name} not found in the configured MCP file")

    async def session(self, work):
        from mcp import ClientSession
        from mcp.client.sse import sse_client

        server = self.server()
        async with sse_client(server["url"], headers=server.get("headers"),
                              sse_read_timeout=300) as (reader, writer):
            async with ClientSession(reader, writer) as session:
                await session.initialize()
                self.mcp = session
                return await work()

    async def call(self, tool, **arguments):
        result = await self.mcp.call_tool(tool, arguments)
        text = "".join(getattr(block, "text", "") for block in result.content)
        try:
            body = json.loads(text)
        except ValueError:
            body = {"status": "error", "error": text[:300]}
        return body

    async def exists(self, slug):
        if slug in self.present:
            return True
        body = await self.call("get_document_by_slug", slug=slug, user_roles=",".join(self.roles))
        if body.get("status") == "ok":
            self.present.add(slug)
            return True
        if "No document found" in str(body.get("error", "")):
            return False
        # Anything else must not be read as absent: ingesting would duplicate the card.
        raise RuntimeError(f"lookup of {slug} failed: {str(body.get('error', body))[:200]}")

    async def upsert(self, slug, text, date, relates_to=()):
        links = [target for target in dict.fromkeys(relates_to)
                 if target != slug and await self.exists(target)]
        metadata = {"slug": slug, "author": "firstmate", "document_type": "info",
                    "document_date": date, "confidence_score": 0.7, "rbac_roles": self.roles,
                    "relates_to": links, "file_path": f"firstmate/feed/{slug}.md"}
        arguments = {"chunk_text": text, "metadata_json": json.dumps(metadata),
                     "user_roles": ",".join(self.roles)}
        if await self.exists(slug):
            body = await self.call("update_document_by_slug", slug=slug, **arguments)
        else:
            body = await self.call("ingest_document", **arguments)
        if body.get("status") != "ok":
            raise RuntimeError(f"ingest of {slug} failed: {str(body.get('error', body))[:200]}")
        self.present.add(slug)


def related_slugs(config, entry):
    slugs = []
    if entry["project"]:
        slugs.append(slug_of(f"project-{entry['project']}"))
    for link in entry["links"] + [entry["pr"]]:
        found = re.search(r"/([\w.-]+)/(?:-/merge_requests|pull)/(\d+)", link)
        if found:
            slugs.append(slug_of(f"mr-{found[1]}-{found[2]}"))
    prefixes = config.get("graph", {}).get("ticket_prefixes", [])
    if prefixes:
        names = "|".join(map(re.escape, prefixes))
        for key in re.findall(rf"\b(?:{names})-\d+\b",
                              " ".join([entry["id"].upper(), entry["intent"], entry.get("card", "")])):
            slugs.append(slug_of(f"jira-{key}"))
    return slugs[:20]


def card_text(entry, card):
    lines = [f"# Task {entry['id']} ({entry['project'] or 'unknown project'}, {entry['date']})",
             "", card[:CARD_MAX]]
    missing = [link for link in entry["links"] if link not in card]
    if missing:
        lines += ["", "Refs: " + " ".join(missing)]
    return "\n".join(lines)


def note_failure(home, key, error):
    failures = read_json(home.failures, {})
    old = failures.get(key, {})
    now = time.time()
    alerted = old.get("alerted", 0)
    reason = f"{type(error).__name__}: {error}".replace("\n", " ")[:240]
    if now - alerted > REALERT_AFTER:
        os.makedirs(home.dir, mode=0o700, exist_ok=True)
        with open(home.alerts, "a", encoding="utf-8") as handle:
            handle.write(f"task-feed: {key} not yet in the knowledge base, will retry - {reason}\n")
        alerted = now
    failures[key] = {"at": now, "count": old.get("count", 0) + 1, "error": reason,
                     "alerted": alerted}
    write_json(home.failures, failures)


def clear_failure(home, key):
    failures = read_json(home.failures, {})
    if failures.pop(key, None) is not None:
        write_json(home.failures, failures)


def mark_fed(home, key, record):
    with open(home.ledger, "a", encoding="utf-8") as handle:
        handle.write(json.dumps({"key": key, **record}, ensure_ascii=False) + "\n")
    clear_failure(home, key)


def flatten(error):
    """The first real cause inside the exception groups the MCP client raises."""
    while getattr(error, "exceptions", None):
        error = error.exceptions[0]
    return error


def drain(home, limit=None):
    os.makedirs(home.dir, mode=0o700, exist_ok=True)
    with open(os.path.join(home.dir, "drain.lock"), "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return 0
        due = pending(home)[0][:limit]
        if not due:
            return 0
        done = set()
        failed = []
        try:
            config = home.config()
            portolano = Portolano(config)

            async def work():
                streak = 0
                for path, entry in due:
                    try:
                        slug = slug_of(f"task-report-{entry['label']}-{entry['id']}")
                        await portolano.upsert(slug, redact(card_text(entry, entry["card"])),
                                               entry["date"], related_slugs(config, entry))
                    except Exception as error:  # noqa: BLE001 - every failure is queued and reported
                        note_failure(home, entry["key"], flatten(error))
                        failed.append(entry["key"])
                        done.add(entry["key"])
                        streak += 1
                        if streak >= MAX_CONSECUTIVE_FAILURES:
                            return
                        continue
                    streak = 0
                    mark_fed(home, entry["key"], {
                        "slug": slug, "spawn_gen": entry["spawn_gen"], "digest": entry["digest"],
                        "links": entry["links"],
                        "fed_at": dt.datetime.now().isoformat(timespec="seconds")})
                    done.add(entry["key"])
                    os.remove(path)
                    print(f"fed {entry['key']} -> {slug}", flush=True)

            asyncio.run(portolano.session(work))
        except Exception as error:  # noqa: BLE001 - a setup failure leaves every entry queued
            for _, entry in due:
                if entry["key"] not in done:
                    note_failure(home, entry["key"], flatten(error))
                    failed.append(entry["key"])
        for key in failed:
            print(f"failed {key}: {read_json(home.failures, {})[key]['error']}", flush=True)
        return 1 if failed else 0


def check(home):
    """Watcher check: report new failures and start a background drain when work is due."""
    if not os.path.exists(home.config_file):
        return
    sweep(home)
    claimed = f"{home.alerts}.{os.getpid()}"
    try:
        os.rename(home.alerts, claimed)
    except OSError:
        pass
    else:
        lines = read(claimed).splitlines()
        os.remove(claimed)
        extra = f" (+{len(lines) - 1} more, see data/task-feed/failures.json)" if len(lines) > 1 else ""
        print(lines[0] + extra)
    due, cardless = pending(home)
    if cardless and (not os.path.exists(home.nagged)
                     or time.time() - os.path.getmtime(home.nagged) >= NEEDS_CARD_EVERY):
        os.makedirs(home.dir, mode=0o700, exist_ok=True)
        with open(home.nagged, "w"):
            pass
        print(f"task-feed: {len(cardless)} finished tasks have no card and are held: dispatch a "
              "worker to write them (bin/fm-task-feed.sh missing)")
    stale = tickets_stale(home)
    if stale:
        print(stale)
    if graph_due(home):
        launch(home, ["graph", "--apply"])
    if due:
        launch(home, ["drain"])


def launch(home, arguments):
    """Run a feed command in the background, outside the watcher's check timeout."""
    os.makedirs(home.dir, mode=0o700, exist_ok=True)
    wrapper = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fm-task-feed.sh")
    with open(os.path.join(home.dir, "drain.log"), "a") as log:
        subprocess.Popen([wrapper, *arguments], stdin=subprocess.DEVNULL, stdout=log,
                         stderr=log, start_new_session=True)


def graph_due(home):
    """Whether the opted-in periodic ticket and request sync is owed; claims the slot."""
    graph = home.config().get("graph", {})
    hours = graph.get("every_hours", 0)
    stamp = os.path.join(home.dir, "graph.stamp")
    if not hours or (os.path.exists(stamp) and time.time() - os.path.getmtime(stamp) < hours * 3600):
        return False
    os.makedirs(home.dir, mode=0o700, exist_ok=True)
    with open(stamp, "w"):
        pass
    return True


def tickets_stale(home):
    """The opted-in request to firstmate to export changed tickets, at most once an interval."""
    config = home.config()
    graph = config.get("graph", {})
    hours = graph.get("tickets_every_hours", 0)
    prefixes = graph.get("ticket_prefixes", [])
    if not hours or not prefixes:
        return ""
    exports = os.path.join(home.dir, "tickets")
    newest = max(map(os.path.getmtime, glob.glob(os.path.join(exports, "*.json"))), default=0)
    stamp = os.path.join(home.dir, "tickets.stamp")
    asked = os.path.getmtime(stamp) if os.path.exists(stamp) else 0
    if time.time() - max(newest, asked) < hours * 3600:
        return ""
    os.makedirs(home.dir, mode=0o700, exist_ok=True)
    with open(stamp, "w"):
        pass
    since = (dt.date.fromtimestamp(newest).isoformat() if newest else config.get("since")
             or (dt.date.today() - dt.timedelta(days=60)).isoformat())
    target = os.path.join(exports, dt.datetime.now().strftime("%Y-%m-%dT%H%M%S") + ".json")
    return (f"task-feed: ticket exports are stale: export the {', '.join(prefixes)} tickets "
            f"changed since {since} through the tracker connector into {target} "
            "(format in the bin/fm-task-feed.sh header)")


def missing(home):
    """The worklist for a card-writing worker: inputs to read and the card to write."""
    for path, entry in pending(home)[1]:
        print(f"{entry['key']}\tread {path}\twrite {card_path(home, entry['key'])}")


def backfill(home, days, apply):
    config = home.config()
    fed = ledger_entries(home)
    homes = local_homes(home)
    cutoff = time.time() - days * 86400
    entries = []
    for label, data, state in homes:
        done = backlog_done(data)
        paths = {}
        for name in ("report.md", "portolano.md"):
            for path in glob.glob(os.path.join(data, "*", name)):
                if os.path.getmtime(path) >= cutoff:
                    paths.setdefault(os.path.basename(os.path.dirname(path)), path)
        for task, path in sorted(paths.items()):
            if (excluded(task, config) or f"{label}/{task}" in fed
                    or os.path.exists(os.path.join(state, task + ".meta"))):
                continue
            entry = build_entry(label, task, data, state, done.get(task, ["", ""])[1])
            entry["card"] = card_of(home, entry, homes)
            entries.append((entry, os.path.getsize(path)))
    cardless = [e for e, _ in entries if not e["card"]]
    # About four characters per token: what a card-writing worker has to read.
    tokens = sum(len(e["report"] + e["intent"] + e["backlog"]) for e in cardless) // 4
    print("key\tdate\tproject\tbytes\thas_card")
    for entry, size in entries:
        print(f"{entry['key']}\t{entry['date']}\t{entry['project'] or '-'}\t{size}\t"
              f"{'yes' if entry['card'] else 'no'}")
    print(f"total: {len(entries)} tasks, {sum(s for _, s in entries)} bytes, 0 model API calls, "
          f"{len(cardless)} cards for a worker to write (about {tokens} input tokens to read)")
    if apply:
        for entry, _ in entries:
            enqueue(home, entry)
        print(f"queued {len(entries)}: those with a card are ingested, the rest wait for one")
    else:
        print("dry run: nothing queued or sent")


def main(argv):
    home = Home()
    command, rest = argv[0] if argv else "", argv[1:]
    if command == "capture" and len(rest) == 1:
        capture(home, rest[0])
    elif command == "sweep" and not rest:
        sweep(home)
    elif command == "missing" and not rest:
        sweep(home)
        missing(home)
    elif command == "check" and not rest:
        try:
            check(home)
        except Exception as error:  # noqa: BLE001 - a broken feed must wake, not go quiet
            print(f"task-feed: check failed, nothing is being fed - {type(error).__name__}: "
                  f"{error}"[:300])
    elif command == "drain" and (not rest or (len(rest) == 2 and rest[0] == "--limit")):
        sweep(home)
        return drain(home, int(rest[1]) if rest else None)
    elif command == "graph":
        import fm_task_feed_graph

        days = int(rest[rest.index("--days") + 1]) if "--days" in rest else 60
        return fm_task_feed_graph.run(home, days, "--apply" in rest)
    elif command == "backfill":
        days = int(rest[rest.index("--days") + 1]) if "--days" in rest else 30
        backfill(home, days, "--apply" in rest)
    else:
        print("usage: fm-task-feed.sh capture <task-id> | sweep | check | missing | drain [--limit N] | "
              "backfill [--days N] [--apply] | graph [--days N] [--apply]", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.modules.setdefault("fm_task_feed", sys.modules[__name__])
    sys.exit(main(sys.argv[1:]))
