"""Ticket and pull/merge request cards for bin/fm-task-feed.sh `graph`.

Every card is built from forge and tracker fields; no model is called.
bin/fm-task-feed.sh's header owns the command, the config, and the ticket export format.
"""

import asyncio
import datetime as dt
import fcntl
import glob
import hashlib
import json
import os
import re
import subprocess
import urllib.parse

import fm_task_feed as feed

EXCERPT = 800


def forge(command):
    result = subprocess.run(command, capture_output=True, text=True, timeout=120)
    if result.returncode != 0:
        raise RuntimeError(f"{command[0]} api failed: {result.stderr.strip()[:200]}")
    return json.loads(result.stdout)


def gitlab_requests(repo, since):
    page, found = 1, []
    while True:
        batch = forge(["glab", "api", f"projects/{urllib.parse.quote(repo, safe='')}/merge_requests"
                       f"?scope=all&state=all&updated_after={since}T00:00:00Z&per_page=100&page={page}"])
        found += [{"number": item["iid"], "title": item["title"], "state": item["state"],
                   "branch": item["source_branch"], "base": item["target_branch"],
                   "url": item["web_url"], "body": item.get("description") or "",
                   "created": item["created_at"][:10],
                   "merged": (item.get("merged_at") or "")[:10]} for item in batch]
        if len(batch) < 100:
            return found
        page += 1


def github_requests(repo, since):
    page, found = 1, []
    while True:
        batch = forge(["gh", "api", f"repos/{repo}/pulls?state=all&sort=updated&direction=desc"
                       f"&per_page=100&page={page}"])
        for item in batch:
            if item["updated_at"][:10] < since:
                return found
            found.append({"number": item["number"], "title": item["title"],
                          "state": "merged" if item.get("merged_at") else item["state"],
                          "branch": item["head"]["ref"], "base": item["base"]["ref"],
                          "url": item["html_url"], "body": item.get("body") or "",
                          "created": item["created_at"][:10],
                          "merged": (item.get("merged_at") or "")[:10]})
        if len(batch) < 100:
            return found
        page += 1


def ticket_keys(prefixes, title, branch):
    """Ticket keys named by the title (as written) or the branch (any case)."""
    names = "|".join(map(re.escape, prefixes))
    keys = [f"{p}-{n}" for p, n in re.findall(rf"\b({names})-(\d+)\b", title)]
    keys += [f"{p.upper()}-{n}" for p, n in
             re.findall(rf"(?:^|[/_])({names})-?(\d+)(?!\d)", branch, re.I)]
    return list(dict.fromkeys(keys))


def exported_tickets(home):
    """Tracker issues from data/task-feed/tickets/*.json; a later file wins."""
    tickets = {}
    files = glob.glob(os.path.join(home.dir, "tickets", "*.json"))
    for path in sorted(files, key=os.path.getmtime):
        for item in feed.read_json(path, []):
            if isinstance(item, dict) and isinstance(item.get("key"), str) and item["key"]:
                fields = {name: value for name, value in item.items() if isinstance(value, str)}
                tickets[item["key"]] = {**tickets.get(item["key"], {}), **fields}
    return tickets


