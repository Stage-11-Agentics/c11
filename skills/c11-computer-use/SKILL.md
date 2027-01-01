---
name: c11-computer-use
version: 1
description: Validate c11 as a product through the real macOS UI — screenshots, clicks, keyboard focus, area readability, visual recovery, user-path checks. Load when a maintainer/dev agent needs to see a c11 change exactly as the operator sees it (not just pass socket/CLI oracle checks). Distinct from the `c11` operating skill, which teaches an agent to use the room; this teaches testing the room through its real UI.
---

# c11 Computer-Use Validation

Maintainer skill: prove a c11 change works through the **real macOS UI**, the way the operator experiences it. Use it for behavior that is visual, spatial, focus-sensitive, pointer-driven, or human-ergonomic — the things a green socket/CLI oracle can't prove. Keep the socket for setup and deterministic oracle checks; keep computer-use for the UI path itself.

This is not the `c11` operating skill. That one teaches an agent to drive the room (splits, panels, status). This one teaches a maintainer agent to test the room as a product. Do not blur them.

## The hard rule: never validate against the operator's live c11

**On this machine, several c11 processes run at once** — the operator's production `/Applications/c11.app`, plus any tagged dev builds. They are **all named `c11`** in `ps` and in System Events. That ambiguity is a live footgun:

- **Never drive validation with global keystrokes.** `osascript … keystroke` (System Events) goes to whatever app is **frontmost** — which is almost always the operator's production c11, not your build. A blind global shortcut (say, a font-size or close-window chord) fired to "test your build" will hit the operator's real terminals. This has nearly happened; treat it as forbidden.
- **A full-screen `screencapture` grabs the frontmost app**, which may be production. Before you believe a screenshot is your build, confirm it — look for the tagged window title or the red **THIS IS A DEV BUILD** marker. Activation calls (`set frontmost`, `AXRaise`) frequently *fail silently* when the target is on another Space, so "I asked it to come forward" is not proof it did.

### Target a specific build unambiguously — by PID and window ID

Do this inside the sandbox guest (via `scripts/sandbox-exec.sh`), where the click cannot reach the operator. The same PID rule still matters there if more than one c11 is running.

- **Find your build's PID** (it launched from `…/DerivedData/c11-<tag>/…/c11 DEV <tag>.app`), then use the PID as the filter for everything. `unix id is <pid>` selects exactly one process no matter how many are named `c11`.
- **Screenshot the exact window, even when it's behind another app**, by CGWindowID:
  ```
  python3 -c "import Quartz;[print(w['kCGWindowNumber'], w.get('kCGWindowName')) for w in Quartz.CGWindowListCopyWindowInfo(Quartz.kCGWindowListOptionAll, Quartz.kCGNullWindowID) if w.get('kCGWindowOwnerPID')==<pid>]"
  screencapture -l<windowNumber> -o out.png
  ```
- **Trigger UI actions on that build only**, via PID-scoped GUI scripting — safe with any number of c11 processes running, and it activates the correct one:
  ```
  osascript -e 'tell application "System Events" to tell (first process whose unix id is <pid>) \
    to click menu item "<Item>" of menu "<Menu>" of menu bar 1'
  ```
  Menu clicking exercises the real user path (it shares wiring with the keyboard shortcut and command palette) without the frontmost-app risk of raw keystrokes. To confirm a menu item exists first, read it: `get name of every menu item of menu "<Menu>" of menu bar 1`.

### Socket is setup and oracle, not the UI trigger

Use the tagged build's socket (`C11_SOCKET="$(getconf DARWIN_USER_TEMP_DIR)c11/c11-debug-<tag>.sock"`, printed by `launch-tagged-automation.sh` as `socket:`) to build the scene (workspaces, splits, seed terminals with size-revealing content) and to read state (`tree`, `read-screen`). The socket **cannot** drive AppKit menus, keys, the text box, settings, or the sidebar — that is exactly why the PID-scoped GUI-scripting path above exists for the actual UI trigger. `send` reaches PTYs only.

