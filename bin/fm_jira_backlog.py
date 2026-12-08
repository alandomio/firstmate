"""Implementation of bin/fm-jira-backlog.sh, whose header owns the commands,
config/jira-backlog.json, the item body layout, and the write guarantees.

Standard library only. Backlog writes go through tasks-axi on a private copy,
which replaces the live file only after it is verified and only if the live
file did not change meanwhile.
"""

import datetime as dt
import glob
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

DESCRIPTION_MAX = 1500
ACCEPTANCE_MAX = 1500
REALERT_AFTER = 86400
EXPORT_LATE_AFTER = 26 * 3600
BACKUPS_KEPT = 7
RESOLVED_LOOKBACK_DAYS = 3
FIRST_RESOLVED_LOOKBACK_DAYS = 30
FIELDS = ("summary", "status", "issuetype", "parent", "duedate", "labels",
          "description", "project", "resolutiondate", "updated")

ITEM = re.compile(r"^- \[([ xX])\] (\S+) - (.*)$")
HEADING = re.compile(r"^## (.+?)\s*$")
HOLD_SEGMENT = re.compile(r"\(hold: [^)]*\)")
BLOCK_START = re.compile(r"^jira-sync: ([A-Z][A-Z0-9]*-[0-9]+) · ")
BLOCK_END = "jira-sync: fine {}"
KEY_ID = re.compile(r"^[A-Z][A-Z0-9]*-[0-9]+$")
KEY_LINE = re.compile(r"^(parent|target|commitment|labels)[ \t]*:(.*)$", re.IGNORECASE)
TRACKED = ("parent", "target", "commitment", "labels", "text")
KEYS = ("parent", "target", "commitment", "labels")


class Fail(Exception):
    """A refusal: nothing was written."""


class Home:
    def __init__(self):
        root = os.environ.get("FM_ROOT_OVERRIDE") or os.path.dirname(
            os.path.dirname(os.path.abspath(__file__)))
        self.path = os.environ.get("FM_HOME") or root
        self.data = os.environ.get("FM_DATA_OVERRIDE") or os.path.join(self.path, "data")
        config_dir = os.environ.get("FM_CONFIG_OVERRIDE") or os.path.join(self.path, "config")
        self.config_path = os.path.join(config_dir, "jira-backlog.json")
        self.dir = os.path.join(self.data, "jira-backlog")
        self.exports = os.path.join(self.dir, "exports")
        self.synced = os.path.join(self.dir, "synced.json")
        self.backlog = os.path.join(self.data, "backlog.md")
        self.archive = os.path.join(self.data, "done-archive.md")

    def config(self):
        with open(self.config_path) as f:
            config = json.load(f)
        if not isinstance(config, dict):
            raise Fail(f"{self.config_path}: must hold a JSON object")
        projects = config.get("projects")
        if not isinstance(projects, list) or not projects or not all(
                isinstance(p, str) and re.fullmatch(r"[A-Z][A-Z0-9]*", p) for p in projects):
            raise Fail(f"{self.config_path}: projects must list Jira project keys such as \"GOP\"")
        if not str(config.get("site", "")).startswith("https://"):
            raise Fail(f"{self.config_path}: site must be the https:// address of the Jira site")
        config.setdefault("repo_of", {})
        repo_of = config["repo_of"]
        if not isinstance(repo_of, dict) or not all(
                isinstance(k, str) and isinstance(v, str) for k, v in repo_of.items()):
            raise Fail(f"{self.config_path}: repo_of must map project keys to repo names")
        config.setdefault("hour", 2)
        hour = config["hour"]
        if isinstance(hour, bool) or not isinstance(hour, int) or not 0 <= hour <= 23:
            raise Fail(f"{self.config_path}: hour must be a whole number from 0 to 23")
        return config


# ---------------------------------------------------------------- backlog --

class Item:
    def __init__(self, section, done, item_id, rest):
        self.section = section
        self.done = done
        self.id = item_id
        self.rest = rest
        self.body_lines = []

    @property
    def state(self):
        name = self.section.lower()
        if self.done or name == "done":
            return "done"
        if name == "in flight":
            return "in_flight"
        return "queued"

    @property
    def held(self):
        return "(hold: " in self.rest

    @property
    def kind(self):
        m = re.search(r"\(kind: ([^)]+)\)", self.rest)
        return m.group(1) if m else "task"

    @property
    def body(self):
        lines = list(self.body_lines)
        while lines and not lines[-1].strip():
            lines.pop()
        return "\n".join(lines)

    def cited_keys(self, projects):
        text = HOLD_SEGMENT.sub("", self.rest)
        pattern = r"\b(?:" + "|".join(map(re.escape, projects)) + r")-[0-9]+\b"
        return sorted(set(re.findall(pattern, text)), key=key_order)


def key_order(key):
    project, number = key.rsplit("-", 1)
    return project, int(number)


