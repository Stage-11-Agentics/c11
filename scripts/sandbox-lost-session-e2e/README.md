# Lost-session e2e (C11-586)

Proves, in a sandbox guest with the real app, that a session whose agent moved
folders is still resumed where it started, and that a panel's mailbox identity
follows its agent's conversation. Never run on the operator's own machine.

## Run it

```bash
./scripts/remote-build.sh --tag <tag>        # prints the retrieved .app under build-remote/
scripts/sandbox-lost-session-e2e/run.sh "build-remote/<invocation>/c11 DEV <tag>.app" \
    --run-id <id> --out build-remote/c11-586-e2e-<id>.json
```

`--keep` leaves the guest up, `--reuse` runs again in it, `--allow-second` takes
the second guest slot, `t=150` is the resume deadline in seconds. Exit 0 when
every check passes, 1 when one fails, 2 when the harness failed. About 3 minutes
for the guest to come up and 4 for the run.

## What it does

`guest.py` installs a stand-in `claude` (the bundled wrapper execs it). The
stand-in reports the way Claude does: it writes a transcript under its Claude
config folder, sends `SessionStart` through the real `c11 claude-hook` with
`cwd` and `transcript_path` taken from the folder it is in at that moment (only
when the wrapper passed it `--settings`, as Claude runs only the hooks its
settings name), refuses a `--resume` of a session it cannot find under its
config folder, and takes commands on stdin (`E2E-COMPACT <folder>`,
`E2E-SET <key> <value>`, `E2E-CLEAR`, `E2E-NESTED`, `E2E-SEND <to> <body>`,
`E2E-RECV`). No Claude login is involved. Process control (clean quit, ending
this build's hc cores and holders by PID, relaunch) comes from
`scripts/sandbox-host-end-e2e/guest.py`, shipped beside the driver.

Five agent panels, each with its own `mailbox.address`:

| Panel | What happens to it |
|---|---|
| `lead` | compacts from a subfolder; resumed after the host end |
| `other_config` | runs under `CLAUDE_CONFIG_DIR`; compacts from a subfolder; resumed |
| `nested` | its agent runs `claude -p` with the environment a seat of another kind gives its tools (no Claude re-entry marker, so the run has hooks); resumed |
| `skipped` | its transcript is moved away, so recovery skips it; a fresh agent starts there; its old session is resumed by hand in a new panel (`by_hand`) |
| `returning` | its agent clears its context (`/clear`: a new session id in the same process); skipped the same way, then its transcript is put back and `c11 restore run` resumes it in place |

## Checks

Each check records what a build without the fix shows (`base`: `red` or `green`).

| | Passes when | Without the fix |
|---|---|---|
| A1 | after the compact, the conversation's `cwd` is still the start folder | red |
| A2 | the conversation records the transcript path the hook named at start | red |
| A3 | the `claude -p` run did not replace the panel's conversation | red |
| A4 | `lead` resumes once, same session id, from its start folder | green |
| A5 | `other_config` resumes once, same session id, from its start folder, under its own config folder | red |
| A6 | `nested` resumes its agent's own session | red |
| B0, B1, B1b | an agent keeps its address through its own one-shot run, through `/clear`, and through a resume | green |
| B2 | the two skipped panels carry no `mailbox.*` identity | red |
| B3 | a fresh agent in `skipped` has no address and no delivery setting | red |
| B4 | after the hand resume sets the address, `by_hand` is its only holder in the workspace | red |
| B4b | mail sent to that address by another agent reaches `by_hand` and not `skipped` | red |
| B5 | `by_hand` claims `lead`'s live address: it is the only holder and the reply says whose it was | red |
| B6 | `returning`, resumed in place, has its address and delivery back | green |

The summary also lists the `metadata.changed` events that carry a `reason`.
