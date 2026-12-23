# Command Reference (c11 Browser)

This maps common `agent-browser` usage to `c11 browser` usage.

## Direct Equivalents

- `agent-browser open <url>` -> `c11 browser open <url>`
- `agent-browser goto|navigate <url>` -> `c11 browser <panel> goto|navigate <url>`
- `agent-browser snapshot -i` -> `c11 browser <panel> snapshot --interactive`
- `agent-browser click <ref>` -> `c11 browser <panel> click <ref>`
- `agent-browser fill <ref> <text>` -> `c11 browser <panel> fill <ref> <text>`
- `agent-browser type <ref> <text>` -> `c11 browser <panel> type <ref> <text>`
- `agent-browser select <ref> <value>` -> `c11 browser <panel> select <ref> <value>`
- `agent-browser get text <ref>` -> `c11 browser <panel> get text <ref-or-selector>`
- `agent-browser get url` -> `c11 browser <panel> get url`
- `agent-browser get title` -> `c11 browser <panel> get title`

## Core Command Groups

### Navigation

```bash
c11 browser open <url>                        # opens in caller's workspace (uses C11_WORKSPACE_ID)
c11 browser open --operator-only --url-stdin  # a page no browser command reads or acts on; URL on stdin
c11 browser open --operator-only --url-stdin --handle-stdin  # and only this program re-points or closes; URL, then a random handle
c11 browser open --operator-only --hold --handle-stdin       # gives c11 the handle before there is a page; opens nothing
c11 browser open <url> --workspace <id|ref>   # opens in a specific workspace
c11 browser <panel> goto <url>
c11 browser <panel> back|forward|reload
c11 browser <panel> get url|title

c11 browser open <url> --allow-insecure-http   # consent to one plain-http navigation
c11 browser <panel> goto <url> --allow-insecure-http
```

> **Plain `http://`:** loopback hosts are allowed by default; any other plain-HTTP host either sheets a prompt for a human (`insecure_http: {"status": "prompted"}` in the payload) or, with no window to prompt on, fails with `insecure_http_blocked`. `--allow-insecure-http` consents for that one navigation to that one host.

> **Workspace context:** `browser open` targets the workspace of the terminal where the command is run (via `C11_WORKSPACE_ID`), even if a different workspace is currently focused. Use `--workspace` to override.

**Place browsers by anchor, never by focus.** `browser open`, `open-split`, and `new` anchor on the caller (`$C11_PANEL_ID`) unless `--panel` or `--area` is given. An open joins the workspace's view area (any area holding only browsers and markdown): the one to the anchor's right, else one holding a viewer it opened, else the nearest. Only a workspace with no view area gets a split beside the anchor, when space permits. A cross-workspace `--workspace` open adds a panel to an existing area without splitting. `--area <ref>` adds there without splitting. `open --panel <browser>` still navigates that browser in place; `--panel <terminal>` makes that terminal the anchor.

```bash
c11 browser open <url> --panel "$C11_PANEL_ID"
c11 browser open <url> --area area:3
```

### Browser profiles

```bash
c11 browser profiles list [--json]
c11 browser profiles add <name> [--json]
c11 browser profiles rename <name|id> <new-name> [--json]
c11 browser profiles clear <name|id> --yes [--json]
c11 browser profiles delete <name|id> --yes [--json]

c11 browser open <url> --profile <name|id> [--json]
c11 new-panel --type browser --profile <name|id> --url <url> [--json]
c11 new-area --type browser --profile <name|id> --url <url> [--json]
```

Profile selection is one-shot and does not update the later unscoped browser
preference. `list` returns `id`, `name`, `built_in`, and `in_use`. Names
are case-insensitive when unique; UUIDs are accepted. `clear` and `delete`
require `--yes`, never prompt, and refuse the built-in or an in-use profile.
Past their 8 s deadline they answer `operation_pending` when cleanup started
and is still running (the profile stays busy until it ends), or
`main_thread_timeout` when c11 never started it (nothing changed; retry).

### Snapshot and Inspection

```bash
c11 browser <panel> snapshot --interactive
c11 browser <panel> snapshot --interactive --compact --max-depth 3
c11 browser <panel> get text body
c11 browser <panel> get html body
c11 browser <panel> get value "#email"
c11 browser <panel> get attr "#email" --attr placeholder
c11 browser <panel> get count ".row"
c11 browser <panel> get box "#submit"
c11 browser <panel> get styles "#submit" --property color
c11 browser <panel> eval '<js>'
```