For comparable runs, set a tagged window's frame with `c11 resize-window --window <id> <width> <height>`. `-` keeps an edge; `- -` reads the frame. The top-left stays fixed, sizes clamp to the window minimum and screen, and the command does not focus. The response's `screen.display_id`, `screen.frame`, and `screen.visible_frame` identify the target's actual owning display used for that request and its clamp bounds. Restore the size or close the extra window before the run ends.

## Clicks, drags, and live tests run in a sandbox

Any click, drag, or app activation runs in a sandboxed c11, not in the operator's session. The operator's session is only for socket and CLI oracles, and for `screencapture -l` of a window that is already on screen.

```
scripts/sandbox-up.sh <run-id> <tagged.app> [--allow-second]
scripts/sandbox-exec.sh <run-id> <command> [args...]
scripts/sandbox-shot.sh <run-id> <host-png> [screencapture args...]
scripts/sandbox-down.sh <run-id>
scripts/sandbox-tests-v2.sh <run-id> [tests_v2/test_file.py ...]
```

`sandbox-up` checks that both golden images exist and are stopped before uploading a local `.app`, then checks again under the clone lock. It fails with a recovery pointer if either golden is missing or not stopped; there is no new-serial fallback. Before that it asks for a turn on the shared build host: while another project holds it for a release `sandbox-up` waits and says so, and with fewer than 4 cores free it refuses. It clones a stopped golden image and launches the `.app` inside that guest. It does not boot the golden image. `--app-source local-app` (the default) is a bundle path on this machine. `--app-source atlas-build` is reserved for a later branch build on the Tart host and exits before SSH; it does not install Xcode. The Tart host is `C11_SANDBOX_HOST`, from the environment or `~/.config/c11/dev-hosts` (`local` means this machine is the Tart host); unset everywhere, the script names the variable and exits 2. Each clone keeps its golden image's serial, so Setup Assistant does not run. A second concurrent guest needs `--allow-second` and clones the second golden image (`c11-sandbox-golden-b`, its own serial). The preflight sees only that a golden exists, not that its setup finished (C11-373 provisions `c11-sandbox-golden-b`): if a guest shows Setup Assistant, do not click through; `sandbox-down` it and wait for the first slot or report `BLOCKED-ENV`. Quitting the Setup Assistant pane kills the guest's display session. The two slots are shared by every run on the machine: a run that holds a guest for more than a few minutes records the reservation in its run-state and releases it with `sandbox-down`. Budget a computer-use pass at about ten minutes per acceptance item including its screenshot; a 14-item pass is not a 75-minute box. Live `tests_v2` runs go through `sandbox-tests-v2.sh` after `sandbox-up`. They are python3 scripts, not pytest, they keep going after a failing file, and the suite has to match the app build. They never attach to the operator's c11. If `sandbox-up` is cut off, `sandbox-down <run-id>` removes the clone. Why this shape, and the one-time host setup, live in `docs/c11-sandbox-research.md`.

No guest starts under 50 GiB free on the Tart host (60 beside another guest), nor from 2 to 6 AM host local time, while the host rebuilds its Spotlight index. Ask first with `scripts/sandbox-up.sh --check` (exit 0 allowed, 1 refused with the reason); `--ignore-floors "<reason>"` goes past both and leaves the reason in the run's record.

### Guest hygiene

- **Close System Settings before the first step.** A clone can boot with it open over the app, which hides every target: `sandbox-exec.sh <run-id> /usr/bin/pkill -x "System Settings"`. *(C11-524: a whole guest window produced no proof.)*
- **Clear the Screen Recording prompt before proof frames.** A guest's first screen capture raises the macOS Screen Recording prompt over the app, so that frame and any taken while it stands show only the prompt. Take one throwaway `sandbox-shot`, click Allow, close the System Settings window it opens, then take the frames you keep. *(C11-710: a guest run's proof frames were covered by the prompt.)*
- **`sandbox-exec.sh` takes a command, not stdin.** It feeds its own wrapper to the guest over stdin, so `sandbox-exec.sh <run-id> bash -s < file` never delivers your script. Put the script in the run's shared folder (`~/.c11-sandbox/out/<run-id>/` on the Tart host, `/Volumes/My Shared Files/out/` in the guest) and run it by path: `sandbox-exec.sh <run-id> /bin/bash "/Volumes/My Shared Files/out/<file>"`. A quoted multi-command `zsh -c "…"` stalls the seat on a permission prompt nobody can answer. *(staging-178 smoke.)*
- **Stage each `sandbox-tests-v2.sh` call into a fresh directory.** A second call in the same guest can see a stale or empty `suite-src` through the share. Use a fresh guest per call (boot is about 25 s), or copy the suite to a new folder name. *(staging-178 smoke: a second call found `suite-src` empty.)*
- **Put steps that open windows (Settings, prompts) last,** and close them with their accessibility close button, not Command-W.

