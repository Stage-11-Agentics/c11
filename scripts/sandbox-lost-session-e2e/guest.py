#!/usr/bin/python3 -u
"""Lost-session e2e (C11-586), run inside a sandbox guest by run.sh.

A stand-in agent that reports to c11 the way Claude does (the real
`c11 claude-hook`, a transcript in a Claude config folder) is driven through:

  * a `compact` SessionStart from a subfolder, a session kept under another
    Claude config folder, a `claude -p` run started by a panel's own agent,
    and an agent that clears its context;
  * a host end (this build's hc cores and holders ended by PID, c11 quit) and
    a relaunch;
  * a resume c11 skips, a fresh agent in that panel, the old session resumed
    by hand in another panel, one panel claiming a live address from another,
    and a skipped conversation resumed in place.

The process helpers come from the host-end harness (`hostend_e2e`, shipped
beside this file). Prints one summary between the markers below.
"""
import json
import os
import uuid
import shutil
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hostend_e2e as H  # noqa: E402  (scripts/sandbox-host-end-e2e/guest.py)

HOME = os.path.expanduser("~")
WORK = os.path.join(HOME, "c11-586-e2e")
OTHER_CONFIG = "/private/tmp/c11-586-e2e-claude-config"
BEGIN, END = "===C11-586-SUMMARY-BEGIN===", "===C11-586-SUMMARY-END==="