def parse_backlog(text):
    items, section, current = [], "", None
    for line in text.split("\n"):
        heading = HEADING.match(line)
        if heading:
            section, current = heading.group(1), None
            continue
        m = ITEM.match(line)
        if m:
            current = Item(section, m.group(1) != " ", m.group(2), m.group(3))
            items.append(current)
            continue
        if current is not None:
            current.body_lines.append(line[2:] if line.startswith("  ") else line.lstrip())
    return items


def split_block(item):
    """The item's notes and its jira-sync block key, or raises on a broken block."""
    lines = item.body.split("\n") if item.body else []
    start = next((i for i, line in enumerate(lines) if BLOCK_START.match(line)), None)
    if start is None:
        return item.body.strip(), None, None
    key = BLOCK_START.match(lines[start]).group(1)
    try:
        end = lines.index(BLOCK_END.format(key), start + 1)
    except ValueError:
        raise Fail(f"backlog item {item.id}: jira-sync block for {key} has no closing "
                   f"line '{BLOCK_END.format(key)}'; repair the body by hand")
    if any(BLOCK_START.match(line) for line in lines[end + 1:]):
        raise Fail(f"backlog item {item.id}: more than one jira-sync block")
    notes = "\n".join(lines[:start] + lines[end + 1:]).strip()
    return notes, key, "\n".join(lines[start:end + 1])


def block_span(lines):
    """(start, end) line indexes of the jira-sync block in body lines, or None."""
    start = next((i for i, line in enumerate(lines) if BLOCK_START.match(line)), None)
    if start is None:
        return None
    end_line = BLOCK_END.format(BLOCK_START.match(lines[start]).group(1))
    end = next((i for i in range(start + 1, len(lines)) if lines[i] == end_line), None)
    return None if end is None else (start, end)


def field_value(name, value):
    """A key line value as compared against what the sync wrote."""
    value = value.strip()
    if name == "parent":
        return value.strip("`")
    if name == "labels":
        labels = []
        for label in value.split(","):
            label = label.strip()
            if label and label not in labels:
                labels.append(label)
        return ", ".join(labels)
    return value


def block_text(lines):
    """The Jira text of a block's inner lines: every line that is not a key line."""
    return "\n".join(line for line in lines if not KEY_LINE.match(line))


def local_fields(item):
    """What the item holds now for each tracked field, and the lines inside its
    block that carry it (the effective key line, or the block's Jira text)."""
    lines = item.body.split("\n") if item.body else []
    span = block_span(lines)
    values = {f: "" for f in TRACKED}
    carry = {f: [] for f in TRACKED}
    last = {}
    for i, line in enumerate(lines):
        m = KEY_LINE.match(line)
        if m:
            last[m.group(1).lower()] = i
    for name in KEYS:
        if name in last:
            i = last[name]
            values[name] = field_value(name, KEY_LINE.match(lines[i]).group(2))
            if span and span[0] < i < span[1]:
                carry[name] = [lines[i]]
    if span:
        inner = lines[span[0] + 1:span[1]]
        values["text"] = block_text(inner)
        carry["text"] = [line for line in inner if not KEY_LINE.match(line)]
    return values, carry


def block_fields(block):
    """The tracked fields a block written before synced.json existed holds."""
    inner = block.split("\n")[1:-1] if block else []
    values = dict({f: "" for f in KEYS}, text=block_text(inner))
    for line in inner:
        m = KEY_LINE.match(line)
        if m and m.group(1).lower() in values:
            values[m.group(1).lower()] = field_value(m.group(1).lower(), m.group(2))
    return values


# ----------------------------------------------------------------- export --

def adf_text(node):
    """Plain text of an Atlassian Document Format node."""
    if isinstance(node, str):
        return node
    if not isinstance(node, dict):
        return ""
    kind = node.get("type")
    if kind == "text":
        return node.get("text", "")
    if kind == "hardBreak":
        return "\n"
    inner = "".join(adf_text(c) for c in node.get("content", []))
    if kind == "listItem":
        return "- " + inner.strip() + "\n"
    if kind == "heading":
        return "#" * int(node.get("attrs", {}).get("level", 2)) + " " + inner.strip() + "\n\n"
    if kind in ("paragraph", "codeBlock", "blockquote", "rule", "panel"):
        return inner.strip() + "\n\n"
    if kind in ("bulletList", "orderedList"):
        return inner + "\n"
    return inner


def issue_nodes(page):
    if isinstance(page, list):
        return page
    issues = page.get("issues") if isinstance(page, dict) else None
    if isinstance(issues, dict):
        return issues.get("nodes") or []
    if isinstance(issues, list):
        return issues
    raise Fail("an export page holds no issues list")


def clean_description(text):
    """Description text without trailing spaces, editor-only image blobs, or zero-width marks."""
    text = text.replace("\r\n", "\n").replace("\u200c", "").replace("\u200b", "")
    lines = [line.rstrip() for line in text.split("\n")
             if not re.fullmatch(r"\s*!\[[^\]]*\]\(blob:[^)]*\)\s*", line)]
    return re.sub(r"\n{3,}", "\n\n", "\n".join(lines)).strip()