### Synthetic input in a guest

- **Key events need an HID-state source.** `CGEventCreateKeyboardEvent(NULL, …)` carries keyboard type 0, which the text input system drops; menus still take it, so the gap shows only in fields. Create the source with `CGEventSourceCreate(kCGEventSourceStateHIDSystemState)`. *(C11-563: the rename-field proof typed nothing until the driver used an HID source.)*
- **Never set modifier flags on an HID-state keyboard event.** `CGEventSetFlags(Command)` on one latches Command in the guest, and every later keystroke becomes a shortcut. Send chords with `cliclick kd:cmd t:a ku:cmd`, and start each run with `cliclick ku:cmd ku:alt ku:shift ku:ctrl`. A run that latched a modifier is tainted; rerun it on a fresh guest. *(staging-178 smoke: a latched Command hid c11 and opened Finder windows, tainting two runs.)*
- **Type text with `cliclick -w 70 t:<text>`.** Slower typing lands whole in c11 fields; CGEvent Unicode keystrokes did not reach the Settings editor. *(C11-562, staging-178.)*
- **Scroll SwiftUI with the wheel, never `AXScrollToVisible`.** A SwiftUI `ScrollView` (Settings) ignores that action. Post HID scroll-wheel events at a point inside the scroll view until the target's AX frame is inside the window, check the button you will press as well, then click. *(C11-562: the allowlist editor stayed off screen for a whole guest window.)*

### Live agent proofs run in the sandbox

A proof that needs real agents (a Claude Code, Codex, or Grok panel receiving mail, hooks firing, a turn running) runs in the sandbox guest, never in a tagged build on the operator's laptop:

```
scripts/sandbox-up.sh <run-id> <tagged.app> --agents claude,codex,grok
scripts/sandbox-agent.sh <run-id> launch <claude|codex|grok> <brief.md> --title lc-claude
scripts/sandbox-agent.sh <run-id> c11 new-panel --workspace workspace:2 --no-focus  # any guest c11 command; this one makes a shell panel
scripts/sandbox-agent.sh <run-id> c11 send --workspace workspace:2 --panel panel:12 "c11 mailbox send --to lc-claude --body 'reply PONG'"
scripts/sandbox-agent.sh <run-id> screen panel:6 --workspace workspace:2 --lines 60
scripts/sandbox-down.sh <run-id>
scripts/sandbox-agent.sh <run-id> verify-clean            # after down; --control while up proves the scan sees guest files
```

`--agents` copies the Tart host's installed agent CLIs into the clone and stages one access credential per kind from the Overwatch seat logins on that host (`seat.sh export-cred`). Credentials go host to guest on SSH stdin and live only in the clone; the golden image never holds one, and `verify-clean` searches its disk for them after `sandbox-down`. `launch` delivers the brief as a file pointer through the guest's `c11 launch-agent`, opts the panel into mailbox push, and waits for the composer. `mailbox send` needs a sender panel, so send mail from a shell panel inside the guest workspace, as above; that is also what an agent sees. An operator draft is `c11 send --raw --no-submit`. A kind whose account is out of quota starts logged in and then shows the provider's limit screen: read the screen before calling a delivery failure. `C11_SANDBOX_CLAUDE_ACCOUNT` picks the Claude call-sign.

## Launch discipline