# The stand-in agent. The bundled wrapper (Resources/bin/claude) execs the next
# `claude` on PATH with its hooks settings and, for a fresh start, --session-id.
STUB = r'''#!/usr/bin/python3 -u
# c11-586 stand-in claude (scripts/sandbox-lost-session-e2e)
import glob, json, os, re, subprocess, sys, time, uuid
LEDGER = "/tmp/c11h196-ledger.jsonl"
PANEL = os.environ.get("C11_PANEL_ID") or os.environ.get("CMUX_SURFACE_ID")
CLI = os.environ.get("C11_BUNDLED_CLI_PATH") or "c11"
CONFIG = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(os.path.expanduser("~"), ".claude")
argv = sys.argv[1:]
def after(flag):
    for i, a in enumerate(argv):
        if a == flag and i + 1 < len(argv):
            return argv[i + 1]
        if a.startswith(flag + "="):
            return a.split("=", 1)[1]
    return None
def log(rec):
    rec.update(ts=time.time(), pid=os.getpid(), panel=PANEL)
    fd = os.open(LEDGER, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o666)
    try:
        os.write(fd, (json.dumps(rec) + "\n").encode())
    finally:
        os.close(fd)
resume = after("--resume")
one_shot = "-p" in argv or "--print" in argv
sid = (resume or after("--session-id") or str(uuid.uuid4())).lower()
def transcript(folder):
    # Claude names the transcript from the folder it is in when it reports.
    return os.path.join(CONFIG, "projects", re.sub(r"[^A-Za-z0-9]", "-", folder), sid + ".jsonl")
# Claude runs only the hooks its settings name: a launch the wrapper gave no
# --settings (a run under a Claude agent re-enters the wrapper) reports nothing.
hooks_on = after("--settings") is not None
def hook(sub, **extra):
    if not hooks_on:
        log({"event": "no-hooks", "sub": sub, "sid": sid})
        return
    payload = {"session_id": sid, "cwd": os.getcwd(), "transcript_path": transcript(os.getcwd())}
    payload.update(extra)
    r = subprocess.run([CLI, "claude-hook", sub], input=json.dumps(payload), capture_output=True, text=True, timeout=30)
    log({"event": "hook", "sub": sub, "sid": sid, "rc": r.returncode, "payload": payload,
         "own_pid": os.environ.get("CMUX_CLAUDE_PID"), "agent_pid": os.environ.get("C11_AGENT_INTERACTIVE_PID"),
         "out": (r.stdout + r.stderr)[-300:]})
start = os.getcwd()
if resume and not glob.glob(os.path.join(CONFIG, "projects", "*", sid + ".jsonl")):
    # Claude resumes only a session it finds under its own config folder.
    log({"event": "resume-missing", "sid": sid, "config": CONFIG, "cwd": start})
    print("No conversation found with session ID: " + sid, flush=True)
    sys.exit(3)
log({"event": "start", "argv": argv, "cwd": start, "sid": sid, "resume": resume, "one_shot": one_shot,
     "config": CONFIG})
if not resume:
    path = transcript(start)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        for kind, text in (("user", "hello"), ("assistant", "ok")):
            f.write(json.dumps({"type": kind, "cwd": start, "sessionId": sid, "uuid": str(uuid.uuid4()),
                                "message": {"role": kind, "content": text}}) + "\n")
    log({"event": "transcript", "path": path, "sid": sid})
hook("session-start", source="resume" if resume else "startup", hook_event_name="SessionStart")
if one_shot:
    hook("session-end", hook_event_name="SessionEnd", reason="other")
    sys.exit(0)
print("C11-586-STAND-IN sid=" + sid, "resume=" + str(bool(resume)), "cwd=" + start, flush=True)
while True:
    line = sys.stdin.buffer.readline()
    if not line:
        break
    text = line.decode("utf-8", "replace").strip()
    log({"event": "stdin", "stdin": text})
    word, _, rest = text.partition(" ")
    if word == "E2E-COMPACT":
        os.makedirs(rest, exist_ok=True)
        os.chdir(rest)
        hook("session-start", source="compact", hook_event_name="SessionStart")
    elif word == "E2E-SET":
        key, _, value = rest.partition(" ")
        r = subprocess.run([CLI, "set-metadata", "--panel", PANEL, "--key", key, "--value", value, "--type", "string"],
                           capture_output=True, text=True, timeout=30)
        log({"event": "set", "key": key, "value": value, "rc": r.returncode, "out": (r.stdout + r.stderr)[-600:]})
    elif word == "E2E-CLEAR":
        # /clear: Claude ends the session, then this same process goes on
        # with a new session and transcript.
        hook("session-end", hook_event_name="SessionEnd", reason="clear")
        sid = str(uuid.uuid4())
        path = transcript(start)
        with open(path, "w") as f:
            f.write(json.dumps({"type": "user", "cwd": start, "sessionId": sid, "uuid": str(uuid.uuid4()),
                                "message": {"role": "user", "content": "after clear"}}) + "\n")
        log({"event": "transcript", "path": path, "sid": sid})
        hook("session-start", source="clear", hook_event_name="SessionStart")
    elif word == "E2E-NESTED":
        # An agent's shell tool running `claude -p`, with the environment a
        # seat of another kind (Codex, Grok) gives it: the agent's own
        # interactive marker, and no Claude re-entry marker, so the wrapper
        # gives the run its hooks.
        env = {k: v for k, v in os.environ.items() if k != "C11_CLAUDE_WRAPPER_REENTRY"}
        r = subprocess.run(["claude", "-p", "say hi"], capture_output=True, text=True, timeout=60, env=env)
        log({"event": "nested", "rc": r.returncode, "out": (r.stdout + r.stderr)[-300:]})
    elif word == "E2E-SEND":
        to, _, body = rest.partition(" ")
        r = subprocess.run([CLI, "mailbox", "send", "--to", to, "--topic", "e2e.ping", "--body", body],
                           capture_output=True, text=True, timeout=30)
        log({"event": "send", "to": to, "rc": r.returncode, "out": (r.stdout + r.stderr)[-2000:]})
    elif word == "E2E-RECV":
        # A tool call's stdout is a pipe, so the drain needs --ack.
        r = subprocess.run([CLI, "mailbox", "recv", "--ack"], capture_output=True, text=True, timeout=30)
        log({"event": "recv", "rc": r.returncode, "out": (r.stdout + r.stderr)[-2000:]})
'''

CHECKS = {}


def check(name, passed, expected_on_base, **detail):
    """`expected_on_base` is what a build without the fix shows: 'red' or 'green'."""
    CHECKS[name] = {"pass": bool(passed), "base": expected_on_base, **detail}
    print(f"{'PASS' if passed else 'FAIL'} {name} {json.dumps(detail, default=str)[:600]}", flush=True)


def rows(event, panel=None, since=0.0, **match):
    found = []
    for r in H.ledger():
        if r.get("event") != event or r.get("ts", 0) < since:
            continue
        if panel and (r.get("panel") or "").upper() != panel:
            continue
        if all(r.get(k) == v for k, v in match.items()):
            found.append(r)
    return found


def wait_for(what, fn, timeout):
    deadline = H.now() + timeout
    while True:
        got = fn()
        if got:
            return got
        if H.now() >= deadline:
            return None
        time.sleep(0.5)


def need(what, fn, timeout=60):
    got = wait_for(what, fn, timeout)
    if not got:
        raise SystemExit(f"harness: {what} did not happen within {timeout} s")
    return got


def say(meta, p, text):
    H.send_text(meta, p, text)