def normalize(raw, site):
    try:
        key = raw["key"]
        f = raw["fields"]
        summary = f["summary"]
        status = f["status"]["name"]
        category = f["status"]["statusCategory"]["key"]
        jira_type = f["issuetype"]["name"]
        project = f["project"]["key"]
    except (KeyError, TypeError):
        raise Fail(f"export issue {raw.get('key', '?') if isinstance(raw, dict) else '?'} "
                   "lacks key, summary, status, issuetype or project")
    if not KEY_ID.match(key):
        raise Fail(f"export issue key {key!r} is not a Jira key")
    parent = f.get("parent") or {}
    description = f.get("description") or ""
    if not isinstance(description, str):
        description = adf_text(description)
    lowered = jira_type.lower()
    kind = "epic" if lowered == "epic" else "story" if lowered in ("story", "storia") else "task"
    return {
        "key": key, "summary": " ".join(summary.split()), "status": status,
        "open": category != "done", "type": jira_type, "kind": kind, "project": project,
        "parent": parent.get("key") if isinstance(parent, dict) else None,
        "due": (f.get("duedate") or "")[:10], "labels": list(f.get("labels") or []),
        "description": clean_description(description),
        "url": f"{site.rstrip('/')}/browse/{key}",
    }


def read_export(directory, config):
    manifest_path = os.path.join(directory, "manifest.json")
    try:
        with open(manifest_path) as f:
            manifest = json.load(f)
        total = int(manifest["total"])
    except (OSError, ValueError, KeyError, TypeError):
        raise Fail(f"{manifest_path} is missing or has no integer total")
    issues = {}
    pages = sorted(p for p in glob.glob(os.path.join(directory, "*.json"))
                   if os.path.basename(p) != "manifest.json")
    for page in pages:
        try:
            with open(page) as f:
                nodes = issue_nodes(json.load(f))
        except (OSError, ValueError) as e:
            raise Fail(f"export page {page} is unreadable: {e}")
        for raw in nodes:
            issue = normalize(raw, config["site"])
            if issue["project"] not in config["projects"]:
                raise Fail(f"export issue {issue['key']} is in project {issue['project']}, "
                           "outside config projects")
            issues[issue["key"]] = issue
    if len(issues) != total:
        raise Fail(f"export {directory} is incomplete: {len(issues)} distinct issues in "
                   f"{len(pages)} pages, manifest total {total}")
    return issues


# ------------------------------------------------------------------- plan --

def quote(text):
    return "\n".join("> " + line if line.strip() else ">" for line in text.split("\n"))


def acceptance_split(description):
    """(description without the acceptance section, the acceptance section)."""
    lines = description.split("\n")
    heading = re.compile(r"^\s*(#{1,6}\s+|\*\*)\s*(criteri\w* di accettazione|accettazione|"
                         r"acceptance criteria|definition of done|definizione di fatto)",
                         re.IGNORECASE)
    start = next((i for i, line in enumerate(lines) if heading.match(line)), None)
    if start is None:
        return description, ""
    level = re.match(r"^\s*(#*)", lines[start]).group(1)
    end = len(lines)
    for i in range(start + 1, len(lines)):
        m = re.match(r"^\s*(#{1,6})\s", lines[i])
        if m and (not level or len(m.group(1)) <= len(level)):
            end = i
            break
    rest = "\n".join(lines[:start] + lines[end:]).strip()
    return rest, "\n".join(lines[start:end]).strip()


def cut(text, limit, url):
    if len(text) <= limit:
        return text
    return text[:limit].rstrip() + f" … (continua su Jira: {url})"


def jira_fields(issue, parent_id):
    """The tracked fields as the block writes them from Jira."""
    description, acceptance = acceptance_split(issue["description"])
    text = [quote(cut(part, limit, issue["url"]))
            for part, limit in ((description, DESCRIPTION_MAX), (acceptance, ACCEPTANCE_MAX)) if part]
    return {"parent": parent_id or "", "target": issue["due"],
            "commitment": "data di scadenza su Jira" if issue["due"] else "",
            "labels": field_value("labels", ",".join(issue["labels"])), "text": "\n".join(text)}


def render_block(issue, parent_id, carry=None, cleared=()):
    """The block; a field named in carry keeps the given lines instead of Jira's,
    and a field named in cleared that Jira leaves empty gets an empty key line."""
    carry = carry or {}
    jira = jira_fields(issue, parent_id)
    lines = [f"jira-sync: {issue['key']} · {issue['type']} · {issue['status']} · "
             f"{'aperto' if issue['open'] else 'chiuso'} · {issue['url']}"]
    for name in KEYS:
        if name in carry:
            lines += carry[name]
        elif jira[name] or name in cleared:
            lines.append(f"{name}: {jira[name]}".rstrip())
    if "text" in carry:
        lines += carry["text"]
    elif jira["text"]:
        lines.append(jira["text"])
    lines.append(BLOCK_END.format(issue["key"]))
    return "\n".join(lines)


