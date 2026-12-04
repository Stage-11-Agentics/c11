# c11 Socket API Reference

The **v2 JSON socket protocol** for programmatically controlling c11 over a Unix domain socket. Every workspace, area, panel, browser, and theme is addressable from outside the process, so agents can compose their own environment without the operator in the loop.

> This reference is generated against the v2 method dispatch in `Sources/TerminalController.swift`. The **method index** below groups the dotted v2 methods; `c11 capabilities` is authoritative for what a running app accepts.

## Socket configuration

| Build | Default socket path |
|-------|---------------------|
| Release (stable) | `~/Library/Application Support/c11/c11.sock` |
| Debug | `$(getconf DARWIN_USER_TEMP_DIR)c11/c11-debug.sock` |
| Tagged debug | `$(getconf DARWIN_USER_TEMP_DIR)c11/c11-debug-<tag>.sock` (a tag over about 29 characters gets a shortened name ending in a hash) |
| Staging, nightly | `$(getconf DARWIN_USER_TEMP_DIR)c11/c11-staging.sock`, `…/c11-nightly.sock` |

Non-release sockets live in c11's per-user folder (0700), never at fixed `/tmp` names another local account could take. A non-release build also keeps its older `/tmp/c11-<channel>.sock` name as a link to its socket, for terminals that still carry that name. The CLI refuses a socket whose listener runs as another user.

Override the path with the `C11_SOCKET_PATH` environment variable (the CLI also reads `C11_SOCKET`). Inside a c11 terminal, `C11_SOCKET_PATH` is injected automatically so a spawned process talks to its own c11.

## Access modes

The socket is gated. The mode is set in Settings or via `C11_SOCKET_MODE`:

| Mode | Meaning |
|------|---------|
| `off` | Socket disabled |
| `c11Only` | Only processes started inside c11 terminals may connect (**default**) |
| `automation` | Broader automation access |
| `password` | Requires a shared secret |
| `allowAll` | Any local process may connect, no auth — unsafe (`C11_SOCKET_MODE=allowAll`) |

Mode parsing is punctuation- and case-insensitive: `c11-only` / `c11_only` normalize to `c11Only`, `allow-all` / `allow_all` to `allowAll`. Legacy values `full` (→ `allowAll`) and `notifications` (→ `automation`), and the pre-rename `cmux-only` alias, are still accepted for compatibility. For stable/nightly builds an env override additionally requires `C11_ALLOW_SOCKET_OVERRIDE=1`.

**Stay connected until the reply arrives.** In `c11Only`, c11 identifies a caller when it accepts the connection, and the kernel can name a caller only while it is still connected. A client that writes a request and closes without reading the reply gets nothing run. Read the reply, or shut down only the sending side, or call the `c11` CLI, which does this.

**Request size.** One request line may be up to 64 MiB; a longer one is answered `ERROR: request_too_large` and the connection is closed. A connection the gate refuses, or one that has not logged in yet in `password` mode, is closed once it has sent 1 MiB of an unfinished line.

## Protocol — newline-delimited JSON

One JSON request per line; one JSON response per line (any newlines inside a response are escaped to `\n` so each response stays on a single line).

**Request**

```json
{"id": "req-1", "method": "workspace.list", "params": {}}
```

- `method` (string, required) — a dotted `domain.method` from the index below.
- `id` (any, optional) — echoed back on the response.
- `params` (object, optional) — method arguments; defaults to `{}`.

**Success response**

```json
{"id": "req-1", "ok": true, "result": {"workspaces": [ ... ]}}
```

**Error response**

```json
{"id": "req-1", "ok": false, "error": {"code": "invalid_request", "message": "Missing method"}}
```