def metadata(meta, p):
    got = H.c11_json(meta, "get-metadata", "--workspace", p["workspace"], "--panel", p["panel"], check=False) or {}
    return got.get("metadata") or {}


def conversation(meta, p):
    return H.c11_json(meta, "conversation", "get", "--panel", p["panel"], check=False) or {}


def holders(meta, panels, address):
    return sorted(name for name, p in panels.items() if metadata(meta, p).get("mailbox.address") == address)


def new_panel(meta, workspace):
    made = H.c11_json(meta, "new-panel", "--workspace", workspace)
    return H.find_uuid(made, ("panel_id", "surface_id", "id")).upper()


def start_agent(meta, p, env=""):
    t0 = H.now()
    os.makedirs(p["folder"], exist_ok=True)
    say(meta, p, f"cd '{p['folder']}' && {env}claude")
    row = need(f"stand-in start in {p['name']}", lambda: rows("start", p["panel"], since=t0), 60)[0]
    need(f"SessionStart hook in {p['name']}",
         lambda: rows("hook", p["panel"], since=t0, sub="session-start", sid=row["sid"]), 30)
    return row


def set_key(meta, p, key, value):
    t0 = H.now()
    say(meta, p, f"E2E-SET {key} {value}")
    return need(f"{key} set in {p['name']}", lambda: rows("set", p["panel"], since=t0, key=key), 30)[0]