def reconcile(item, issue, parent_id, base):
    """The item's notes and block, the fields kept as edited here, and the record
    of what the sync wrote. A field is kept when the item no longer holds what the
    sync last wrote (base) and differs from Jira too. A key line outside the block
    holding what the sync last wrote or what Jira holds was moved out unchanged
    (a dashboard save does that) and is dropped from the notes."""
    values, lines = local_fields(item)
    jira = jira_fields(issue, parent_id)
    carry = {f: lines[f] for f in TRACKED if values[f] != base.get(f, "") and values[f] != jira[f]}
    record = {f: base.get(f, "") if f in carry else jira[f] for f in TRACKED}
    notes, cleared = [], set()
    for line in split_block(item)[0].split("\n"):
        m = KEY_LINE.match(line)
        if m and m.group(1).lower() in KEYS:
            name = m.group(1).lower()
            value = field_value(name, m.group(2))
            if value and value in (base.get(name, ""), jira[name]):
                continue
            cleared.add(name)
        notes.append(line)
    notes = "\n".join(notes).strip()
    return notes, render_block(issue, parent_id, carry, cleared), sorted(carry), record


def recorded_closed(block):
    """Whether a block written by an earlier apply recorded the issue as closed on Jira."""
    if not block:
        return False
    fields = block.split("\n", 1)[0].split(" · ")
    return len(fields) == 5 and fields[3] == "chiuso"


def join_body(notes, block):
    return f"{notes}\n\n{block}" if notes else block


def build_plan(items, archive_ids, issues, config, synced=None):
    """Every write the export asks for, plus what it leaves to firstmate.
    synced is the record of what earlier applies wrote, by Jira key; the plan's
    "synced" is that record after this one."""
    synced = dict(synced or {})
    projects = config["projects"]
    mapped = {}
    for item in items:
        _, key, _ = split_block(item)
        if key is None and KEY_ID.match(item.id) and item.id.split("-")[0] in projects:
            key = item.id
        if key is None:
            continue
        if key in mapped:
            raise Fail(f"Jira key {key} is carried by both {mapped[key].id} and {item.id}")
        mapped[key] = item
    ids = {item.id for item in items}

    citing, done_citing = {}, {}
    for item in items:
        if split_block(item)[1] is not None or KEY_ID.match(item.id):
            continue
        for key in item.cited_keys(projects):
            target = done_citing if item.state == "done" else citing
            target.setdefault(key, []).append(item)

    wanted = {k for k, i in issues.items() if i["open"]}
    wanted |= {i["parent"] for k, i in issues.items() if k in wanted and i["parent"]}

    plan = {"create": [], "merge": [], "update": [], "close": [], "reopen": [],
            "ambiguous": [], "done_local": [], "orphans": {}, "not_open": [], "skipped": [],
            "attention": [], "kept": [], "synced": synced}
    merged = {}
    for key in sorted(wanted - set(mapped), key=key_order):
        if key not in issues:
            continue
        candidates = citing.get(key, [])
        if len(candidates) == 1 and candidates[0].cited_keys(projects) == [key] \
                and issues[key]["open"]:
            merged[key] = candidates[0]

    def created(key):
        return key in wanted and key in issues and not citing.get(key) \
            and not (issues[key]["open"] and done_citing.get(key))

    def parent_for(child_id, key):
        """The id of the item standing for parent key, or None when no item does."""
        if not key:
            return None
        if key in mapped:
            return mapped[key].id
        if key in merged:
            return merged[key].id
        if key in archive_ids or key in ids or created(key):
            return key
        cites = citing.get(key, []) + done_citing.get(key, [])
        if len(cites) == 1:
            return cites[0].id
        plan["orphans"].setdefault(key, []).append(child_id)
        return None

    for key in sorted(wanted, key=key_order):
        if key not in issues:
            plan["skipped"].append((key, "parent not in the export"))
            continue
        if key in mapped:
            continue
        issue = issues[key]
        if key in merged:
            item = merged[key]
            notes, block, kept, record = reconcile(
                item, issue, parent_for(item.id, issue["parent"]), synced.get(key) or {})
            plan["merge"].append({"key": key, "id": item.id, "body": join_body(notes, block)})
            if kept:
                plan["kept"].append((item.id, key, kept))
            synced[key] = record
            continue
        if key in archive_ids or key in ids:
            plan["skipped"].append((key, "id already used in the backlog or its archive"))
            continue
        if citing.get(key):
            plan["ambiguous"].append((key, [c.id for c in citing[key]]))
            continue
        if not created(key):
            plan["done_local"].append((key, [c.id for c in done_citing[key]]))
            continue
        parent_id = parent_for(key, issue["parent"])
        block = render_block(issue, parent_id)
        synced[key] = dict(jira_fields(issue, parent_id), title=issue["summary"])
        plan["create"].append({"key": key, "title": issue["summary"], "kind": issue["kind"],
                               "repo": config["repo_of"].get(issue["project"]),
                               "body": block, "close": not issue["open"]})

    for key, item in sorted(mapped.items(), key=lambda kv: key_order(kv[0])):
        issue = issues.get(key)
        if issue is None:
            if item.state != "done":
                plan["attention"].append(f"{item.id}: {key} assente dall'export")
            continue
        old_notes, _, old_block = split_block(item)
        base = synced.get(key) or dict(block_fields(old_block), title=title_of(item))
        notes, block, kept, record = reconcile(item, issue, parent_for(item.id, issue["parent"]),
                                               base)
        change = {"key": key, "id": item.id}
        if old_block != block or old_notes != notes:
            change["body"] = join_body(notes, block)
        if item.id == key:
            title = title_of(item)
            if title != base.get("title", title) and title != issue["summary"]:
                kept = sorted(kept + ["title"])
                record["title"] = base["title"]
            else:
                record["title"] = issue["summary"]
                if title != issue["summary"]:
                    change["title"] = issue["summary"]
            if item.kind in ("epic", "story", "task") and item.kind != issue["kind"]:
                change["kind"] = issue["kind"]
        if kept:
            plan["kept"].append((item.id, key, kept))
        synced[key] = record
        if len(change) > 2:
            plan["update"].append(change)
        if not issue["open"] and item.state != "done":
            if item.state == "queued" and not item.held:
                plan["close"].append({"key": key, "id": item.id, "status": issue["status"]})
            else:
                why = "in corso" if item.state == "in_flight" else "in attesa del capitano"
                plan["attention"].append(f"{item.id}: {key} chiuso su Jira ma {why} qui")
        elif issue["open"] and item.state == "done":
            if not recorded_closed(old_block):
                plan["attention"].append(f"{item.id}: {key} chiuso qui, ancora aperto su Jira")
            elif item.id == key:
                plan["reopen"].append({"key": key, "id": item.id})
            else:
                plan["attention"].append(f"{item.id}: {key} riaperto su Jira, voce locale chiusa")

    for key, cited in sorted(citing.items(), key=lambda kv: key_order(kv[0])):
        if key not in issues or not issues[key]["open"]:
            plan["not_open"].append((key, [c.id for c in cited]))
    multi = sorted({c.id for cs in citing.values() for c in cs
                    if len(c.cited_keys(projects)) > 1})
    plan["multi_key_items"] = multi
    return plan