Protocol-level error codes: `invalid_utf8`, `parse_error`, `invalid_request`, `invalid_dispatch`, `encode_error`. Before dispatch, the access gate may answer `hc_inventory_pending` (c11's terminal list is still loading; retry on the same connection) or `hc_caller_not_owned` (the caller is not inside c11). Individual methods return their own domain-specific codes in the same `error` envelope.

**Example round-trip**

```bash
SOCK="${C11_SOCKET_PATH:-$(getconf DARWIN_USER_TEMP_DIR)c11/c11-debug.sock}"
printf '%s\n' '{"id":"ping","method":"system.ping","params":{}}' | nc -U "$SOCK"
# → {"id":"ping","ok":true,"result":{"pong":true}}
```

## CLI

The `c11` CLI wraps these methods: e.g. `c11 list-workspaces` → `workspace.list`, `c11 identify` → `system.identify`, `c11 capabilities` → `system.capabilities`. The `cmux` command is a compatibility alias that dispatches to the same binary. Run `c11 --help` for the full command surface, and `c11 capabilities` on a running instance for the authoritative method list of that build.

## Method index

Dotted v2 methods, grouped by domain. Method names are stable identifiers; arguments travel in `params` and results in `result`. The `debug.*` domain is a set of test/automation hooks and is only meaningful on debug/tagged builds.

### Agents (`agent.*`) — 1

- `agent.launch` — launch a typed coding agent into a new panel or fresh workspace: per-kind invocation, model/effort flags, identity env + metadata at birth, refs returned. The result includes `cwd`, `cwd_source`, matched project `config_source` (or null), legacy `warnings`, and structured `warning_details`. See `docs/launch-agent-reference.md`.

### System (`system.*`) — 5

- `system.brand`
- `system.capabilities`
- `system.identify`
- `system.ping`
- `system.tree`

### Windows (`window.*`) — 5

- `window.close`
- `window.create`
- `window.current`
- `window.focus`
- `window.list`

### Workspaces (`workspace.*`) — 27

- `workspace.action`
- `workspace.apply`
- `workspace.clear_metadata`
- `workspace.close`
- `workspace.create`
- `workspace.current`
- `workspace.export_blueprint`
- `workspace.get_metadata`
- `workspace.get_root`
- `workspace.last`
- `workspace.list`
- `workspace.list_blueprints`
- `workspace.move_to_window`
- `workspace.next`
- `workspace.parse_blueprint`
- `workspace.previous`
- `workspace.remote.configure`
- `workspace.remote.disconnect`
- `workspace.remote.reconnect`
- `workspace.remote.status`
- `workspace.remote.terminal_session_end`
- `workspace.rename`
- `workspace.reorder`
- `workspace.select`
- `workspace.set_custom_color`
- `workspace.set_metadata`
- `workspace.set_root`

### Panels (`panel.*`) — 28

- `panel.action`
- `panel.cancel_flash`
- `panel.clear_history`
- `panel.clear_metadata`
- `panel.close`
- `panel.create`
- `panel.current`
- `panel.drag_to_split`
- `panel.focus`
- `panel.get_metadata`
- `panel.get_titlebar_state`
- `panel.health`
- `panel.input_state`
- `panel.list`
- `panel.locate`
- `panel.move`
- `panel.read_selection`
- `panel.read_text`
- `panel.refresh`
- `panel.reorder`
- `panel.send_key`
- `panel.send_text`
- `panel.set_custom_color`
- `panel.set_metadata`
- `panel.set_titlebar_collapsed`
- `panel.set_titlebar_visibility`
- `panel.split`
- `panel.trigger_flash`

### Areas (`area.*`) — 13

- `area.break`
- `area.clear_metadata`
- `area.confirm`
- `area.create`
- `area.focus`
- `area.get_metadata`
- `area.join`
- `area.last`
- `area.list`
- `area.panels`
- `area.resize`
- `area.set_metadata`
- `area.swap`

### Browser (`browser.*`) — 84

- `browser.addinitscript`
- `browser.addscript`
- `browser.addstyle`
- `browser.back`
- `browser.check`
- `browser.click`
- `browser.console.clear`
- `browser.console.list`
- `browser.cookies.clear`
- `browser.cookies.get`
- `browser.cookies.set`
- `browser.dblclick`
- `browser.dialog.accept`
- `browser.dialog.dismiss`
- `browser.download.wait`
- `browser.errors.list`
- `browser.eval`
- `browser.fill`
- `browser.find.alt`
- `browser.find.first`
- `browser.find.label`
- `browser.find.last`
- `browser.find.nth`
- `browser.find.placeholder`
- `browser.find.role`
- `browser.find.testid`
- `browser.find.text`
- `browser.find.title`
- `browser.focus`
- `browser.focus_webview`
- `browser.forward`
- `browser.frame.main`
- `browser.frame.select`
- `browser.geolocation.set`
- `browser.get.attr`
- `browser.get.box`
- `browser.get.count`
- `browser.get.html`
- `browser.get.styles`
- `browser.get.text`
- `browser.get.title`
- `browser.get.value`
- `browser.highlight`
- `browser.hover`
- `browser.input_keyboard`
- `browser.input_mouse`
- `browser.input_touch`
- `browser.is.checked`
- `browser.is.enabled`
- `browser.is.visible`
- `browser.is_webview_focused`
- `browser.keep_live`
- `browser.keydown`
- `browser.keyup`
- `browser.navigate`
- `browser.network.requests`
- `browser.network.route`
- `browser.network.unroute`
- `browser.offline.set`
- `browser.open_split`
- `browser.panel.close`
- `browser.panel.list`
- `browser.panel.new`
- `browser.panel.switch`
- `browser.press`
- `browser.reload`
- `browser.screencast.start`
- `browser.screencast.stop`
- `browser.screenshot`
- `browser.scroll`
- `browser.scroll_into_view`
- `browser.select`
- `browser.snapshot`
- `browser.state.load`
- `browser.state.save`
- `browser.storage.clear`
- `browser.storage.get`
- `browser.storage.set`
- `browser.trace.start`
- `browser.trace.stop`
- `browser.type`
- `browser.uncheck`
- `browser.url.get`
- `browser.viewport.set`
- `browser.wait`

### Theme (`theme.*`) — 10

- `theme.clear_active`
- `theme.diff`
- `theme.dump`
- `theme.get`
- `theme.inherit`
- `theme.list`
- `theme.paths`
- `theme.reload`
- `theme.set_active`
- `theme.validate`

### Conversations (`conversation.*`) — 6

- `conversation.claim`
- `conversation.clear`
- `conversation.get`
- `conversation.list`
- `conversation.push`
- `conversation.tombstone`

### Mailbox (`mailbox.*`) — 1

- `mailbox.resolve`

### Notifications (`notification.*`) — 5

- `notification.clear`
- `notification.create`
- `notification.create_for_panel`
- `notification.create_for_target`
- `notification.list`

### Markdown panels (`markdown.*`) — 2

- `markdown.get_content`
- `markdown.open`

### Snapshots (`snapshot.*`) — 5

- `snapshot.create`
- `snapshot.list`
- `snapshot.list_sets`
- `snapshot.restore`
- `snapshot.restore_set`

### Feedback (`feedback.*`) — 2

- `feedback.open` (`window_id` or `workspace_id`, else the window of the caller's own panel (`caller_panel_id`, which the CLI sends), else c11's frontmost window; a named window or workspace that resolves to nothing is `not_found`; never activates c11, and `activate` is ignored)
- `feedback.submit`

### Sidebar (`sidebar.*`) — 1

- `sidebar.state`

### Settings (`settings.*`) — 4

- `settings.open` (`target`: `keyboardShortcuts` or `machines`; opens Settings without activating c11 or taking the key window, and `activate` is ignored)
- `settings.shortcuts.list` (every action: `action`, `label`, `shortcut`, `display`, `default_shortcut`, `default_display`, `customized`)
- `settings.shortcuts.set` (`action`, `shortcut` as a combo such as `ctrl+opt+cmd+x` or `none`; applies live through the Settings path and returns `previous` and `conflicts`)
- `settings.shortcuts.reset` (`action`, or `all: true`)

### Session (`session.*`) — 1

- `session.save`

### App (`app.*`) — 3

- `app.focus_override.set`
- `app.restart`
- `app.simulate_active`

### Auth (`auth.*`) — 1

- `auth.login`

### Debug (`debug.*`) — 43

- `debug.app.activate`
- `debug.bonsplit_underflow.count`
- `debug.bonsplit_underflow.reset`
- `debug.browser.address_bar_focused`
- `debug.browser.favicon`
- `debug.browser.simulate_web_content_termination` (DEBUG only; browser target via `workspace_id` and `panel_id`; returns `scheduled`, with recovery queued for the next main turn)
- `debug.command_palette.rename_input.delete_backward`
- `debug.command_palette.rename_input.interact`
- `debug.command_palette.rename_input.select_all`
- `debug.command_palette.rename_input.selection`
- `debug.command_palette.rename_panel.open`
- `debug.command_palette.results`
- `debug.command_palette.selection`
- `debug.command_palette.toggle`
- `debug.command_palette.visible`
- `debug.empty_area.count`
- `debug.empty_area.reset`
- `debug.feed_answer.hold_after_paste`
- `debug.flash.count`
- `debug.flash.reset`
- `debug.layout`
- `debug.mailbox.refuse_return_check`
- `debug.notification.focus`
- `debug.panel_rail.open`
- `debug.panel_sheet.detail`
- `debug.panel_sheet.hover`
- `debug.panel_sheet.motion_scale`
- `debug.panel_sheet.open`
- `debug.panel_snapshot`
- `debug.panel_snapshot.reset`
- `debug.panel_strip.scroll`
- `debug.portal.stats`
- `debug.session.round_trip`
- `debug.session.round_trip_workspaces`
- `debug.session.save_and_load`
- `debug.shortcut.set`
- `debug.shortcut.simulate`
- `debug.sidebar.visible`
- `debug.terminal.is_focused`
- `debug.terminal.read_text`
- `debug.terminal.render_stats`
- `debug.terminals`
- `debug.type`
- `debug.window.screenshot`