- Launch **only tagged builds** (`./scripts/reload.sh --tag <tag>`, or `./scripts/launch-tagged-automation.sh <tag> --qa fresh`). Never `open` an untagged `c11 DEV.app` — it conflicts with the operator's running instance. For a click, drag, or activation check, pass that `.app` to `scripts/sandbox-up.sh` instead of opening it on the operator's session.
- Tagged builds may stay behind production during socket work: c11 holds a user-initiated activity while a socket client is connected and for 60 seconds after the last disconnect. Shell telemetry sends a socket report every 45 seconds, so an open shell keeps the activity held and the idle release rarely fires; the activity still allows system idle sleep.
- Suppress the startup dialogs for automation: `C11_QA_LAUNCH=fresh` (the skills-install sheet, the resume picker, and the notifications-off sheet otherwise block coordinate-driven UI). `reload.sh --tag` does **not** set it; export it yourself or use `launch-tagged-automation.sh --qa`.
- Quit only **your** build when done — `kill <your-pid>`, never a blanket match on `c11`.

## Handing validation to a fresh agent

A watched validation pass runs in a fresh context, so the result doesn't inherit the builder's assumptions. Open a new panel, start interactive `codex --yolo` (never `codex exec`, which the operator can't watch), and send a file-backed prompt naming the tagged app and window, the scenario, success criteria, safety boundaries, expected artifacts, and your workspace and panel refs so it can report back with `c11 send`. Works across harnesses: Claude can hand to Codex, Codex to another Codex panel.

## Reading what the app actually did

- **Capture stdout by launching the binary directly.** `open` sends it nowhere, and libraries that
  log with `print`/`fputs` rather than `os_log` are then invisible to `log stream` too. Run
  `"<app>/Contents/MacOS/c11" > /tmp/<tag>-stdout.log 2>&1 &` with the same env
  `launch-tagged-automation.sh` sets (`C11_SOCKET_MODE`, `C11_SOCKET_PATH`, `CMUXD_UNIX_PATH`,
  `C11_DEBUG_LOG`, `C11_QA_LAUNCH`), unsetting the inherited `C11_*` vars first. This is how
  you read an SDK's own debug output instead of inferring it.
- **Wedge the main thread from outside, with no code seam**, when you need a real beachball:

  ```bash
  lldb -p <pid> -b \
    -o 'expr -l objc -- (void)[[NSThread class] performSelectorOnMainThread:@selector(sleepUntilDate:) withObject:[NSDate dateWithTimeIntervalSinceNow:12.0] waitUntilDone:NO]' \
    -o detach
  ```

  lldb stops every thread while attached, so no watchdog sees a false hang; the block runs only once
  the process resumes. Note the stall the watchdog measures includes the attach time, and the
  attach gets slower as you repeat it — pace episodes rather than firing them back to back.

## Prove it, don't assert it

- Capture before/after artifacts for any claim about visible behavior. For size/layout changes, seed terminals with distinctive, size-revealing content so the delta is unmistakable across areas.
- "It executed" is not enough. Inspect `c11 tree --no-layout` before calling a run good: if areas are too small for a human to read, rebalance and count that as part of validation, not cleanup.
- Prefer repeatable harness scenarios over one-off manual runs, and feed what you learn back into reusable scenarios and this skill.
- A failure seen only through synthetic input (`cliclick`, AppleScript clicks) is unconfirmed. Before you file it as a bug, reproduce it through a second path: an accessibility press (`perform action "AXPress"`), the keyboard, or the operator's own click. Prominent and animated buttons are the usual misses. Until then, report it as "synthetic-input only" at low priority. *(v1.1.2 smoke: a "Close button ignores clicks" bug filed at high priority from `cliclick` alone closed fine under Atin's real mouse.)*
- `cliclick` posts events with timestamp 0 and click count 0, so menu items and buttons that check for a real click ignore them. Never use it to prove a button or menu works. Post a timestamped HID mouse-down and mouse-up with click count 1, and find the target by its accessibility name, never by a fixed offset that drifts with layout. *(c11 1.7.5 run: two proofs failed on `cliclick` alone, a link-confirmation button and a Back menu item; both worked with a correct click.)*
