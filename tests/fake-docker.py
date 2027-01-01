#!/usr/bin/env python3
"""A pretend docker for tests: objects live in $FAKE_DOCKER/state.json.

Every call is appended to $FAKE_DOCKER/calls. A file named hang makes each call
sleep, and one named down makes the service unreachable. Like the real one it
refuses to remove a volume, network, or image that is in use, and it has no
prune at all.
"""
import json
import os
import sys
import time

BASE = os.environ["FAKE_DOCKER"]
STATE = os.path.join(BASE, "state.json")
args = sys.argv[1:]
with open(os.path.join(BASE, "calls"), "a") as log:
    log.write(" ".join(args) + "\n")
if os.path.exists(os.path.join(BASE, "hang")):
    time.sleep(60)
if os.path.exists(os.path.join(BASE, "down")):
    sys.exit("Cannot connect to the Docker daemon at unix:///var/run/docker.sock.")
with open(STATE) as handle:
    db = json.load(handle)
NOW = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def save():
    with open(STATE, "w") as handle:
        json.dump(db, handle)


def options(name):
    return [args[i + 1] for i, a in enumerate(args[:-1]) if a == name]


def labels():
    return dict(item.split("=", 1) for item in options("--label"))


def find(kind, name):
    for row in db[kind]:
        if name in (row.get("Id"), row.get("Name"), "/" + str(row.get("Name"))) or row.get("Name") == "/" + name:
            return row
        if kind == "image" and (name in row["RepoTags"] or name + ":latest" in row["RepoTags"]):
            return row
    return None


def matches(row):
    found = row.get("Labels") or (row.get("Config") or {}).get("Labels") or {}
    return all(found.get(f[6:].split("=")[0]) == f[6:].split("=", 1)[1] for f in options("--filter"))


def new_container(name, image, volumes, marks):
    db["made"] = db.get("made", 0) + 1  # like the real one, never the same id twice
    row = {"Id": "c" * 50 + "%014d" % db["made"], "Name": "/" + name, "Created": NOW, "Image": image["Id"],
           "Config": {"Image": (image["RepoTags"] or [""])[0], "Labels": marks},
           "Mounts": [{"Type": "volume", "Name": v} for v in volumes], "HostConfig": {"RestartPolicy": {"Name": (options("--restart") or ["no"])[0]}},
           "State": {"Running": True}, "NetworkSettings": {"Networks": {}}}
    db["container"].append(row)


def new_image(ref):
    for row in db["image"]:
        row["RepoTags"] = [t for t in row["RepoTags"] if t != ref]
    row = {"Id": "sha256:%064d" % (len(db["image"]) + 900), "RepoTags": [ref], "Config": {}, "Metadata": {"LastTagTime": NOW}}
    db["image"].append(row)
    return row


kind, verb = args[0], args[1] if len(args) > 1 else ""
if kind == "info":
    print("/")
elif kind == "ps":
    print("\n".join(row["Id"] for row in db["container"] if matches(row)))
elif verb == "inspect":
    rows, missing = [], []
    for name in args[2:]:
        if kind == "image" and (" " in name or name != name.lower()):
            sys.exit("Error response from daemon: invalid reference format: repository name must be lowercase")
        row = find(kind, name)
        rows.append(row) if row else missing.append(name)
    print(json.dumps(rows))
    for name in missing:
        print("Error response from daemon: No such %s: %s" % (kind, name), file=sys.stderr)
    sys.exit(1 if missing else 0)
elif kind == "rm":
    for name in [a for a in args[1:] if not a.startswith("-")]:
        row = find("container", name)
        if row is None:
            sys.exit("Error response from daemon: No such container: " + name)
        db["container"].remove(row)
        if "-v" in args:  # takes the nameless volumes along, as the real one does
            nameless = [m["Name"] for m in row["Mounts"]]
            db["volume"] = [v for v in db["volume"] if v["Name"] not in nameless or "com.docker.volume.anonymous" not in v["Labels"]]
    save()
elif kind == "rename":
    find("container", args[1])["Name"] = "/" + args[2]
    save()
elif kind == "stop":
    find("container", args[-1])["State"] = {"Running": False}
    save()
elif kind in ("volume", "network") and verb == "ls":
    print("\n".join(row["Name"] for row in db[kind] if matches(row)))
elif kind in ("volume", "network") and verb == "create":
    name = args[-1]
    if not find(kind, name):
        db[kind].append({"Id": kind + "-" + name, "Name": name, "Labels": labels(), "CreatedAt": NOW, "Created": NOW})
        save()
    print(name)
elif kind in ("volume", "network") and verb == "rm":
    row = find(kind, args[2])
    if any(row["Name"] in [m["Name"] for m in c["Mounts"]] for c in db["container"]):
        sys.exit("Error response from daemon: remove %s: volume is in use" % args[2])
    db[kind].remove(row)
    save()
elif kind == "image" and verb == "ls":
    for row in db["image"]:
        for tag in row["RepoTags"] or ["<none>:<none>"]:
            print(row["Id"] if "-q" in args else row["Id"] + "\t" + tag)
elif kind == "image" and verb == "rm":
    row = find("image", args[-1])
    if any(c["Image"] == row["Id"] for c in db["container"]):
        sys.exit("Error response from daemon: conflict: unable to delete, image is being used by running container")
    row["RepoTags"] = [t for t in row["RepoTags"] if t != args[-1]]
    if not row["RepoTags"]:
        db["image"].remove(row)
    save()
elif kind in ("pull", "build"):
    ref = args[-1] if kind == "pull" else options("-t")[0]
    new_image(ref if ":" in ref else ref + ":latest")
    save()
elif kind == "run":
    ref = args[-1]
    image = find("image", ref) or new_image(ref if ":" in ref else ref + ":latest")
    names = [v.split(":")[0] for v in options("-v")]
    for name in names:
        if not find("volume", name):
            db["volume"].append({"Name": name, "Labels": {}, "CreatedAt": NOW})
    if "--nameless" in os.environ.get("FAKE_RUN", ""):
        names.append("f" * 64)
        db["volume"].append({"Name": "f" * 64, "Labels": {"com.docker.volume.anonymous": ""}, "CreatedAt": NOW})
    new_container(options("--name")[0], image, names, labels())
    save()
    sys.exit(int(os.environ.get("FAKE_RUN_EXIT", "0")))
elif kind == "compose" or os.path.basename(sys.argv[0]) == "docker-compose":
    print("project=" + os.environ.get("COMPOSE_PROJECT_NAME", ""))
else:
    print("args=" + " ".join(args))
