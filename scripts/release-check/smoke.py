#!/usr/bin/python3
"""smoke.py run <json of guest.py's arguments>: what an agent does all day, once each, in the updated c11.

Typed into a c11 terminal, so the CLI is admitted as that terminal's own child, in the socket mode an
install has. Writes smoke.json (a list of {check, ok, seen}) to the leg's results folder. Leaves one new
terminal beside this one for guest.py to type into; everything else it opened is closed again.
A release's own changes are not here: they are the release seat's kit (release-check.py --own).
"""
import http.server
import json
import os
import subprocess
import sys
import threading
import time

ARGS = json.loads(sys.argv[2])
C = ARGS["app"] + "/Contents/Resources/bin/c11"
ME = os.environ.get("C11_PANEL_ID", "")
RESULTS = []


def run(*args, timeout=30):
    try:
        p = subprocess.run([C, *args], capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return 124, "", f"no answer in {timeout}s"
    return p.returncode, p.stdout.strip(), p.stderr.strip()


def fact(name, ok, seen=""):
    RESULTS.append({"check": name, "ok": bool(ok), "seen": str(seen)[:300]})


def until(probe, limit=12.0):
    end = time.time() + limit
    while True:
        v = probe()
        if v or time.time() >= end:
            return v
        time.sleep(0.2)


def panels():
    rc, text, _ = run("--id-format", "both", "tree", "--all", "--json")
    try:
        windows = json.loads(text).get("windows", [])
    except ValueError:
        return {}
    return {p["id"]: p for w in windows for ws in w.get("workspaces", []) for a in ws.get("areas", []) for p in a.get("panels", [])}


def opened(*args):
    """Run a command that opens a panel; (its id, what the command said)."""
    before = set(panels())
    rc, text, err = run(*args)
    new = until(lambda: set(panels()) - before) or set()
    return (next(iter(new)) if rc == 0 and len(new) == 1 else None), f"rc {rc} {text or err}"


def hc():
    rc, text, err = run("hc-diagnostics")
    return rc, text + err


def core():
    rc, text, err = run("--version")
    fact("the CLI is the new version", ARGS["version"] in text and ARGS["commit"][:9] in text, text or err)
    ready = until(lambda: "readiness=ready" in hc()[1], 20)
    rc, text = hc()
    with open(os.path.join(ARGS["out"], "hc-diagnostics.txt"), "w") as f:
        f.write(text + "\n")
    fact("hc is ready, on this version, and lost no holder",
         ready and "c11_version=" + ARGS["version"] in text and "holder_lost_count=0" in text and "abandoned_processes=0" in text,
         " ".join(text.split()[:4]))


def terminal():
    panel, said = opened("new-split", "right")
    fact("new-split opens a terminal", panel, said)
    if not panel:
        return
    probe = "/tmp/smoke-send"
    rc, text, err = run("send", "--panel", panel, f"echo SMOKE-$((40+2)) | tee {probe}")
    got = until(lambda: os.path.exists(probe) and open(probe).read().strip())
    fact("send runs a line in it", rc == 0 and got == "SMOKE-42", f"rc {rc} {text or err}; file {got}")
    seen = until(lambda: "SMOKE-42" in run("read-screen", "--panel", panel)[1])
    fact("read-screen shows the output", seen, seen)
    rc, text, err = run("rename-panel", "--panel", panel, "Smoke Shell")
    fact("rename-panel names it", rc == 0 and until(lambda: panels().get(panel, {}).get("title") == "Smoke Shell"), text or err)


def mail():
    rc, text, err = run("set-metadata", "--panel", ME, "--key", "mailbox.address", "--value", "smoke-seat", "--type", "string")
    run("set-metadata", "--panel", ME, "--key", "mailbox.delivery", "--value", "off", "--type", "string")
    rc, sent, err = run("mailbox", "send", "--to", "smoke-seat", "smoke mail body")
    got = until(lambda: "smoke mail body" in run("mailbox", "recv", "--ack")[1])
    fact("mail is sent and received", rc == 0 and got, f"rc {rc} {sent or err}")


def viewers():
    page = "/tmp/smoke-page"
    os.makedirs(page, exist_ok=True)
    with open(page + "/index.html", "w") as f:
        f.write("<!doctype html><title>Smoke Page</title><h1 id=h>page 42</h1>")
    with open(page + "/note.md", "w") as f:
        f.write("# Smoke note\n\nA paragraph.\n")

    class Quiet(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *a, **k):
            super().__init__(*a, directory=page, **k)

        def log_message(self, *a):
            pass
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Quiet)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    browser, said = opened("browser", "open", f"http://127.0.0.1:{server.server_port}/index.html")
    title = until(lambda: "Smoke Page" in run("browser", "--panel", browser, "get", "title")[1]) if browser else None
    fact("browser open shows a page and reads its title", title, said)
    note, said = opened("markdown", "open", page + "/note.md")
    fact("markdown open shows a file", note and panels().get(note, {}).get("type") == "markdown", said)
    for panel in filter(None, (browser, note)):
        run("close-panel", "--panel", panel)
    fact("both viewers close", until(lambda: not {browser, note} & set(panels())), "")
    server.shutdown()


def state():
    rc, text, err = run("snapshot", "--all", "--json")
    rc2, listed, err2 = run("list-snapshots", "--json")
    fact("snapshot and list-snapshots work", rc == 0 and rc2 == 0 and "snapshot" in listed, f"rc {rc} {rc2} {err or err2}")
    rc, text, err = run("journal", "export")
    fact("journal export works", rc == 0, f"rc {rc} rows {len(text.splitlines())} {err[:120]}")
    title = "Smoke Workspace"
    rc, text, err = run("new-workspace", "--cwd", "/tmp", "--title", title)
    ref = until(lambda: next((w.split()[0].lstrip("*") for w in run("list-workspaces")[1].replace("* ", "").splitlines() if title in w), None))
    fact("new-workspace opens one", rc == 0 and ref, text or err)
    if ref:
        rc, text, err = run("close-workspace", "--workspace", ref)
        fact("close-workspace closes it", rc == 0 and until(lambda: title not in run("list-workspaces")[1]), text or err)


def main():
    began = time.time()
    fact("the smoke runs in a c11 terminal", ME, ME or "no C11_PANEL_ID")
    for part in (core, terminal, mail, viewers, state):
        try:
            part()
        except Exception as e:  # one broken part must not hide the others
            fact(part.__name__ + " ran to its end", False, f"{type(e).__name__}: {e}")
    rc, text = hc()
    fact("hc is still ready at the end", "readiness=ready" in text and "holder_lost_count=0" in text, f"{time.time() - began:.1f}s of smoke")
    path = os.path.join(ARGS["out"], "smoke.json")
    with open(path + ".new", "w") as f:
        json.dump(RESULTS, f, indent=1)
    os.replace(path + ".new", path)
    print("SMOKE", sum(r["ok"] for r in RESULTS), "of", len(RESULTS))


if __name__ == "__main__":
    main()