TITLE_SUFFIX = re.compile(r"\s+(?:blocked-by: \S+|\((?:repo|kind|pr|report|priority|hold): [^)]*\)"
                          r"|\((?:since|done) \d{4}-\d{2}-\d{2}\))$")


def title_of(item):
    """The title tasks-axi stored, without the metadata it appends to the line."""
    rest = item.rest.rstrip()
    while True:
        shorter = TITLE_SUFFIX.sub("", rest)
        if shorter == rest:
            return rest.strip()
        rest = shorter


def counts(plan):
    by_kind = {"epic": 0, "story": 0, "task": 0}
    for c in plan["create"]:
        by_kind[c["kind"]] += 1
    return {
        "epics": by_kind["epic"], "stories": by_kind["story"], "tasks": by_kind["task"],
        "merged": len(plan["merge"]), "updated": len(plan["update"]),
        "closed": len(plan["close"]) + sum(1 for c in plan["create"] if c["close"]),
        "reopened": len(plan["reopen"]), "skipped": len(plan["skipped"]),
        "ambiguous": len(plan["ambiguous"]), "done_local": len(plan["done_local"]),
        "attention": len(plan["attention"]),
    }


def report(plan, out):
    c = counts(plan)
    out.write("counts: " + " ".join(f"{k}={v}" for k, v in c.items()) + "\n")
    for entry in plan["create"]:
        extra = " (chiuso su Jira, solo come genitore)" if entry["close"] else ""
        out.write(f"create {entry['kind']} {entry['key']}: {entry['title']}{extra}\n")
    for entry in plan["merge"]:
        out.write(f"merge {entry['key']} into {entry['id']}\n")
    for entry in plan["update"]:
        what = ",".join(k for k in ("title", "kind", "body") if k in entry)
        out.write(f"update {entry['id']} ({entry['key']}): {what}\n")
    for item_id, key, fields in plan["kept"]:
        out.write(f"kept {item_id} ({key}): {','.join(fields)} edited here, left as they are\n")
    for entry in plan["close"]:
        out.write(f"close {entry['id']} ({entry['key']}: {entry['status']})\n")
    for entry in plan["reopen"]:
        out.write(f"reopen {entry['id']}\n")
    for key, why in plan["skipped"]:
        out.write(f"skipped {key}: {why}\n")
    for key, ids in plan["ambiguous"]:
        out.write(f"ambiguous {key}: cited by {', '.join(ids)}; not imported, "
                  "citing items left as they are; resolve by hand\n")
    for key, ids in plan["done_local"]:
        out.write(f"done locally, open on Jira {key}: cited by {', '.join(ids)}; not imported\n")
    for key, children in sorted(plan["orphans"].items(), key=lambda kv: key_order(kv[0])):
        out.write(f"ambiguous parent {key}: no single item stands for it; "
                  f"{', '.join(children)} written without a parent line\n")
    for item_id in plan["multi_key_items"]:
        out.write(f"ambiguous item {item_id}: cites more than one key\n")
    for key, ids in plan["not_open"]:
        out.write(f"not open on Jira {key}: cited by {', '.join(ids)}\n")
    for line in plan["attention"]:
        out.write(f"attention {line}\n")


