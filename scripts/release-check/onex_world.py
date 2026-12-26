#!/usr/bin/python3
"""onex_world.py make|after <json of guest.py's arguments>: a c11 1.x world, and what became of it.

make   typed into a 1.x terminal: three more workspaces, each in its own folder, with titled, described
       and split terminals, two of them in a sidebar folder. Writes world-made.json last.
after  typed into a terminal of the updated app, once every workspace has been on screen (an area has no
       share of the window before that): each workspace by id, with its title, folder, areas and their
       shares; each panel by id, with its type and title; the sidebar folders. Writes world-after.json.
"""
import json
import os
import subprocess
import sys
import time

VERB, ARGS = sys.argv[1], json.loads(sys.argv[2])
C, OUT = ARGS["app"] + "/Contents/Resources/bin/c11", ARGS["out"]
PLAN = [("Alpha Build", "alpha", "Alpha main", [("right", "Alpha tests"), ("down", "Alpha logs")]),
        ("Beta Docs", "beta", "Beta draft", [("down", "Beta preview")]),
        ("Gamma Ops", "gamma", "Gamma shell", [])]


def run(*args):
    p = subprocess.run([C, *args], capture_output=True, text=True, timeout=40)
    with open(f"{OUT}/world-commands.log", "a") as f:
        f.write(f"$ c11 {' '.join(args)}\n  rc={p.returncode} out={p.stdout.strip()[:300]!r} err={p.stderr.strip()[:300]!r}\n")
    return p


def until(probe, limit=15.0):
    end = time.time() + limit
    while True:
        v = probe()
        if v or time.time() >= end:
            return v
        time.sleep(0.25)


def tree():
    return json.loads(run("--id-format", "both", "tree", "--all", "--json").stdout)


def workspaces(t):
    return [ws for w in t.get("windows", []) for ws in w.get("workspaces", [])]


def panels(ws):
    return [p for a in ws.get("areas", []) for p in a.get("panels", [])]


def titled(title):
    return next((w for w in reversed(workspaces(tree())) if w.get("title") == title), None)


def folders():
    try:
        return {g["name"]: sorted(g.get("member_workspace_ids", [])) for g in json.loads(run("workspace-group", "list", "--json").stdout)["workspace_groups"]}
    except (ValueError, KeyError):
        return {}


def write(name, value):
    path = f"{OUT}/{name}"
    with open(path + ".new", "w") as f:
        json.dump(value, f, indent=1)
    os.replace(path + ".new", path)


def name_panel(ws, panel, title):
    run("rename-panel", "--workspace", ws["id"], "--panel", panel, title)
    run("set-description", "--workspace", ws["id"], "--panel", panel, f"1.x panel: {title}")


def make():
    for title, folder, first, splits in PLAN:
        path = os.path.expanduser(f"~/cworld/{folder}")
        os.makedirs(path, exist_ok=True)
        run("new-workspace", "--cwd", path, "--title", title)
        ws = until(lambda: (lambda w: w if w and panels(w) else None)(titled(title)))
        anchor = next(p for p in panels(ws) if p.get("type") == "terminal")["id"]
        name_panel(ws, anchor, first)
        for direction, name in splits:
            before = {p["id"] for p in panels(titled(title))}
            run("new-split", direction, "--workspace", ws["id"], "--panel", anchor, "--title", name)
            anchor = until(lambda: next((p["id"] for p in panels(titled(title)) if p["id"] not in before), None)) or anchor
            name_panel(ws, anchor, name)
    made = json.loads(run("workspace-group", "create", "--name", "Projects", "--json").stdout or "{}")
    group = made.get("id") or made.get("group_id") or (made.get("group") or {}).get("id") or made.get("ref")
    run("workspace-group", "add", "--group", str(group), "--workspaces", ",".join(titled(t)["id"] for t in ("Alpha Build", "Beta Docs")))
    time.sleep(1.5)  # titles and folders settle before they are read as the record
    t = tree()
    write("world-tree-before.json", t)
    write("world-folders-before.json", folders())
    # A session save must hold this world before the app quits for the update: 1.x saves every 8 s and on quit.
    write("world-made.json", {"workspaces": [w["title"] for w in workspaces(t)], "panels": sum(len(panels(w)) for w in workspaces(t)),
                              "folders": list(json.load(open(f"{OUT}/world-folders-before.json"))), "c11": run("--version").stdout.strip()})


def share(area):
    layout = area.get("layout") or {}
    return layout.get("split_path"), layout.get("percent") or {}


def same_share(a, b, tolerance=0.03):
    (path_a, a), (path_b, b) = share(a), share(b)
    return path_a == path_b and bool(a) and set(a) == set(b) and all(abs(u - v) <= tolerance for k in a for u, v in zip(a[k], b[k]))


def after():
    old, new = json.load(open(f"{OUT}/world-tree-before.json")), tree()
    write("world-tree-after.json", new)
    now, checks = {w["id"]: w for w in workspaces(new)}, []

    def check(name, ok, seen=""):
        checks.append({"check": name, "ok": bool(ok), "seen": str(seen)[:300]})
    check("1.x world: every workspace is there, and no other", set(now) == {w["id"] for w in workspaces(old)}, f"{len(workspaces(old))} then {len(now)}")
    for b in workspaces(old):
        name, n = b["title"], now.get(b["id"])
        if not n:
            check(f"1.x world: {name}", False, "gone")
            continue
        check(f"1.x world: {name}: title and folder", n["title"] == name and n.get("root_directory") == b.get("root_directory"),
              f"{n['title']}, {b.get('root_directory')} then {n.get('root_directory')}")
        ba, na = b.get("areas", []), n.get("areas", [])
        check(f"1.x world: {name}: the same areas hold the same panels", [a.get("panel_ids") for a in ba] == [a.get("panel_ids") for a in na], f"{len(ba)} areas then {len(na)}")
        check(f"1.x world: {name}: each area keeps its share", len(ba) == len(na) and all(same_share(x, y) for x, y in zip(ba, na)), [share(a) for a in na])
        by_id = {p["id"]: p for p in panels(n)}
        # A terminal is titled by what runs in it: the one that ran make then, and the one running this now.
        wrong = [(p.get("title"), by_id.get(p["id"], {}).get("title")) for p in panels(b)
                 if p["id"] not in by_id or by_id[p["id"]].get("type") != p.get("type")
                 or (by_id[p["id"]].get("title") != p.get("title") and "/tmp/onex-world" not in f"{p.get('title')} {by_id[p['id']].get('title')}")]
        check(f"1.x world: {name}: every panel keeps its type and title", not wrong, wrong or f"{len(panels(b))} panels")
    before, current = json.load(open(f"{OUT}/world-folders-before.json")), folders()
    check("1.x world: the sidebar folders hold the same workspaces", before and before == current, f"{before} then {current}")
    write("world-after.json", checks)


{"make": make, "after": after}[VERB]()