### Interaction

```bash
c11 browser <panel> click|dblclick|hover|focus <selector-or-ref>
c11 browser <panel> fill <selector-or-ref> [text]   # empty text clears
c11 browser <panel> type <selector-or-ref> <text>
c11 browser <panel> type <selector-or-ref> -- --literal   # after --, flag-like words are text
c11 browser <panel> press|keydown|keyup <key>
c11 browser <panel> select <selector-or-ref> <value>
c11 browser <panel> check|uncheck <selector-or-ref>
c11 browser <panel> scroll [--selector <css>] [--dx <n>] [--dy <n>]
```

### Wait

```bash
c11 browser <panel> wait --selector "#ready" --timeout-ms 10000
c11 browser <panel> wait --text "Done" --timeout-ms 10000
c11 browser <panel> wait --url-contains "/dashboard" --timeout-ms 10000
c11 browser <panel> wait --load-state complete --timeout-ms 15000
c11 browser <panel> wait --function "document.readyState === 'complete'" --timeout-ms 10000
```

### Session/State

```bash
c11 browser <panel> cookies get|set|clear ...
c11 browser <panel> storage local|session get|set|clear ...
c11 browser <panel> panel list|new|switch|close ...
c11 browser <panel> state save|load <path>
```

`cookies clear` requires a scope unless `--all` is explicit. Use `--name`,
`--domain`, `--url`, or `--path`; URL scopes respect cookie domain, path, and
secure-cookie rules, so a host substring does not clear an unrelated origin.
`state load` waits for the saved URL's navigation to finish on the expected
origin before applying localStorage/sessionStorage. A failed or wrong-origin
navigation returns an error without writing storage.
Load refuses symlinks, non-regular files, files not owned by you, files writable
by group or others, files with an allow ACL, and files over 64 MiB. Relative
paths resolve against the CLI's working directory; `~` expands to your home
directory.
Snapshot, DOM actions/queries, screenshot, telemetry/dialog, storage,
script/style, cookie and state waits run on socket workers. Navigation and
optional post-action snapshots keep pending WebKit callbacks off the main
queue, so unrelated workspace and panel commands remain available.
A fresh browser refuses document-dependent operations with `no_document`;
init scripts/styles can still be registered before its first navigation.
Timeouts return finite errors; later commands can use the same panel.
`state save` reports a cookie-read timeout instead of saving an empty cookie jar.

### Diagnostics

```bash
c11 browser <panel> console list|clear
c11 browser <panel> errors list|clear
c11 browser <panel> highlight <selector>
c11 browser <panel> screenshot
c11 browser <panel> download wait --timeout-ms 10000
```

## Maintainer Crash Recovery Probe (DEBUG only)

On a tagged QA build, call the socket method
`debug.browser.simulate_web_content_termination` with the browser's `workspace_id`
and `panel_id`. `scheduled: true` means recovery was queued; wait for the next
main turn and page load before inspecting the URL or taking a snapshot. Duplicate
calls while pending return `scheduled: false`. For the same URL within ten seconds,
the first termination restores the URL, the second shows the existing error page,
and further terminations do not create another view. Use synthetic pages only.

## Agent Reliability Tips

- Use `--snapshot-after` on mutating actions to return a fresh post-action snapshot.
- Re-snapshot after navigation, modal open/close, or major DOM changes.
- Prefer short handles in outputs by default (`panel:N`, `area:N`, `workspace:N`, `window:N`) within the current c11 process; they start over after a restart, so store the panel UUID from `c11 --id-format both tree --json` for later targeting.
- Use `--id-format both` only when a UUID must be logged/exported.

## Known WKWebView Gaps (`not_supported`)

- `browser.viewport.set`
- `browser.geolocation.set`
- `browser.offline.set`
- `browser.trace.start|stop`
- `browser.network.route|unroute|requests`
- `browser.screencast.start|stop`
- `browser.input_mouse|input_keyboard|input_touch`

See also:
- [snapshot-refs.md](snapshot-refs.md)
- [authentication.md](authentication.md)
- [session-management.md](session-management.md)