# ------------------------------------------------------------------ apply --

def tasks_axi(copy, *args):
    command = [os.environ.get("FM_JIRA_BACKLOG_TASKS_AXI", "tasks-axi"), *args, "--file", copy]
    result = subprocess.run(command, cwd=os.path.dirname(copy), capture_output=True, text=True,
                            env={k: v for k, v in os.environ.items()
                                 if k not in ("TASKS_AXI_FILE", "TASKS_AXI_BACKEND")})
    if result.returncode != 0:
        raise Fail(f"tasks-axi {' '.join(args[:2])} failed: "
                   f"{(result.stderr or result.stdout).strip()[:400]}")


def write_body(scratch, text):
    path = os.path.join(scratch, "body.md")
    with open(path, "w") as f:
        f.write(text + "\n")
    return path


def run_plan(plan, copy, scratch):
    for c in sorted(plan["create"], key=lambda c: ("epic", "story", "task").index(c["kind"])):
        args = ["add", c["key"], c["title"], "--kind", c["kind"],
                "--body-file", write_body(scratch, c["body"])]
        if c["repo"]:
            args += ["--repo", c["repo"]]
        tasks_axi(copy, *args)
        if c["close"]:
            tasks_axi(copy, "done", c["key"], "--no-prune")
    for m in plan["merge"]:
        tasks_axi(copy, "update", m["id"], "--body-file", write_body(scratch, m["body"]))
    for u in plan["update"]:
        args = ["update", u["id"]]
        if "title" in u:
            args += ["--title", u["title"]]
        if "kind" in u:
            args += ["--kind", u["kind"]]
        if "body" in u:
            args += ["--body-file", write_body(scratch, u["body"])]
        tasks_axi(copy, *args)
    for r in plan["reopen"]:
        tasks_axi(copy, "reopen", r["id"])
    for c in plan["close"]:
        tasks_axi(copy, "done", c["id"], "--no-prune")


def verify(before, after, plan):
    """Raises unless the rewritten copy holds exactly the planned result."""
    old = {i.id: i for i in before}
    new = {i.id: i for i in after}
    lost = sorted(set(old) - set(new))
    if lost:
        raise Fail(f"verification: items lost from the copy: {', '.join(lost[:10])}")
    created = {c["key"] for c in plan["create"]}
    extra = sorted(set(new) - set(old) - created)
    if extra or len(new) != len(old) + len(created):
        raise Fail(f"verification: unexpected items in the copy: {', '.join(extra[:10])}")
    expected = {c["key"]: c["body"] for c in plan["create"]}
    expected.update({m["id"]: m["body"] for m in plan["merge"]})
    expected.update({u["id"]: u["body"] for u in plan["update"] if "body" in u})
    for item_id, body in expected.items():
        if new[item_id].body.strip() != body.strip():
            raise Fail(f"verification: body of {item_id} did not round-trip through tasks-axi")
    for item_id, item in old.items():
        if item_id not in expected and new[item_id].body != item.body:
            raise Fail(f"verification: body of untouched item {item_id} changed")
    closed = [c["id"] for c in plan["close"]] + [c["key"] for c in plan["create"] if c["close"]]
    for item_id in closed:
        if new[item_id].state != "done":
            raise Fail(f"verification: {item_id} is not Done after closing")
    for r in plan["reopen"]:
        if new[r["id"]].state == "done":
            raise Fail(f"verification: {r['id']} is still Done after reopening")