def build_cards(home, config, since, implemented):
    """Cards in dependency order (a link target is written before the card naming it).

    implemented (ticket key -> {request URL: state}) gains this window's requests; a
    ticket card lists every request ever recorded there, so none ages out of it.
    """
    graph = config.get("graph", {})
    prefixes = graph.get("ticket_prefixes", [])
    today = dt.date.today().isoformat()
    requests = []
    for kind, listing in (("gitlab", gitlab_requests), ("github", github_requests)):
        for repo in graph.get(kind, []):
            name = repo.rsplit("/", 1)[-1]
            project = graph.get("project_of", {}).get(name, name)
            for item in listing(repo, since):
                item.update(repo=name, project=project,
                            slug=feed.slug_of(f"mr-{name}-{item['number']}"),
                            keys=ticket_keys(prefixes, item["title"], item["branch"]) if prefixes else [])
                requests.append(item)

    tasks = {}
    for record in feed.ledger_entries(home).values():
        for link in record.get("links", []):
            tasks.setdefault(link, []).append(record["slug"])

    tickets = exported_tickets(home)
    recent = {key for key, item in tickets.items() if (item.get("updated") or today)[:10] >= since}
    recent.update(key for item in requests for key in item["keys"])
    projects, ticket_cards, request_cards = set(), [], []
    for key in sorted(recent):
        info = tickets.get(key, {})
        linked = [item for item in requests if key in item["keys"]]
        project = info.get("project") or (linked[0]["project"] if linked else "")
        lines = [f"# {key}: {info.get('summary') or (linked[0]['title'] if linked else key)}", ""]
        for label, field in (("Type", "type"), ("Status", "status"), ("Resolved", "resolved"),
                             ("Release", "release"), ("In production since", "released"),
                             ("URL", "url")):
            if info.get(field):
                lines.append(f"{label}: {info[field]}")
        if project:
            lines.append(f"Project: {project}")
            projects.add(project)
        known = implemented.setdefault(key, {})
        known.update({item["url"]: item["state"] for item in linked})
        lines += [f"Implemented by: {url} ({state})" for url, state in known.items()]
        if info.get("description"):
            lines += ["", info["description"][:EXCERPT]]
        ticket_cards.append({"slug": feed.slug_of(f"jira-{key}"), "text": "\n".join(lines),
                             "date": (info.get("updated") or today)[:10],
                             "links": [feed.slug_of(f"project-{project}")] if project else []})
    for item in requests:
        projects.add(item["project"])
        lines = [f"# {item['repo']} !{item['number']}: {item['title']}", "",
                 f"URL: {item['url']}", f"State: {item['state']}",
                 f"Branch: {item['branch']} -> {item['base']}", f"Opened: {item['created']}"]
        if item["merged"]:
            lines.append(f"Merged: {item['merged']}")
        lines.append(f"Project: {item['project']}")
        if item["keys"]:
            lines.append("Tickets: " + ", ".join(item["keys"]))
        if item["body"].strip():
            lines += ["", item["body"].strip()[:EXCERPT]]
        links = [feed.slug_of(f"jira-{key}") for key in item["keys"]]
        links += tasks.get(item["url"], []) + [feed.slug_of(f"project-{item['project']}")]
        request_cards.append({"slug": item["slug"], "text": "\n".join(lines),
                              "date": item["merged"] or item["created"], "links": links[:20]})
    project_cards = [{"slug": feed.slug_of(f"project-{name}"), "date": since, "links": [],
                      "text": f"# Project {name}\n\nHub card linking the tickets, pull and merge "
                              f"requests, and finished tasks of {name}."}
                     for name in sorted(projects)]
    return project_cards, ticket_cards, request_cards


def digest(card):
    return hashlib.sha256(json.dumps([card["text"], card["links"]]).encode()).hexdigest()


def run(home, days, apply):
    if not apply:
        sync(home, days, apply)
        return 0
    os.makedirs(home.dir, mode=0o700, exist_ok=True)
    with open(os.path.join(home.dir, "graph.lock"), "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return 0
        try:
            sync(home, days, apply)
        except Exception as error:  # noqa: BLE001 - unwritten cards are retried on the next run
            cause = feed.flatten(error)
            feed.note_failure(home, "graph", cause)
            print(f"failed: {type(cause).__name__}: {cause}")
            return 1
        feed.clear_failure(home, "graph")
        return 0


def sync(home, days, apply):
    config = home.config()
    since = (dt.date.today() - dt.timedelta(days=days)).isoformat()
    implemented_file = os.path.join(home.dir, "implemented.json")
    implemented = feed.read_json(implemented_file, {})
    groups = build_cards(home, config, since, implemented)
    state_file = os.path.join(home.dir, "graph.json")
    written = feed.read_json(state_file, {})
    # The hub card's date is not part of its identity, so it is written once.
    changed = [card for group in groups for card in group
               if written.get(card["slug"]) != digest(card)]
    size = sum(len(card["text"]) for card in changed)
    print(f"since {since}: {len(groups[0])} projects, {len(groups[1])} tickets, "
          f"{len(groups[2])} pull/merge requests; {len(changed)} cards new or changed "
          f"({size} characters), 0 model API calls")
    if not apply:
        for card in changed:
            print(card["slug"])
        print("dry run: nothing sent")
        return
    feed.write_json(implemented_file, implemented)
    if not changed:
        return
    portolano = feed.Portolano(config)

    async def work():
        for card in changed:
            await portolano.upsert(card["slug"], feed.redact(card["text"]), card["date"], card["links"])
            written[card["slug"]] = digest(card)
            feed.write_json(state_file, written)

    asyncio.run(portolano.session(work))
