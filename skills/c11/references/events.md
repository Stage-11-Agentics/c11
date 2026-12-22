# c11 Events Stream

c11 emits a **file-first pub/sub log** of everything structural that happens inside a running process — panels opening and closing, workspace selection, metadata edits, liveness flips, waiting edges, mailbox traffic. Each running c11 writes an append-only NDJSON file; any process may `tail -f` it directly. This is the push counterpart to per-panel [metadata](metadata.md)'s pull-on-demand model: metadata answers *what is the state now*, the events stream answers *what just changed*.

**The file is the contract.** The CLI (`c11 events tail`) is sugar over reading that file — it works with no running app, and a consumer that wants the raw bytes never has to touch c11 at all.

## Contents

- [File & format](#file--format)
- [Envelope](#envelope)
- [v2 taxonomy](#v2-taxonomy)
- [Stream-control markers](#stream-control-markers)
- [CLI](#cli)
- [Consumer patterns](#consumer-patterns)
- [Guarantees & non-guarantees](#guarantees--non-guarantees)

## File & format

- **Per-instance NDJSON log** at `~/Library/Application Support/c11/events/events-<instance>.ndjson`, one JSON object per line. The `<instance>` id is `<launch-tag-or-bundleid>-<launch>` (e.g. `com.stage11.c11-1830211447`), where `<launch>` is a random positive integer minted per launch, so a reused pid never shares an id; the pid is in the `log.opened` payload. Logs from older builds end in the pid instead and stay readable — **every running c11 process writes its own file**, so a machine with three c11 windows open across two launches has multiple logs.
- **Owner-only.** Event files are `0600` and the `events/` directory `0700`, because `panel.input_sent`, `mailbox.accepted` and `flag.lowered` can carry sent text. Every retention checkpoint, starting at launch, tightens older files (1.0 wrote `0644`).
- **Bounded history.** Generations whose last write is older than the retention age (14 days by default), or past the build's 64 MiB budget, are deleted, oldest first; see [retention](#local-activity-history-c11-349). Old instance logs disappear; the file a running c11 is writing never does, but it rolls daily so its text ages too.
- **Newest-by-mtime is "current."** The CLI defaults to the most recently written instance log; target another with `--instance`. When that instance's log no longer exists, a one-shot tail prints a `note:` on stderr and exits 0; `--follow` waits for it to appear.
- **`log.opened` begins each instance's log.** Its payload carries the `pid` and its first emitted `seq` is **1**. The counter is per instance, not the lifecycle journal's committed sequence; do not resume a journal cursor from an events file.
- **Rotation at a size cap (~8 MiB) and daily.** The live file is rolled at the cap, and at the first health or daily checkpoint after it has been written for a day, to `events-<instance>.ndjson.1` (older numbered generations are retained within the build’s age and byte budget). The fresh file opens with a `log.rotated` marker as its **first line**; `seq` **continues** across the roll (it is monotonic for the whole instance — only a new `log.opened`/instance resets it). `c11 events tail --follow` is rotation-aware: on the roll it drains the tail of the `.1` file, then continues on the fresh file, so a follower doesn't lose its place.

Schema: **`spec/event-envelope.v2.schema.json`** is the source of truth — every line must validate against it. One `EventEnvelope` serializes to exactly one line. Event logs written by older builds still contain v1 lines (`v` 1, with `surface` / `pane` subject fields and the older type names), and readers accept both. v1 lines validate against `spec/event-envelope.v1.schema.json`.

## Envelope

Every line is a flat JSON object. Five fields are required; the subject refs and `payload` are optional and present only when they apply.

| Field | Type | Required | Notes |
|-------|------|----------|-------|
| `seq` | int (≥ 0) | yes | Monotonic per instance, assigned on the writer's serial queue so file order and seq order always agree. **The write-order oracle**, not title-change order: a pending OSC tail can follow unrelated events emitted after its last change. |
| `ts` | string | yes | ISO-8601 / RFC3339 UTC with fractional seconds and `Z` (`2026-07-07T08:20:00.123Z`). Captured on the emitting thread. May invert relative to `seq` across racing threads or when an OSC title tail is deferred for its sixty-second window. **Approximate ordering only.** |
| `type` | string | yes | Dotted event type from the closed v2 enum (below). Matches `^[a-z][a-z0-9_.]*$`. |
| `instance` | string | yes | The emitting process's instance id. Namespaces `seq`. |
| `v` | int | yes | Schema version, `2`. Integer, not a string. Bumps are breaking. |
| `workspace` | UUID string | no | Subject workspace this event concerns. |
| `panel` | UUID string | no | Subject panel this event concerns. |
| `area` | UUID string | no | Subject area this event concerns. |
| `payload` | object | no | Type-specific detail, keyed by `type`. Omitted (not `null`) when empty. |

## v2 taxonomy

The taxonomy types below are the closed v2 enum. The envelope fields `workspace` / `panel` / `area` mark which subject refs are populated; `payload` shows the type-specific shape.

| `type` | Subject refs | Payload | Notes |
|--------|--------------|---------|-------|
| `panel.created` | workspace + panel | `{kind, title?, parent_panel_id, origin, origin_detail}` | A new panel opened. `kind` is terminal / browser / markdown. `parent_panel_id` is its known creator UUID or `null`; roots and unknown creators are explicit. `origin` is `operator`, `panel`, `app`, `external` or `unknown`; `origin_detail` is the app reason (`launch`, `restore`, `chaos`) or `null`. A panel moved between workspaces keeps its first origin. |
| `panel.closed` | workspace + panel | — | Panel torn down. |
| `flash.requested` | workspace + panel | `{request_id, source, requested_at_ms}` | Enabled pulse accepted. Source is `socket`, `panel_link`, `focus`, or `persistent`. Only the initial pulse of a persistent request is recorded; timer repeats animate without new events. |
| `flash.drawn` | workspace + panel | `{request_id, source, channel, requested_at_ms, drawn_at_ms, latency_ms}` | Visible sidebar renderer actually painted the pulse (`channel: sidebar`). Times are Unix milliseconds; latency uses uptime. Hidden, unmounted, expired or superseded-before-paint rows emit no draw. This is a renderer timestamp, not display scanout or confirmation from the panel's independent renderer. Multiple visible sidebars can each emit this event for the same request ID. |
| `workspace.reordered` | none (window-scoped) | `{window_id, final_workspace_ids}` | Applied batch order changed. Dry-run, no-op and rejected batches emit nothing. |
| `display.changed` | — | `{displays, added, removed}` | A display connected or disconnected, or the arrangement, resolution, scale or visible frame (menu bar, Dock) changed. `displays` is the full `display list` shape; `added` / `removed` are display UUIDs (each display's `uuid`). Debounced; an unchanged set emits nothing. |
| `window.moved` | none (window-scoped) | `{window_id, name, theme, window_number, frame, display, frame_on_display, visible_fraction, state, source, display_changed, previous_display_id}` | A main window settled in a new frame or on a new display (debounced 0.4 s, so a drag emits once). The window fields are the `list-windows --json` shape; frames are global points, top-left origin at the main display. `source` is `socket` for `window move`, else `app` (the operator, or macOS rearranging displays). `previous_display_id` is the prior display's UUID, null on a window's first report. |
| `area.split` | workspace + area | `{original_area_id, orientation, container_frame, frame, original_frame}` | An area split in two; `area` is the new area. `orientation` is `horizontal` (side by side) or `vertical` (stacked). Frames are `{x, y, width, height}` in window points, top-left origin, or `null` before the workspace was ever laid out. Match a stray divider's x in a portal snapshot against these frames. |
| `area.closed` | workspace + area | `{last_frame}` | An area closed. `last_frame` is its last known frame in window points, or `null`. |
| `workspace.selected` | selected workspace | `{previous?, cause, method?, caller_panel_id?}` | Operator selection. `cause` is `sidebar`, `shortcut`, `palette`, `notification`, `jump`, `menu`, `socket`, `close_fallback`, `restore`, or `create`. Socket fields identify the method and calling panel when known. |
| `workspace.switch_blocked` | requested workspace | `{target, method, caller_panel_id}` | Socket attempt refused before selection changes. `caller_panel_id` is the peer TTY's panel, or the supplied caller UUID when no TTY is available; null means unknown. |
| `metadata.changed` | workspace + panel | `{scope, key, value?, prior?, source, title_change_count?, last_changed_at?}` | A canonical/non-canonical metadata write landed. `scope` ∈ `panel`\|`area`; `source` is the precedence tier (`explicit`\|`declare`\|`osc`\|`derived`\|`heuristic`). Coalesced OSC title tails add the meaningful change count and the latest change's RFC3339 UTC timestamp. **`progress` is excluded** (flood control); this covers `status`/`title`/`description` (+`role`/`task`/`model`). See [metadata.md](metadata.md). |
| `metadata.changed` | workspace + panel | `{scope:"panel", key, value?, prior?, source:"derived", reason, by_panel_id?, conversation_id?}` | c11 moved one mailbox identity key (`mailbox.address`, `mailbox.role`, `mailbox.subscribe`, `mailbox.delivery`, `mailbox.doorbell`) on this panel; one event per key. `reason` is `mailbox_address_taken` (another panel of the workspace, `by_panel_id`, set the same address), `mailbox_resume_skipped` (recovery did not resume the conversation), `mailbox_new_agent` (another agent process started in the panel) or `mailbox_conversation_returned` (the kept keys went back). `conversation_id` is the conversation the keys are kept with or returned to. Filter with `--filter type=metadata.changed`. |
| `metadata.changed` | workspace, no panel | `{scope:"workspace", changed_keys, removed_keys, source, revision, values, prior}` | A workspace JSON transaction or C11.md captain default changed. `source` is the writing tier (`explicit`\|`declare`\|`osc`\|`heuristic`), or `derived` when the C11.md default changes the effective value or provenance. `values` and `prior` include changed canonical keys only; opaque custom values are not copied into history. Read the current object with `get-workspace-metadata`. Session restore, rejected writes, and identical writes emit nothing. |
| `metadata.changed` | none (no workspace, no panel) | `{scope:"workspace_group", group_id, changed_keys, removed_keys, source, revision, values, prior}` | A workspace group's JSON object changed. `values` and `prior` carry only changed canonical keys, as for workspaces. Read the object with `get-workspace-metadata --group <ref>`. |
| `liveness.derived` | workspace + panel | `{state}` | Derived agent activity, `state` ∈ `working`\|`idle`. Emitted on an actual derived working↔idle transition, computed from shell-activity ground truth; a settle back to the absent/unknown state emits nothing. |
| `waiting.entered` | workspace + panel? | — | The "agent is waiting" edge — the unread-notification transition, per workspace. |
| `waiting.left` | workspace + panel? | — | Paired exit edge for `waiting.entered`. This name stays; it is never `waiting.exited`. |
| `lifecycle.changed` | workspace + panel | `{panel, agent, from, to, reason}` | One applied journal phase change. `from` is null on the first event. `reason` is `approval`, `question`, `plan_review`, or null. A repeat observation emits nothing. |
| `flag.raised` | workspace + panel | `{reason, caller_panel_id, by, kind?}` | A sticky flag went up. A named flag adds `kind: {id, name, color, emoji}`, the kind as it was at the raise; a generic flag omits `kind`. An edit of a raised flag's reason or kind writes another `flag.raised`. `caller_panel_id` is the UUID of the panel that issued the call (null only for an operator-originated call outside c11); `by` ∈ `operator`\|`agent`. Agent-originated raises without a caller UUID are rejected. |
| `flag.lowered` | workspace + panel | `{by, answer?, answer_bytes?, text_recorded?}` | Flag cleared. `by` ∈ `operator`\|`agent`; only a successful `feed answer` that lowers its original flag epoch adds `answer`. With text recording on, the answer is retained in local activity history, never in the structural journal. With text off, only `answer_bytes` and `text_recorded: false` remain. Other lower paths omit it; operator dismissal without an answer means *seen and deferred*. |
| `flag.suppressed` | workspace + panel | `{by, delegated_by?, prior_delegated_by?}` | Routine attention withheld for this panel. This historical event name also records a delegate; `delegated_by` is the new owner panel UUID when known, and `prior_delegated_by` appears when ownership changes. `by` ∈ `operator`\|`agent`\|`c11` (`c11` marks automatic release lifecycle work). Existing consumers keep receiving this one event name. |
| `flag.unsuppressed` | workspace + panel | `{by, delegated_by?}` | Delegation lifted; routine attention signals resume. `delegated_by` is the former owner UUID when known. `by` ∈ `operator`\|`agent`\|`c11`. Existing consumers keep receiving this one event name. |
| `notification.flag` | workspace + panel | `{action, cause, identifier, level, sound, sound_source?, sound_requested?, sound_fallback?, kind?, source_host, panel}` | One per change to a flag's system alert. `action` ∈ `posted`\|`replaced`\|`skipped_operator_looking`\|`failed`\|`removed`; `cause` ∈ `raised`\|`revised`\|`lowered`\|`opened`\|`closed`\|`stale_at_launch`; `level` is `time_sensitive`; `sound` is the sound the alert played (`Hero`, `none`, `file:<id>`, ...); `sound_source` ∈ `kind`\|`flag`\|`fallback`; `sound_requested` and `sound_fallback` (`missing_file`\|`unplayable`\|`copy_failed`) appear when a chosen file could not play; `kind` is the flag kind's id; `source_host` is `local` or the machine a relayed raise came from, on removals too (`sound` and `source_host` are `unknown` for an alert an older build left). Carries no reason text. |
| `notification.routine` | workspace + panel | `{action, channel, identifier, sound, sound_source, sound_requested?, sound_fallback?, panel}` | One per routine system notification. `action` ∈ `posted`\|`failed`; `channel` ∈ `turn_end`\|`needs_you`; `sound` is what it played (`none` at the Quiet stop); `sound_source` ∈ `channel`\|`fallback`\|`level`; the fallback fields as for `notification.flag`. Carries no title or body. |
| `mailbox.accepted` | workspace | `{id, from, bytes, text_recorded, body?, body_ref?, to?, topic?, reply_to?, in_reply_to?, urgent?, truncated?}` | A mailbox message was accepted onto the bus. `body` is recorded in full up to 256 KiB; larger values carry the first UTF-8-safe 256 KiB and `truncated: true`. |
| `panel.input_sent` | workspace + panel | `{caller_panel_id, caller_title, target_title, kind, text?, bytes, submitted, text_recorded?, truncated?, queued?}` | A socket send reached or queued input for the target PTY. `kind` is `text` or `key`; `text` is full up to 256 KiB, then UTF-8-safe truncated with `truncated: true`. `queued: true` means the target panel was not attached yet. Caller refs/titles are null when the caller is unknown (outside c11, or the v1 text protocol). |
| `mailbox.delivered` | workspace + panel? | `{id, recipient, via, sender_panel_id?}` | A mailbox message reached a recipient. `via` is `push`, `drain`, or `inbox`. An `inbox` copy carries `sender_panel_id` when the dispatcher stamped the sending panel. |
| `mailbox.native_unconfirmed` | workspace + panel | `{delivery_id, panel_id, claude_session_id, route, reason}` | Once per Claude attempt that misses its first confirmation window, including a later accepted attempt. `route` is `claude_inbox`; `reason` is `unconfirmed`, `timeout`, or an explicit bridge `refused` (reserved). The bound Claude session UUID is null for legacy bridges. No token, body, or transcript text. |
| `app.relaunched` | — | `{prior_shutdown, prior_launched_at, restarted_at, record, refs}` | Once per launch that followed an earlier run, before any resume decision. `prior_shutdown` is `clean`, `dirty` (a crash) or `unknown`. `refs` maps `window`, `workspace`, `area` and `panel` to `[{old_ref, id}]` from the previous run, so a watcher holding `panel:12` from before the restart finds the same UUID; a crash leaves the refs from its last autosave. `record` is `quit`, `autosave` or null, and `prior_launched_at` is null without one. Resolve the UUID's current ref with `c11 --id-format both tree --json`. |
| `conversation.resume.mode` | — | `{mode}` | The resolved recovery mode (`clean`, `dirty`, or `no-resume`) once per app launch. |
| `conversation.resume.decision` | workspace + panel | `{kind, conversation_id, mode, decision, skip_code, reason?}` | One outcome for each restored agent candidate. `decision` is `command` or `skip`; `skip_code` is null for a command. |
| `conversation.resume.refused` | workspace + panel | `{reason_code, agent_kind, kind, conversation_id, stage}` | A resume refused before any decision, because hc reports an agent still running in the panel's terminal (`reason_code` `live-agent`). No `conversation.resume.decision` follows. `stage` is `plan`, `scrape`, `hc-restore`, `hc-recovery`, `submit` or `cli` (`c11 conversation resume`; a dry run logs nothing). |
| `conversation.startup_audit` | — | `{mode, outcome, seed_ms, markers_ms, classify_ms, collect_ms_by_kind, commit_ms_by_kind, total_ms, main_seed_wait_ms, panels_by_tier, scrape_dependent_panels, scrape_failures_by_kind}` | Once per launch, after every startup audit phase has finished. `outcome` is `complete` or `scrape_failed`; `panels_by_tier` counts typed agent panels as `causal`, `inferred`, `placeholder`, `none`. A failure is reported here and in skip reasons, never written to refs. |
| `hang.precursor` | — | `{cause, culprit, count, window_ms, span_ms, durations_ms, fingerprint}` | The main-thread watchdog saw `count` stalls sharing one fingerprint inside `window_ms` — the leading edge of a wedge, emitted before the long stall lands. `durations_ms` are the counted episodes oldest-first; `span_ms` is the wall time the run covered. At most one per fingerprint per window. `runloop-idle` never produces one. |
| `ask.opened` | workspace + panel | `{kind, source, source_rank, opened_at_ms, state, request_id, confirmation, blocking}` | A confirmed blocked ask entered the journal fold. Structural fields only: no prompt, options, plan text, or tool command. |
| `ask.closed` | workspace + panel | `{kind, source, source_rank, opened_at_ms, state, request_id, confirmation, blocking, resolution}` | That ask left the fold. `resolution` is `resumed`, `cancelled`, `unknown`, or null. Still no prompt text. |
| `terminal.ended_by_signal` | workspace + panel | `{terminal, core_id, signal, signal_name, outcome, agent_kind, found, ended_at}` | C11H-235. A signal c11 did not send (a stray `pkill -f`, a `kill` at the wrong pid) ended a local terminal's root. Exactly one per ended terminal and panel. `outcome` is `kept` (the panel holds a live agent conversation: it stays with Resume conversation, never resumed unasked) or `closed`. `found` is `live` (its attachment saw the end), `hidden` (a panel whose terminal was not attached) or `launch` (found ended at startup). `ended_at` is hc's end time, local ISO-8601; `agent_kind` is null when no agent was in front. |
| `agent.blocked` | workspace + panel | `{agent, reason, since_ms, source, detail, resets_at_ms, previous_reason}` | C11H-320. An agent's `blocked` verdict (as `c11 fleet` shows it) began, or changed to another reason (`previous_reason`). See [agent edges](#agent-edges). |
| `agent.unblocked` | workspace + panel | `{agent, reason, since_ms, cleared_by}` | That block ended on evidence. `cleared_by` is `turn_started`, `screen_cleared`, `cleared` (its source no longer reports it) or `gone` (the panel closed or its agent left). |
| `agent.stalled` | workspace + panel | `{agent, reason, since_ms, detail, threshold_seconds, last_progress_at_ms, turn_ended_at_ms, previous_reason}` | An agent's `stalled` verdict began: `no_progress` or `announced_work`. |
| `agent.unstalled` | workspace + panel | `{agent, reason, since_ms, cleared_by}` | The stall ended: `progress`, `turn_ended`, `turn_started`, `blocked` or `gone`. |
| `agent.restore_needs_operator` | workspace + panel | `{agent, state, phase, cause, signal, ended_at_ms, offers_resume, carried}` | After a host end, a seat's agent did not come back and waits for the operator (its restore record's `needs_operator`, as `c11 restore status` and fleet's `restore` show it; `c11 restore run --panel <ref>` brings it back). Once per seat and end per launch; `carried` marks an offer carried over from an earlier launch, announced again after each relaunch. `agent` is the saved conversation's kind. |
| `terminal.mass_signal_end` | — | `{mass_end_id, count, signals, signal_names, panels, started_at, auto_resume}` | C11H-235. Three or more `kept` ends whose hc end times fall within 5 s of the earliest, emitted once, 2 s after the third; the restore strip then offers Resume all. c11 raises no flag and posts no notification for it. `auto_resume` is the setting at that moment. Never for one or two ends, and never again on a relaunch for the same ends. |

`waiting.entered` and `waiting.left` stay the unread 0↔1 edges. A blocked ask is `lifecycle.changed` with `to` or `from` of `blocked` and the journal waiting reason. `waiting.left` is never renamed. Startup baseline publish, a reason-only change that stays blocked, and `duplicate_evidence` do not emit `lifecycle.changed`. The event log can drop a line; `c11 agents` is the recovery read. Do not rebuild a snapshot by tailing the log.

## Stream-control markers

Five additional `type` values are **not taxonomy members** — they are structural markers that let consumers detect instance boundaries, rotation, and backpressure drops. Treat them as control frames, not domain events.

| `type` | Payload | Meaning |
|--------|---------|---------|
| `log.opened` | `{pid}` | First line of an instance's log. `seq` starts here. |
| `log.rotated` | `{rolled_to}` | First line of the fresh post-rotation file; `rolled_to` names the `.1` file the prior contents moved to. `seq` continues (not reset). `rolled_to` is `null` when the live file was deleted or replaced out from under c11: nothing rolled, and every record in the deleted file is gone. c11 checks before each write, so only a write that races the check can be lost. If the path was replaced rather than deleted, the marker follows the replacement's content instead of opening the file. |
| `log.dropped` | `{count}` | Backpressure or failed writes shed `count` events. This marks incomplete coverage. |
| `log.policy` | `{enabled, analytics_enabled, keep_text, retention_days}` | Recording policy boundary; disabled spans have unknown coverage. |
| `log.retention` | `{state, reason?}` | `degraded` begins a retention-coordination episode; `recovered` ends it. This softens the shared byte cap without implying lost events. Failed boundary writes remain pending for retry and do not increment `log.dropped`. |

## CLI

`c11 events tail` reads the log directly and **works with no running app**.

```bash
c11 events tail                       # one-shot: print all events in the current instance log, then exit
c11 events tail --follow              # keep streaming new events (rotation-aware); -f for short
c11 events tail --filter type=panel.closed
c11 events tail --follow --filter supervisor  # lifecycle, permission, interruption and stall edges
c11 events tail --follow --filter agent --filter workspace=<uuid>  # one ship's agent edges (every filter must pass)
c11 events tail --since 1200          # start from seq 1200
c11 events tail --since 10m           # start from ~10 minutes ago (resolved against ts)
c11 events tail --instance com.stage11.c11-12345   # a specific instance, not newest-by-mtime
```

| Flag | Argument | Behavior |
|------|----------|----------|
| `--follow` / `-f` | — | Stay attached and stream new lines as they land. Rotation-aware: on a roll it drains the `.1` tail then continues on the fresh file (first line is `log.rotated`). Omit for one-shot drain-and-exit. |
| `--filter` | `type=<t>`, `supervisor`, `agent`, `workspace=<uuid>`, `panel=<uuid>` | Repeatable; a line must pass every one. `type=` (or a bare dotted type) is one exact type from the taxonomy above (its v1 spellings too), `supervisor` and `agent` their closed sets, `workspace=` and `panel=` the line's subject. UUIDs only: the log is read without the app, so `workspace:N` cannot resolve. An unknown type, a malformed UUID or any other value is an error, never an empty stream. |
| `--since` | `<seq>` \| `<duration>` | A bare integer is a `seq` floor (emit `seq ≥ N`); a duration (`10m`, `2h`) is resolved against `ts`. |
| `--instance` | `<id>` | Read a specific instance log instead of the newest-by-mtime one. |

Defaults: no `--filter` emits every type (taxonomy + control markers); no `--since` starts at the top of the current file; no `--instance` picks newest-by-mtime.

## Consumer patterns

### Supervising agents

`c11 events tail --follow --filter supervisor` selects exactly `lifecycle.changed`
and these five event types. It does not select mailbox, notification-waiting,
rendering, or stream-control events. Use an unfiltered follower too when detecting
`log.dropped` or recording-policy boundaries matters. As with other events, the
log is best effort; recover current state with `c11 get-metadata --panel <ref>`.

| Event | Payload | Meaning |
|-------|---------|---------|
| `supervisor.waiting_on_permission` | `agent, kind, source, since_ms` | One permission or choice wait began. `kind` is `permission`, `question`, `plan_review`, or `choice`. `source` is `journal` or `active_screen`. |
| `supervisor.permission_cleared` | `agent, kind, source, since_ms, reason` | The wait ended. `reason` is `answered` on continuation, `turn_ended` on a terminal phase, or `coverage_changed` when live confirmation is lost. Retirement uses `closed`, `owner_changed`, or `journal_cleared`. Unreadable screen capture never counts as an answer. |
| `supervisor.turn_interrupted` | `agent, session_id, turn_id, reason, source, native_event, observed_at_ms` | A supported applied interruption/session failure, or suspension of a working turn by host sleep. `turn_id` may be null. |
| `supervisor.stalled` | `agent, last_progress_at_ms, threshold_seconds, source` | A working agent (journal or confirmed Claude screen continuation) with known progress coverage passed the no-progress threshold. Emitted once until cleared. |
| `supervisor.stall_cleared` | `agent, since_ms, reason` | Progress, a turn end, waiting, or removal ended the stall. |

Each event has the envelope's workspace and panel UUIDs. Payloads contain no
prompt, command, options, transcript text, or provider error message.
Interruption reasons are `cancelled`, `provider_error`, `usage_limit`, `host_sleep`, and
`unknown`. A host-sleep event reports suspension, not proof that the remote
provider stopped permanently; it does not force the journal idle. Normal turn
completion and individual tool failures are not interrupted turns. Old transcript
interruptions predating this monitor are not announced as new interruptions.

Claude PermissionRequest/Notification and question/plan hooks, and OpenCode
`permission.asked` and `question.asked`, supply native waits. Claude StopFailure and OpenCode
`session.error` supply session failures. The existing Codex `turn_aborted`, Claude
correlated Esc marker and Grok primary `turn_ended` cancellation/interruption
records supply transcript interruptions. Recorded Claude monthly-spend and
session-usage failures supply `usage_limit`, once per turn. When StopFailure arrives
first, that turn reports `provider_error` and then `usage_limit`. During an open
permission wait, it is reported when StopFailure or Stop ends the wait. Unsupported
limit shapes and other provider outcomes remain unknown. See `docs/agent-usage-limits.md` in the repo
for the recorded shapes and root binding contract.

| Harness | Permission / choice detection | Resolution / limitations |
|---------|-------------------------------|--------------------------|
| Claude Code | Native `PermissionRequest`, Notification, question and plan hooks; recorded permission chooser also guards `send`. | An ID-less approval is sampled only while the journal remains blocked on approval. A positive composer clears the wait before the tool or turn ends; unknown capture does not. Identified question/plan asks retain their native matching resolution. |
| Codex | Active-screen command approval menu (`Yes, proceed`, numbered options, live confirm/cancel footer). | Positive composer or turn end clears. Requires exact conversation capture and journal working eligibility. Other chooser layouts remain unknown. |
| OpenCode | Native `permission.asked` and `question.asked`. | Matching `permission.replied`, `question.replied` or `question.rejected`; reject closes the wait with unknown turn outcome. No answers are stored. |
| dsh | Native, from c11's bundled plugin: an approval still undecided after a short delay, and a question. | The decision or answer, given on dsh's web page. No answers are stored. |
| Pi | Supervisor-only active-screen extension selector, selected arrow plus navigation/select/cancel footer and bottom status rails. | Positive composer or turn end clears. Requires an exact persisted session and working journal. Bottom-row chooser capture/classification is opt-in for the supervisor; ordinary input-state, send-guard and doorbell composer readers keep their existing path. Other custom extension widgets remain unknown. |
| Grok | Unknown: no recorded permission/choice layout is available. | No guessed reader. Transcript lifecycle and explicit primary-turn interruptions remain available. |

Screen fallback runs only while a Codex/Pi journal is working or blocked, or a
Claude journal is blocked on an ID-less approval, at most once per five seconds. Idle/cold panels
are never scanned. Grok has no supported dialog reader and is not sampled. The target is detection within five seconds of journal
eligibility. Codex turn discovery uses the existing ten-second transcript
sweep, so a first dialog after an idle turn starts can take approximately fifteen
seconds. Claude/OpenCode native wait entry retains the five-second bound; Claude
ID-less approval clearing uses the bounded screen sweep. Captures use
the existing bounded input-state readers; classification and events run off-main.
Main copies target a two-millisecond per-sweep budget, checked between panels.
A new capture starts only during the first millisecond, reserving the second
for that capture and bookkeeping;
one capture can overrun it. Metadata reports actual elapsed time and whether the
budget deferred panels, so an overloaded sweep does not pretend it met the bound.
Deferred panels rotate fairly. At 50 working sampled panels, detection can take
longer than five seconds.

For an ID-less Claude approval, one process-local screen observation remembers
that the composer returned. Repeated native snapshots do not reopen that wait. A
new positive chooser reopens it; a turn, owner/session or eligibility change resets
the observation. The journal is never rewritten. `screen_confirmed_continuation`
reports this state while `phase` retains the raw journal phase. This confirmed
continuation counts as working for stall and host-sleep projection.

Stalls use the transcript's last assistant/tool-result output time and increasing
turn/session token counts, never a spinner repaint or operator keystroke. No
progress coverage means unavailable, not a stall. OpenCode uses increasing session
token totals; its session timestamp is not output. Grok currently exposes no
reliable output/token progress signal, so its stall coverage is unavailable.
Repeated Codex usage records and generic session heartbeats do not reset the clock. Waiting pauses the clock;
sleep time is excluded. A restored historical working row does not start a live
stall clock. The default threshold is ten minutes; set the c11-owned defaults key
`c11.supervisor.stallMinutes` to a finite number above zero and at most 1440.
Invalid values use ten. The monitor rereads this setting on its next observation.

The `supervisor` object in panel metadata exposes `phase`, `source`, `coverage`,
`screen_confirmed_continuation`, `waiting_on_permission`, `wait_kind`, `wait_source`, `wait_since_ms`, `stalled`,
`stall_since_ms`, `last_progress_at_ms`, `progress_coverage`, `interruption_reason`,
`interrupted_at_ms`, and `interruption_source`. Missing details are null. Screen
candidates also report `capture_sweep_ms` and `capture_budget_exhausted`.
These are current process-local observations, reset on owner change/close, not a
crash-durable attention mechanism. `phase` is the journal agent phase; the separate
legacy `lifecycle_state` key is the panel's rendering state. A hidden panel can be
render-throttled while its agent is working, blocked, idle, or in error.

### Agent edges

`c11 events tail --follow --filter agent` selects `agent.blocked`,
`agent.unblocked`, `agent.stalled`, `agent.unstalled` and
`agent.restore_needs_operator`: one agent's `blocked` and `stalled` verdicts
starting, changing and ending (and a restored seat left for the operator), computed by the same rules
`c11 fleet` applies to the same in-memory sources (the screen look, the
Supervisor, Claude's hook reports, the journal). A watcher follows them to wake
on a dead seat, then reads `c11 fleet --json --since <fleet_seq>` for the
details ([fleet fields](api.md#fleet)).

- **When.** c11 evaluates every live local agent panel on the agent detector's
  10 s sweep and again when a screen sweep finishes, off the main thread. An
  edge lands within about 10 s of its verdict; a dialog found by the screen
  sweep, within that sweep.
- **Unblock needs evidence.** A block read from the screen ends on a fresh look
  showing a composer, a turn starting, or the panel going; a look that merely
  went stale (or read unknown) is not an answer, so the block is held. `fleet`
  can meanwhile show `blocked: null` (no current look) while no
  `agent.unblocked` has been sent.
- **Screens need the sweep.** Resume dialogs and limit menus are seen only while
  the screen sweep runs, which is while `fleet` was read in the last 45 minutes.
  Hook, journal and Supervisor blocks and both stalls flow without it. Keep a
  heartbeat fleet read.
- **After a launch** c11 starts with no edges announced, so it announces every
  current block and stall again once; `since_ms` keeps when the evidence began,
  which can predate the launch.
- **Stalls.** `no_progress` is the Supervisor's own stall (`supervisor.stalled`)
  named per agent. `announced_work`: the agent's last turn ended announcing work
  of its own (Claude's Stop listed background tasks, or its final message's
  last line is its own next step, such as `Let me run the tests.`), no turn
  started since (Claude's prompt-submit hook reports each start), and `c11.supervisor.stallMinutes` (default 10) passed. A
  `Needs you:` line, a question, waiting on someone (`Let me know…`, `I'll
  wait…`) or a scheduled wake (`session_crons`) is not announced work. A blocked
  agent is never also stalled. Claude only for `announced_work`.
- Payloads carry codes and times only: no message text and no account.
  Remote seats (another machine's terminals) are not evaluated yet.

**React to a specific event.** Follow, filter to one type, act per line:

```bash
c11 events tail -f --filter type=panel.closed | while read -r line; do
  panel=$(printf '%s' "$line" | jq -r '.panel')
  echo "panel $panel closed — cleaning up"
done
```

**Resume after a restart without replaying history.** Persist the last `seq` you handled, then start above it:

```bash
last=$(cat ~/.mytool/last_seq 2>/dev/null || echo 0)
c11 events tail -f --since "$last" | while read -r line; do
  handle "$line"
  printf '%s' "$line" | jq -r '.seq' > ~/.mytool/last_seq
done
```

Watch for a `log.opened` with a `seq` at or below your floor — that's a new instance whose sequence reset; treat its `seq` space as fresh, not a continuation of yours.

**Detect drops.** A `log.dropped` line means the record is incomplete between the surrounding seqs — a durability-sensitive consumer should reconcile against pull-on-demand state (`c11 get-metadata`, `c11 tree`) rather than trust the stream alone across that gap.

**No running app.** A dashboard or post-hoc analyzer can `jq` straight over the file — `jq -c 'select(.type=="mailbox.delivered")' ~/Library/Application\ Support/c11/events/events-*.ndjson` — with c11 not running at all.

## Guarantees & non-guarantees

**Guarantees**

- **Off-main and non-blocking.** Emission never blocks the UI or the writer's caller; serialization and the file write happen off the main actor.
- **Low latency.** Ordinary events are readable **within ~1s** under normal disk conditions. C11-349 deliberately coalesces meaningful `source=osc` title changes into first/last/count windows: the final tail has a **60-second deadline** while awake, including with analytics off. Spinner-only changes are discarded. This is the sole EVT-6 exception.
- **`seq` is the oracle.** Ordering within an instance is total and gap-free *except* where a `log.dropped` marker explicitly records a gap. Order by `seq`; `ts` is advisory.
- **Rotation is observable.** The `log.rotated` marker (first line of the fresh file) plus the CLI's rotation-aware follow (it drains the rolled `.1` tail, then continues) means a follower doesn't silently lose events across a roll. A direct file reader that wants the same guarantee should watch for a size shrink / inode change and drain `.ndjson.1` only when `.1` has the inode it was reading. After a recovery (`log.rotated` with `rolled_to: null`), `.1` is an older, unrelated generation; `c11 events tail --follow` skips it.

**Non-guarantees**

- **Not a durable queue.** The log has bounded numbered generations and age retention. History pruned from those generations is gone. Consumers that need durability **own it** — checkpoint your `seq` and persist what you must keep.
- **Drops surface as data, not silence.** Under a stalled disk c11 sheds events and records the loss as `log.dropped {count}` rather than blocking. A gap is always marked; it is never hidden.
- **`ts` is not authoritative for write ordering.** It can invert relative to `seq` across racing threads and deferred OSC title tails. Never dedupe on `ts`; use `last_changed_at` for the tail's last title-change time, while retaining `seq` for stream consumption.
- **Per-instance, not global.** There is no cross-instance total order; `seq` only means something within one `instance`.

To answer who attempted a switch, run `c11 events tail --filter type=workspace.switch_blocked`. Resolve `payload.caller_panel_id` against `c11 tree --all --json`; a closed caller remains attributable by UUID. CLI requests include their caller identity; raw sockets from terminals are attributed by the peer's controlling TTY. This is attribution, not permission to switch.

## Local activity history (C11-349)

The app records notification-driven presence edges: `app.activated` /
`app.deactivated`, `screen.locked` / `screen.unlocked`, and `system.sleep` /
`system.wake`. At launch, known presence dimensions are emitted with
`payload.snapshot: true`; these establish a baseline rather than a physical
transition. Duplicate lock/session notifications do not emit duplicate edges.

`workspace.created` carries `{title, root_directory}` (root may be null),
`workspace.renamed` carries `{title, prior}`, and `workspace.closed` carries
`{title}`. Workspace teardown emits `panel.closed` for every remaining known
panel before the workspace edge, including graphs replaced by session restore.
Panel closes remain structural events when analytics are off. On restore,
`panel.created` may precede `workspace.created`; the workspace edge is deferred
until the restored title and root are known. Replay must join these edges by UUID
without requiring their arrival order.

Every workspace-scoped event from the temporary graph constructed by App.init's
uninstalled StateObject getter carries `payload.transient: true`, including panel
edges and delayed callbacks after that getter returns. The installed graph is
constructed outside that synchronous scope and remains unmarked. This classifies
real bootstrap events; it neither invents closes nor changes their ordering.
Replay and activity reports exclude marked graphs from the installed workspace
inventory. The classification survives analytics and recording toggle changes
within the process; analytics-off structural panel edges still carry it.
Successful native Ghostty surface allocation immediately removes the workspace
from transient enrollment, before runtime-ready callbacks, even while recording
is off. A DEBUG assertion checks that a real runtime's workspace is un-enrolled.
This guard keeps a real graph visible if SwiftUI's bootstrap behavior changes.
Earlier marked and later unmarked events for one UUID are a classification
conflict: readers preserve that graph and report the conflict rather than
excluding it. Raw earlier events retain their original marker.
Classification checks the existing workspace UUID under the emitter's existing
lock: nil subjects and an empty enrollment skip the lookup; otherwise it checks
the small UUID set once. Normal events add no UUID formatting, dictionary, file
I/O, dispatch or timer work. The native A/B gate measures the resulting cost.

`hang.precursor` additionally carries `app_active`, `screen_locked` (null when
not yet known), and current `rss_mb` while usage analytics are enabled. Turning
analytics off preserves the original hang event without those fields or the
process metrics query. `instance.sample` carries current
`rss_mb`, cumulative process `cpu_s_total`, and `threads`. A single
`proc_pidinfo(PROC_PIDTASKINFO)` query obtains these together on the writer
queue. One combined timer schedules the earlier of the next ten-minute health
sample, sixty-second OSC title-tail deadline or daily retention checkpoint.
Health and retention work allow sixty seconds of leeway; title tails allow two
seconds for wakeup coalescing. Sleep suspends the timer and a real wake starts
a fresh sample interval without catch-up. Duplicate awake notifications do not
reset sampling. Analytics-off cancels health sampling but keeps title and daily
retention deadlines. Clean shutdown records one final sample with
`shutdown: true`. Samples never enumerate panels or parse transcripts.

OSC title changes differing only in a recognized leading status/spinner glyph
are suppressed. Meaningful OSC title churn keeps first and last changes plus
`title_change_count` within sixty seconds. The tail also carries `last_changed_at`,
the latest meaningful title envelope's timestamp formatted as RFC3339 UTC with
fractional seconds; it is the change time, not the tail's eventual write time.
The tail's `ts` retains that same change timestamp. Input, mailbox, liveness and
other unrelated events write immediately without ending the pending window.
Title-semantic boundaries flush the panel's tail first: non-OSC title replacements
or clears at any precedence tier, description/status changes, and panel close.
Workspace close, policy changes and shutdown flush applicable tails before
the boundary event. Explicit/declared titles and all non-OSC events retain their
ordinary latency and are never coalesced. `seq` records serialization order;
intervening input or mail may precede a tail whose last change happened earlier.
This documented sixty-second tail deadline is the sole
EVT-6 latency exception. Pending state is bounded to 4096 panel/scope entries;
capacity eviction flushes the oldest entry.

Rotation uses plain numbered renames (`.1` newest). The 64 MiB budget and selected
age apply per build label across all its PIDs and generations: production,
nightly and each tag have separate policies. A build never prunes another
production or nightly label. Dead debug/tag labels may also be pruned after a
fixed fourteen-day idle TTL. Live current files are protected by writer locks.
Pruning runs at open, rotation, sample, policy changes and clean shutdown,
plus a daily checkpoint. The daily checkpoint also runs with full recording
disabled: nothing new is written, but retained history still ages out. The
health-sample and daily checkpoints also roll a live file that has been written
for a day and holds more than a rotation marker (`log.rotated` as usual), so current-file protection cannot keep a long
session's text past the retention age. With recording off, the open file is not
rolled; it is kept until the process quits. Nothing is pruned while no c11 runs
or the Mac sleeps, and a production or nightly label that is never launched
again keeps its history. Writes maintain
a running byte count; ordinary records do not scan the directory or take a
retention lock.

Every checkpoint also removes group and other access from the history
directory (its target, when the directory is a symlink) and from every event
file in it, whichever build wrote it. Owner and special bits are left alone,
except that S_ISGID is cleared when the kernel refuses to keep it. It skips
symlinked files, files owned by another user and non-event files. It changes a
mode through an `O_NOFOLLOW` descriptor whose inode matches the listed path or,
for a mode the owner cannot open, with `fchmodat` without following a symlink.
It never adds a permission bit, so it is idempotent. Retention counts,
ages and deletes regular files only (by `lstat`, with `unlink(2)`): a symlink or
directory named like an event file is never followed, counted or removed.

If the live file is deleted or replaced out from under a running c11, the next
record write (and any checkpoint or size-cap roll) notices that the path no
longer names the open file and starts a fresh current file with a `log.rotated`
marker whose `rolled_to` is `null`, so nothing written after the delete is lost.
Records already in the deleted file are lost. Only a missing path or a different inode
counts; any other stat error keeps the existing handle writing. New files are created `0600` and new
directories `0700`. Instance ids from older builds end in the pid, so a launch can find a dead
launch's current file at its own path. At its first write, that launch rolls the inherited
file into its numbered generations (a plain rename that keeps the file's mtime)
instead of appending to it, so the inherited history keeps its age and is
pruned on schedule. If a live writer could still hold the file, it appends as
before.

Shared per-label reconciliation uses a nonblocking lock. If it is busy or
unavailable, recording continues with best-effort pruning of this instance’s
64 MiB history. The shared cap is soft during that episode; `log.retention`
marks degradation once and recovery once. A dead process releases its kernel
lock automatically. A failed writer liveness lock also preserves recording:
`liveness_lock_unavailable` marks non-contention failures, retries occur at rare
checkpoints, and successful recovery is recorded. While liveness is unavailable,
that writer never prunes current files. Other writers require an exclusive probe
and a current file older than 24 hours before pruning it; age pruning also
requires the selected retention horizon. Rolled generations remain eligible.
No retention lock can stall a writer or the UI. Actual write failures and backpressure are counted in `log.dropped`; only successful
writes consume sequence numbers and publish written notifications.

Policy defaults: analytics on, text on, retention 14 days. The cached keys are
`c11.activityHistory.analyticsEnabled`, `c11.activityHistory.keepText`, and
`c11.activityHistory.retentionDays` (7, 14 or 30; any other value reads as 14).
Settings → Data & Privacy sets them. For an external write such as
`defaults write com.stage11.c11 c11.activityHistory.retentionDays -int 7`,
relaunch c11 for it to take effect. The 64 MiB budget has no override. Analytics-off skips presence,
workspace and sample envelopes before construction; existing panel, mailbox,
feed and lifecycle events continue. `log.policy` records
`{enabled, analytics_enabled, keep_text, retention_days}` at launch and policy
changes. Disabling full recording writes the final policy boundary first;
re-enabling analytics writes a new presence snapshot. Offline consumers must
preserve disabled spans as unknown coverage, never zero usage.

With text off, new `panel.input_sent` and `mailbox.accepted` payloads omit
`text` / `body` / `body_ref`, retain the original UTF-8 `bytes` count, and carry
`text_recorded: false`. Feed answers omit `answer` and retain `answer_bytes` instead. Existing historical text is not rewritten.

The full recording switch is defaults-only:

```bash
defaults write com.stage11.c11 c11.activityHistory.enabled -bool false
# Relaunch c11 for an external defaults write to take effect.
# Restore recording, then relaunch again:
defaults write com.stage11.c11 c11.activityHistory.enabled -bool true
```

With this off, event tail, live Messages view updates, mailbox event receipts,
and the event-backed feed lose new records; historical files remain readable.
This is independent of anonymous telemetry. Tagged builds use their own
bundle defaults domain.

## Message-history privacy

The Data & Privacy controls apply immediately to new records. Text-off sends and
mailbox accepts carry `text_recorded: false` and `bytes`, without `text`, `body`,
or `body_ref`. Messages view shows “text not recorded” and reads every retained
numbered event generation. Mailbox delivery files keep the actual payload plus
`ext.c11_activity_text_recorded: false`; the page honors that durable marker even
after event-log retention. Sender-supplied reserved privacy markers cannot override c11’s acceptance policy. Unaccepted outbox/processing artifacts never expose text in Messages. If c11 cannot persist a required opt-out marker, valid delivery continues using the normalized in-memory envelope and marked recipient copies. An unresolved recipient instead leaves the original processing envelope held for manual recovery, with a metadata-only failure and no automatic retry. Rejected artifacts without an acceptance decision follow the current text policy. See
[local activity history privacy](activity-history-privacy.md) for scope and defaults.