def sha(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def read_ids(path):
    if not os.path.exists(path):
        return set()
    with open(path) as f:
        return {i.id for i in parse_backlog(f.read())}


def apply(home, config, issues, backlog, archive, live):
    """Plan and write; returns the plan. live=True keeps a backup and swaps atomically."""
    if os.path.islink(backlog):
        raise Fail(f"{backlog} is a symlink; a write would fork it")
    for attempt in (1, 2):
        digest = sha(backlog)
        with open(backlog) as f:
            text = f.read()
        before = parse_backlog(text)
        plan = build_plan(before, read_ids(archive), issues, config, read_synced(home))
        if not any(plan[k] for k in ("create", "merge", "update", "close", "reopen")):
            if live:
                write_json(home.synced, plan["synced"])
            return plan
        scratch = tempfile.mkdtemp(prefix="fm-jira-backlog.")
        try:
            copy = os.path.join(scratch, "backlog.md")
            shutil.copyfile(backlog, copy)
            run_plan(plan, copy, scratch)
            leftovers = set(os.listdir(scratch)) - {"backlog.md", "body.md"}
            if leftovers:
                raise Fail("tasks-axi wrote files beside the copy (an archive prune?): "
                           + ", ".join(sorted(leftovers)))
            with open(copy) as f:
                verify(before, parse_backlog(f.read()), plan)
            staged = os.path.join(os.path.dirname(os.path.abspath(backlog)),
                                  f".backlog.jira-sync.{os.getpid()}")
            shutil.copyfile(copy, staged)
            if sha(backlog) != digest:
                os.unlink(staged)
                if attempt == 2:
                    raise Fail("the backlog changed twice while the sync was writing; "
                               "nothing was written, run apply again")
                continue
            if live:
                backup(home, backlog)
            os.replace(staged, backlog)
            if live:
                write_json(home.synced, plan["synced"])
            return plan
        finally:
            shutil.rmtree(scratch, ignore_errors=True)
    raise Fail("unreachable")


def read_synced(home):
    """What earlier live applies wrote, by Jira key; refused when unreadable, since
    a lost record would hand edited fields back to Jira."""
    if not os.path.exists(home.synced):
        return {}
    try:
        with open(home.synced) as f:
            synced = json.load(f)
    except (OSError, ValueError) as e:
        raise Fail(f"{home.synced} is unreadable ({e}); restore it, or delete it so that "
                   "the next apply takes each item's block as what the sync last wrote")
    if not isinstance(synced, dict) or not all(isinstance(v, dict) for v in synced.values()):
        raise Fail(f"{home.synced} must map Jira keys to objects")
    return synced


def backup(home, backlog):
    directory = os.path.join(home.dir, "backups")
    os.makedirs(directory, mode=0o700, exist_ok=True)
    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    shutil.copyfile(backlog, os.path.join(directory, f"backlog-{stamp}.md"))
    for old in sorted(glob.glob(os.path.join(directory, "backlog-*.md")))[:-BACKUPS_KEPT]:
        os.unlink(old)


# --------------------------------------------------------------- commands --

def latest_export(home):
    found = sorted(d for d in glob.glob(os.path.join(home.exports, "*"))
                   if os.path.isfile(os.path.join(d, "manifest.json")))
    return found[-1] if found else None


def read_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def write_json(path, value):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(value, f, indent=1, sort_keys=True)
    os.replace(tmp, path)


def export_spec(home, config):
    state = read_json(os.path.join(home.dir, "state.json"), {})
    applied = state.get("applied_at")
    days = FIRST_RESOLVED_LOOKBACK_DAYS
    if isinstance(applied, (int, float)) and not isinstance(applied, bool):
        gap = (dt.date.today() - dt.date.fromtimestamp(applied)).days
        days = min(max(gap, 0) + RESOLVED_LOOKBACK_DAYS, FIRST_RESOLVED_LOOKBACK_DAYS)
    since = (dt.date.today() - dt.timedelta(days=days)).isoformat()
    projects = ", ".join(f'"{p}"' for p in config["projects"])
    jql = (f"project in ({projects}) AND (statusCategory != Done OR issuetype = Epic "
           f'OR resolutiondate >= "{since}") ORDER BY key')
    target = os.path.join(home.exports, dt.datetime.now().strftime("%Y%m%d-%H%M%S"))
    print(f"jql: {jql}")
    print(f"fields: {','.join(FIELDS)}")
    print("content format: markdown")
    print(f"destination: {target}")
    print("steps:")
    print("  1. count the JQL's issues (search result mode count) and keep the total")
    print(f"  2. save every result page, 100 issues each, as {target}/page-<n>.json, the "
          "search response unchanged")
    print(f"  3. write {target}/manifest.json as {{\"total\": <count>}} only after every page "
          "is saved")
    print("  4. the next check applies it, or run: bin/fm-jira-backlog.sh apply")


def cmd_plan(home, config, args):
    export = args.get("export") or latest_export(home)
    if not export:
        raise Fail("no export found; run export-spec and export first")
    issues = read_export(export, config)
    backlog = args.get("backlog") or home.backlog
    with open(backlog) as f:
        items = parse_backlog(f.read())
    archive = args.get("archive") or home.archive
    plan = build_plan(items, read_ids(archive), issues, config, read_synced(home))
    print(f"export: {export} ({len(issues)} issues)")
    report(plan, sys.stdout)


def cmd_apply(home, config, args):
    export = args.get("export") or latest_export(home)
    if not export:
        raise Fail("no export found; run export-spec and export first")
    issues = read_export(export, config)
    live = "backlog" not in args
    backlog = args.get("backlog") or home.backlog
    archive = args.get("archive") or home.archive
    plan = apply(home, config, issues, backlog, archive, live)
    print(f"export: {export} ({len(issues)} issues)")
    report(plan, sys.stdout)
    if live:
        state = read_json(os.path.join(home.dir, "state.json"), {})
        seen = set(state.get("attention_seen") or [])
        state.update({"applied": os.path.basename(export), "applied_at": int(time.time()),
                      "summary": summary(plan, seen), "error": None, "pending_since": None,
                      "attention_seen": plan["attention"]})
        write_json(os.path.join(home.dir, "state.json"), state)


def summary(plan, seen=()):
    """One line of what changed; attention lines already reported are left out."""
    c = counts(plan)
    parts = []
    created = c["epics"] + c["stories"] + c["tasks"]
    for n, label in ((created, "nuovi"), (c["merged"], "collegati"), (c["updated"], "aggiornati"),
                     (c["closed"], "chiusi"), (c["reopened"], "riaperti")):
        if n:
            parts.append(f"{n} {label}")
    fresh = [line for line in plan["attention"] if line not in seen]
    if fresh:
        parts.append("da guardare: " + "; ".join(fresh[:5]) + (" …" if len(fresh) > 5 else ""))
    return ", ".join(parts)


def cmd_check(home):
    """Watcher check: fast, prints only lines firstmate must act on."""
    if not os.path.exists(home.config_path):
        return
    state_path = os.path.join(home.dir, "state.json")
    state = read_json(state_path, {})
    now = int(time.time())
    try:
        config = home.config()
    except (Fail, OSError, ValueError) as e:
        alert(state, "config", now, f"jira-backlog: configurazione illeggibile ({e})")
        write_json(state_path, state)
        return
    running = state.get("running")
    if running and now - running.get("at", 0) < 3600:
        return
    if running:
        state["error"] = f"l'applicazione dell'export {running.get('export')} non è finita in un'ora"
        state["running"] = None
    if state.get("summary"):
        print(f"jira-backlog: {state['summary']}")
        state["summary"] = None
    if state.get("error"):
        alert(state, "error", now, f"jira-backlog: allineamento fallito, backlog non toccato: "
              f"{state['error']}; correggere e rilanciare bin/fm-jira-backlog.sh apply")
    export = latest_export(home)
    if export and os.path.basename(export) != state.get("applied") \
            and os.path.basename(export) != state.get("failed_export"):
        state["running"] = {"export": os.path.basename(export), "at": now}
        write_json(state_path, state)
        launch(home)
        return
    today = dt.date.today().isoformat()
    if dt.datetime.now().hour >= int(config["hour"]) and state.get("requested") != today:
        state["requested"] = today
        state["pending_since"] = state.get("pending_since") or now
        print("jira-backlog: allineamento notturno dovuto: esporta i ticket Jira con il "
              "connettore seguendo bin/fm-jira-backlog.sh export-spec")
    pending = state.get("pending_since")
    if pending and now - pending >= EXPORT_LATE_AFTER:
        alert(state, "late", now, "jira-backlog: nessun export Jira applicato da oltre 26 ore "
              "dalla richiesta: il backlog non è allineato (bin/fm-jira-backlog.sh export-spec)")
    write_json(state_path, state)


def alert(state, name, now, line):
    alerts = state.setdefault("alerted", {})
    if now - alerts.get(name, 0) >= REALERT_AFTER:
        alerts[name] = now
        print(line)


def launch(home):
    os.makedirs(home.dir, mode=0o700, exist_ok=True)
    wrapper = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fm-jira-backlog.sh")
    with open(os.path.join(home.dir, "sync.log"), "a") as log:
        subprocess.Popen([wrapper, "background-apply"], stdin=subprocess.DEVNULL, stdout=log,
                         stderr=log, start_new_session=True)


def cmd_background_apply(home):
    state_path = os.path.join(home.dir, "state.json")
    export = latest_export(home)
    try:
        config = home.config()
        cmd_apply(home, config, {"export": export})
    except Exception as e:  # recorded for check to report, never swallowed
        state = read_json(state_path, {})
        state.update({"error": str(e), "failed_export": os.path.basename(export or "")})
        state["running"] = None
        state.setdefault("alerted", {}).pop("error", None)
        write_json(state_path, state)
        print(f"{dt.datetime.now().isoformat()} failed: {e}", file=sys.stderr)
        return 1
    state = read_json(state_path, {})
    state["running"] = None
    state["failed_export"] = None
    write_json(state_path, state)
    return 0


def parse_args(argv):
    args, i = {}, 0
    while i < len(argv):
        flag = argv[i]
        if flag in ("--export", "--backlog", "--archive") and i + 1 < len(argv):
            args[flag[2:]] = os.path.abspath(argv[i + 1])
            i += 2
            continue
        raise Fail(f"unknown argument {flag}")
    return args


def main(argv):
    home = Home()
    command = argv[0] if argv else ""
    try:
        if command == "check":
            cmd_check(home)
            return 0
        if command == "background-apply":
            return cmd_background_apply(home)
        if command not in ("export-spec", "plan", "apply"):
            print("usage: fm-jira-backlog.sh export-spec|plan|apply|check (see --help)",
                  file=sys.stderr)
            return 2
        if not os.path.exists(home.config_path):
            raise Fail(f"{home.config_path} is absent: this home has not opted in")
        config = home.config()
        if command == "export-spec":
            export_spec(home, config)
        elif command == "plan":
            cmd_plan(home, config, parse_args(argv[1:]))
        else:
            cmd_apply(home, config, parse_args(argv[1:]))
        return 0
    except Fail as e:
        print(f"fm-jira-backlog: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