def main(argv):
    opts = H.opts_of(argv)
    deadline_s = int(opts.get("t", 150))
    H.STUB = STUB
    shutil.rmtree(WORK, ignore_errors=True)
    shutil.rmtree(OTHER_CONFIG, ignore_errors=True)
    print("--- prepare", flush=True)
    H.prepare(argv + ["n=6"])
    meta = H.load("meta.json")

    print("--- agents", flush=True)
    selected = next(w for w in (H.tree_view(meta) or []) if w["selected"] and w["panels"])
    ws, first = selected["id"], selected["panels"][0]["id"]
    panels = {"lead": {"panel": first}}
    for name in ("other_config", "skipped", "returning", "nested"):
        panels[name] = {"panel": new_panel(meta, ws)}
    for name, p in panels.items():
        p.update(name=name, workspace=ws, folder=os.path.join(WORK, name, "proj"), address=f"{name}-586")
    time.sleep(2.0)
    for name, p in panels.items():
        env = f"CLAUDE_CONFIG_DIR='{OTHER_CONFIG}' " if name == "other_config" else ""
        row = start_agent(meta, p, env)
        p["sid"] = row["sid"]
        p["transcript"] = rows("transcript", p["panel"], sid=p["sid"])[0]["path"]
    time.sleep(1.5)  # the wrapper's background claim
    for p in panels.values():
        set_key(meta, p, "mailbox.address", p["address"])
    set_key(meta, panels["skipped"], "mailbox.delivery", "silent")
    set_key(meta, panels["returning"], "mailbox.delivery", "silent")

    print("--- a compact from a subfolder", flush=True)
    for name in ("lead", "other_config"):
        p = panels[name]
        t0 = H.now()
        p["subfolder"] = os.path.join(p["folder"], "mobile", "planning")
        say(meta, p, f"E2E-COMPACT {p['subfolder']}")
        need(f"compact hook in {name}", lambda: rows("hook", p["panel"], since=t0, sub="session-start"), 30)
    time.sleep(1.0)
    lead = conversation(meta, panels["lead"]).get("active") or {}
    check("A1_start_folder_survives_a_compact_from_a_subfolder", lead.get("cwd") == panels["lead"]["folder"], "red",
          cwd=lead.get("cwd"), started_in=panels["lead"]["folder"])
    other = conversation(meta, panels["other_config"]).get("active") or {}
    check("A2_transcript_path_recorded_from_the_hook", other.get("transcript_path") == panels["other_config"]["transcript"],
          "red", recorded=other.get("transcript_path"), written=panels["other_config"]["transcript"])

    print("--- a run the panel's own agent starts", flush=True)
    p = panels["nested"]
    t0 = H.now()
    say(meta, p, "E2E-NESTED")
    nested = need("nested run", lambda: rows("nested", p["panel"], since=t0), 90)[0]
    one_shot = [r for r in rows("start", p["panel"], since=t0) if r.get("one_shot")]
    time.sleep(1.0)
    active = conversation(meta, p).get("active") or {}
    check("A3_a_run_started_by_the_agent_is_not_the_panels_conversation",
          bool(one_shot) and active.get("id") == p["sid"] and active.get("state") == "alive", "red",
          active={k: active.get(k) for k in ("id", "state")}, agent_session=p["sid"],
          one_shot_session=one_shot[0]["sid"] if one_shot else None, nested_rc=nested.get("rc"))
    check("B0_the_agent_keeps_its_address_through_its_own_one_shot_run",
          metadata(meta, p).get("mailbox.address") == p["address"], "green",
          address=metadata(meta, p).get("mailbox.address"))

    print("--- an agent that clears its context", flush=True)
    p = panels["returning"]
    t0 = H.now()
    before = p["sid"]
    say(meta, p, "E2E-CLEAR")
    cleared_hook = need("clear hook", lambda: rows("hook", p["panel"], since=t0, sub="session-start"), 30)[0]
    p["sid"] = cleared_hook["sid"]
    p["transcript"] = rows("transcript", p["panel"], sid=p["sid"])[0]["path"]
    time.sleep(1.0)
    active = conversation(meta, p).get("active") or {}
    kept = metadata(meta, p)
    check("B1_an_agent_that_clears_its_context_keeps_its_address",
          active.get("id") == p["sid"] != before and kept.get("mailbox.address") == p["address"]
          and kept.get("mailbox.delivery") == "silent", "green",
          session_before=before, session_after=active.get("id"), address=kept.get("mailbox.address"),
          delivery=kept.get("mailbox.delivery"), agent_run=active.get("agent_run"))

    print("--- host end", flush=True)
    for name in ("skipped", "returning"):  # recovery finds no transcript and skips these
        os.rename(panels[name]["transcript"], panels[name]["transcript"] + ".held")
    H.quit_([])
    H.hostend([])
    H.relaunch([])
    relaunched = H.load("relaunch.json")["launched_at"]

    print("--- resumes", flush=True)
    def resumed(p):
        return [r for r in rows("start", p["panel"], since=relaunched) if r.get("resume")]
    wait_for("resumes", lambda: all(resumed(panels[n]) for n in ("lead", "other_config", "nested")), deadline_s)
    for name, base, label in (("lead", "green", "A4_session_resumed_by_id_from_its_start_folder"),
                              ("other_config", "red", "A5_session_under_another_config_folder_resumed"),
                              ("nested", "red", "A6_agents_own_session_resumed_after_its_one_shot_run")):
        p, got = panels[name], resumed(panels[name])
        check(label, len(got) == 1 and got[0]["resume"].lower() == p["sid"] and got[0]["cwd"] == p["folder"], base,
              resumes=[{"resume": r["resume"], "cwd": r["cwd"]} for r in got], session=p["sid"], started_in=p["folder"])
    check("B1b_a_resumed_panel_keeps_its_address",
          metadata(meta, panels["lead"]).get("mailbox.address") == panels["lead"]["address"], "green",
          address=metadata(meta, panels["lead"]).get("mailbox.address"))

    print("--- a resume c11 skipped", flush=True)
    def cleared():
        return all(not metadata(meta, panels[n]).get("mailbox.address") for n in ("skipped", "returning"))
    wait_for("skipped panels give up their identity", cleared, 60)
    left = {n: {k: v for k, v in metadata(meta, panels[n]).items() if k.startswith("mailbox.")}
            for n in ("skipped", "returning")}
    not_resumed = not resumed(panels["skipped"]) and not resumed(panels["returning"])
    check("B2_a_skipped_resume_leaves_no_mailbox_identity_on_its_panel",
          not_resumed and not any(left.values()), "red", left=left, resumed_anyway=not not_resumed,
          held=conversation(meta, panels["skipped"]).get("held_mailbox_identities"))

    p = panels["skipped"]
    fresh = start_agent(meta, p)
    time.sleep(1.0)
    fresh_meta = metadata(meta, p)
    check("B3_a_fresh_agent_in_that_panel_does_not_answer_to_the_old_address",
          fresh["sid"] != p["sid"] and not fresh_meta.get("mailbox.address") and not fresh_meta.get("mailbox.delivery"),
          "red", address=fresh_meta.get("mailbox.address"), delivery=fresh_meta.get("mailbox.delivery"),
          fresh_session=fresh["sid"])

    print("--- the old session, resumed by hand in another panel", flush=True)
    hand = {"panel": new_panel(meta, ws), "workspace": ws, "name": "by_hand",
            "folder": p["folder"]}
    panels["by_hand"] = hand
    os.rename(p["transcript"] + ".held", p["transcript"])  # the operator found the session again
    time.sleep(2.0)
    t0 = H.now()
    say(meta, hand, f"cd '{p['folder']}' && claude --resume {p['sid']}")
    need("hand resume", lambda: rows("start", hand["panel"], since=t0, resume=p["sid"]), 60)
    need("hand resume hook", lambda: rows("hook", hand["panel"], since=t0, sub="session-start"), 30)
    set_key(meta, hand, "mailbox.delivery", "silent")
    set_key(meta, hand, "mailbox.address", p["address"])
    time.sleep(1.0)
    who = holders(meta, panels, p["address"])
    check("B4_the_address_has_one_holder_after_the_hand_resume", who == ["by_hand"], "red", holders=who)

    # Mail to the address, sent by another agent of the workspace: it reaches
    # the hand-resumed panel, and not the panel the address left.
    token = "c11-586-ping-" + uuid.uuid4().hex[:8]
    t0 = H.now()
    say(meta, panels["lead"], f"E2E-SEND {p['address']} {token}")
    sent = need("mail send", lambda: rows("send", panels["lead"]["panel"], since=t0), 30)[0]
    def read(panel):
        at = H.now()
        say(meta, panel, "E2E-RECV")
        need("mail recv", lambda: rows("recv", panel["panel"], since=at), 30)
        return any(token in (r.get("out") or "") for r in rows("recv", panel["panel"], since=t0))
    reached = bool(wait_for("mail at the hand-resumed panel", lambda: read(hand), 20))
    time.sleep(2.0)
    stray = read(p)
    check("B4b_mail_to_the_address_reaches_the_hand_resumed_panel_only", reached and not stray, "red",
          reached_by_hand=reached, reached_the_panel_it_left=stray, send_rc=sent.get("rc"),
          send=(sent.get("out") or "").strip()[-700:])

    print("--- one panel claims another's live address", flush=True)
    claim = set_key(meta, hand, "mailbox.address", panels["lead"]["address"])
    time.sleep(1.0)
    who = holders(meta, panels, panels["lead"]["address"])
    check("B5_the_newest_claim_takes_a_live_address_and_the_reply_says_so",
          who == ["by_hand"] and "taken from" in (claim.get("out") or ""), "red", holders=who,
          reply=(claim.get("out") or "").strip())

    print("--- a skipped conversation resumed in place", flush=True)
    p = panels["returning"]
    os.rename(p["transcript"] + ".held", p["transcript"])
    t0 = H.now()
    run = H.c11_json(meta, "restore", "run", "--panel", p["panel"], check=False) or {}
    came = wait_for("in-place resume", lambda: rows("start", p["panel"], since=t0, resume=p["sid"]), 90)
    def back():
        got = metadata(meta, p)
        return got if got.get("mailbox.address") == p["address"] else None
    got = wait_for("identity back", back, 30) if came else None
    check("B6_a_conversation_resumed_in_place_answers_to_its_address_again",
          bool(got) and got.get("mailbox.delivery") == "silent", "green",
          resumed=bool(came), metadata={k: v for k, v in (got or metadata(meta, p)).items() if k.startswith("mailbox.")},
          restore_run=[{k: r.get(k) for k in ("outcome", "reason", "skip_code")} for r in run.get("panels", [])][:3])

    events = H.c11(meta, "events", "tail", "--filter", "type=metadata.changed", "--since", "30m", "--json",
                   check=False, timeout=30)
    moves = []
    for line in events.splitlines():
        try:
            e = json.loads(line)
        except ValueError:
            continue
        reason = (e.get("payload") or {}).get("reason")
        if reason:
            moves.append({"reason": reason, "key": e["payload"].get("key"), "prior": e["payload"].get("prior"),
                          "value": e["payload"].get("value")})
    failed = [n for n, c in CHECKS.items() if not c["pass"]]
    summary = {"result": "pass" if not failed else "fail", "failed": failed,
               "red_on_base": sorted(n for n, c in CHECKS.items() if c["base"] == "red"),
               "checks": CHECKS, "identity_events": moves,
               "panels": {n: {k: p.get(k) for k in ("panel", "sid", "folder", "address")} for n, p in panels.items()},
               "bundle": meta.get("bundle")}
    print(BEGIN)
    print(json.dumps(summary, indent=1, default=str))
    print(END)


if __name__ == "__main__":
    os.makedirs(H.STATE, exist_ok=True)
    main(sys.argv[1:])
