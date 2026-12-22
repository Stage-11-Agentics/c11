# c11 Panel and Workspace Metadata

Every panel in c11 carries an open-ended JSON metadata blob. Agents read and write it over the socket. c11 stores it, renders a narrow set of **canonical keys** in the sidebar and title bar, and leaves everything else opaque for consumers (Lattice, internal dashboards, future Stage 11 tooling). This is the transport — and the vocabulary — that lets a spike's agents speak to the room they are working in.

## Contents

- [Delivery model](#delivery-model)
- [Workspace metadata and captains](#workspace-metadata-and-captains)
- [Canonical keys](#canonical-keys)
- [CLI](#cli)
- [Socket methods](#socket-methods)
- [Precedence & sources](#precedence--sources)
- [Errors](#errors)
- [Consumer patterns](#consumer-patterns)

## Delivery model

- **Pull-on-demand reads.** Consumers fetch the blob when they want the current state; there is no socket push/subscribe. Changes to evented keys (e.g. `status`) also land as `metadata.changed` on the file-first events stream (`c11 events tail` — see [events.md](events.md)) for consumers that prefer to follow along.
- **Live blob and workspace snapshots.** The blob lives on the panel model in the running c11 process. Workspace snapshots persist the values `PersistedMetadata` keeps: derived keys are dropped except `activity`, which is retained so restore can seed the live projection. Consumers that need history beyond those snapshots own it.
- **Per-panel.** Keyed by the panel UUID. Workspace metadata uses a separate object and the workspace commands below; a `--workspace` qualifier on `set-metadata` still selects the workspace containing a panel or area.
- **64 KiB cap** on the serialized `metadata` object per panel. Writes that would exceed the cap return `payload_too_large`. Store large payloads externally (S3, Lattice attachments) and put a reference in the blob.

`get-metadata` also projects the direct creator as `parent_panel_id` (UUID or
`null`), `parent_panel_ref` (current panel ref or `null`), and
`parent_panel_title` (last known title or `null`), and who made the panel as
`panel_origin` (`operator`, `panel`, `app`, `external` or `unknown`) with
`panel_origin_detail` (the app reason: `launch`, `restore` or `chaos`,
else `null`). These values belong to
app-level panel lineage, not the metadata blob or workspace snapshot. They are
read-only: writes through `set-metadata` or `clear-metadata` return
`lineage_read_only`. Use [`c11 family`](api.md#spatial-layout-c11-tree) to
read the full family.

## Workspace metadata and captains

Each workspace also carries a persisted JSON object. Writes are capped at 64 KiB. Read and
write it with `get-workspace-metadata`, `set-workspace-metadata` and
`clear-workspace-metadata`, or the corresponding `workspace.get_metadata`,
`workspace.set_metadata` and `workspace.clear_metadata` socket methods. Supply
`--workspace <ref>` or run inside the workspace; there is no selected-workspace
fallback. Existing positional string writes remain supported.

```bash
c11 set-workspace-metadata --workspace <ref> captain project-captain
c11 set-workspace-metadata --workspace <ref> --json '{"build":{"ready":true},"count":3}'
c11 get-workspace-metadata --workspace <ref> --sources
c11 clear-workspace-metadata --workspace <ref> --key captain
```

The object accepts all JSON value types for custom keys. `description` and
`icon` retain their string limits. `icon` is one emoji or `sf:<symbol>`; the
sidebar card draws it before the workspace name, a symbol as the symbol and any
other text as its first character only (`rocket` draws `r`); `captain` is a nonempty single-line mailbox
address string, trimmed, at most 256 UTF-8 bytes. It is case-sensitive. Clear a
captain with the clear command; a blank string is refused. Reads can filter with
repeated `--key`. `--type`, `--source` and `--mode merge|replace` follow the panel
commands. Replace and clear-all require `source=explicit`. Lower-precedence
writes return `applied=false` for each rejected key. Source records and their
last-changed timestamps survive relaunch; an identical write preserves them.
Older session snapshots retain every stored workspace string unchanged.

The workspace root's `C11.md` can supply the default:

```markdown
**Captain.** `project-captain`
```

Alternatively, use `**Captain:**`, `**Captain**:`, or a `## Captain` heading
followed by one address line. Values may be bare or wrapped in one backtick
pair; only that one surrounding pair is removed. The first valid marked
declaration outside comments, fences and quotations wins. An unmarked prose
line starting `Captain:` does not declare metadata and can supply fallback
mission prose.
Workspaces sharing a root share this default. An explicit per-workspace value
wins; clearing it reveals the latest file value. The file default reports
`source=derived` and is recomputed, never saved as an explicit override. Remote
and rootless workspaces use explicit metadata; c11 does not read a remote path
on the local machine or fetch C11.md over a link.

A workspace group carries the same kind of object, so one Captain can serve every
member of the group (see below). A panel is a captain when its `mailbox.address`
equals any workspace's resolved Captain or any workspace group's `captain`,
including workspaces and groups in other windows. `is_captain` on tree/fleet
panel nodes and `captain_present` on workspace and group records are derived
fields, not metadata declarations. An open panel holds the address regardless of its agent
phase; presence does not promise that its transport can ring. Multiple holders
are reported as ambiguous. See [mailbox](mailbox.md) for `--to-captain` and
[sidebar](sidebar.md) for the outline and empty-hat mark.

### Group metadata and the group Captain

A workspace group has the same JSON object as a workspace: the same 64 KiB cap,
keys, validation, source precedence (`explicit` > `declare` > `osc` > `heuristic`;
`derived` belongs to c11) and merge/replace/clear behavior. The commands are the
same three, with `--group <workspace_group:N|UUID>` instead of `--workspace`; the
two flags are exclusive. A `workspace_group:N` ref resolves in `--window` (default:
the caller's window); a UUID needs no window.

```bash
c11 set-workspace-metadata --group workspace_group:1 captain acme-captain
c11 get-workspace-metadata --group workspace_group:1 --sources
c11 clear-workspace-metadata --group workspace_group:1 --key captain
```

A group has no root directory, so it has no C11.md default: its `captain` is
authored metadata only. Any source but `derived` may write it, under the same
precedence; nothing supplies a default when it is unset.

**Resolution.** A workspace's Captain is its own effective `captain` (explicit,
else its root's C11.md line). Only when that is unset does its group's `captain`
apply. A group never overrides a member that declares its own Captain, including
through C11.md; to make such a member follow the group, set the member's `captain`
explicitly to the group's address. A workspace's own `metadata.captain` stays its
own key, so it can differ from the resolved Captain that tree and fleet report.

**Lifecycle.** A workspace that joins a group (add, move into, or a cross-window drag
into one) and has no Captain of its own starts resolving the group's. On leaving
(remove, move out or to another group) it falls back to its own key, else none.
Deleting or ungrouping a group deletes its object, Captain included; nothing is
copied to members. Groups are window-local: moving a workspace to another window
drops its membership, so it stops inheriting. The holder panel may sit in any
window or workspace, and presence is instance-wide. A group's object is saved with
the session and restored with the group; closing a window discards its groups and
their objects.

A group with a Captain and no members still marks its holder as a captain.

Workspace changes emit `metadata.changed` with `scope=workspace`. Events carry
changed/removed key names, source and revision, plus bounded canonical values;
custom JSON and legacy values outside today's canonical limits remain pull-on-demand. A group's object emits the same event with `scope=workspace_group`. Failed and identical writes emit
nothing. `tree --json` includes each workspace's complete `metadata` and
`metadata_sources` objects.

## Canonical keys

These keys have a defined shape and render in the sidebar or title bar. Any write to a canonical key that violates its type returns `reserved_key_invalid_type`. Writes to non-reserved keys accept any JSON value.

| Key | Type | Constraint | Rendering |
|-----|------|------------|-----------|
| `role` | string | kebab-case, ≤ 64 chars | sidebar: small label after panel title |
| `status` | string | ≤ 32 chars | sidebar: colored pill |
| `task` | string | ≤ 128 chars | sidebar: monospace tag |
| `model` | string | kebab-case, ≤ 64 chars | sidebar chip |
| `model_detected` | string | any id, ≤ 128 chars | **Derived** — the model the agent is actually using, read by c11 from the harness's own session files (Claude Code, Codex, pi, omp, Grok, opencode) and refreshed on the 10 s agent sweep, including after `/model`. Raw id, e.g. `claude-opus-5-5`, `gpt-5.5`. Shown (as `Opus 5.5`, `gpt-5.5`) unless the agent declared its own model: precedence is `set-agent --model` (tier `declare` or above) > detected > launch stamp. Launch stamps (`launch-agent`, the A button, blueprints) are recorded at the `heuristic` tier because they only say what c11 asked for, so a later `/model` shows. Agents should not write it. |
| `model_detection` | string | ≤ 128 chars | **Derived** — present only for harnesses whose session files carry no model (`unsupported: kimi session files carry no model`); c11 never guesses one from config. |
| `progress` | number | 0.0 – 1.0 | sidebar: progress bar |
| `terminal_type` | string | kebab-case, ≤ 32 chars | sidebar chip. Canonical values: `claude-code`, `codex`, `grok`, `kimi`, `opencode`, `github-copilot`, `pi`, `omp`, `dsh`, `shell`, `unknown`. Open-ended. |
| `title` | string | plain text, ≤ 256 chars | panel label + sidebar label (truncated) |
| `icon` | string | ≤ 32 chars, single line; usually one emoji, `sf:<symbol>` for an SF Symbol. Blank write clears. | strip: badge pinned left of the close X (title truncates, badge stays); panel sheet + rail: after the title. Renders at most 4 characters. |
| `color` | string | `#RRGGBB` or a palette name (`red`, `teal`, `blue`, … case-insensitive), stored normalized as `#RRGGBB`. Blank write clears. | tints the `icon` badge (a dot when no icon) and the panel's top accent rail. Mirrors the panel color set by `c11 panel-color` and the panel's context menu: one color, readable here, so clearing `color` (including a keyless `clear-metadata` or a `replace` without it) clears the panel color. |
| `description` | string | Markdown subset (bold/italic, inline `code`, lists, headings, blockquotes, links, rules — no images, fenced code, or tables), ≤ 2048 chars | bar under the strip (one line collapsed, full when expanded) + panel sheet subtitle + sidebar agent line (flattened to one truncated line after the title) |
| `worktree` | string | ≤ 128 chars (basename) | sidebar chip with colored-dot prefix. Only rendered when the panel's cwd is inside a *linked* git worktree (`git worktree add ...`). Color is a stable hash of the absolute worktree path. **Derived** — written by c11 runtime, not by agents. |
| `branch` | string | ≤ 64 chars (branch name, `(detached @ <short-sha>)`, or `(no branch)`) | sidebar chip. Renders for main checkouts and linked worktrees. Dimmed for branch ∈ {`main`, `master`, `trunk`}. **Derived** — written by c11 runtime, not by agents. |
| `activity` | string | `working` \| `idle`, ≤ 16 chars | Per-panel **derived liveness** (C11-162). Sidebar shows it as a visually-distinct *derived* pill when an explicit `status` has aged past expiry (or was never set). **Derived** — written by the c11 runtime from shell-integration prompt state, not by agents. Its workspace-snapshot value is retained to seed the live projection after restore, then recomputed on state change. See [Liveness, age & decay](#liveness-age--decay). |

**Agent state and rendering state are separate.** `get-metadata` adds read-only
`journal` and `supervisor` objects. `journal.phase` is the authoritative agent
phase; `supervisor` retains that raw phase and adds current permission/choice waits, interruptions and
stalls with source/coverage fields. `screen_confirmed_continuation` records a positive
composer after an ID-less Claude approval, allowing stall/sleep projection without
rewriting the journal. See [Supervising agents](events.md#supervising-agents).
The legacy `lifecycle_state` key is terminal rendering (`active`, `throttled`,
`hibernated`). Hidden workspaces are throttled even when their agents are working;
it is not the agent lifecycle.

**The prompt cache is not metadata.** An agent's cache state rides `prompt_cache` on each panel node of `c11 tree --json` / `panel.list`, not a metadata key; plugins and custom kinds report it with `agent.prompt_cache.report`, never `set-metadata`. See [api.md](api.md#prompt-cache-reports).

**Sidebar rendering order** when present: `model` → `terminal_type` → `role` → `status` → `task` → `progress` → `worktree` + `branch` chips row. `title` renders as the panel label and the sidebar label (truncated). `description` renders in the bar under the strip, the panel sheet's subtitle row, **and** as the sidebar agent line's subtitle — whitespace-collapsed to a single truncated line after the title (`Title · description…`, setting-gated under Settings → Sidebar). That line is the operator's live read on the panel: put the current state in the opening words and keep it fresh (see the skill card's subtitle contract). The `status` and `progress` pills [decay by age](#liveness-age--decay); when `status` is past expiry the derived `activity` pill takes its place. The description never decays.

**Worktree + branch chips.** Both keys are projections of `cwd` + gitfs state — agents should not write them directly. They are computed off-main by `GitContextDeriver` on cwd updates (the `report_pwd` socket path) and rendered automatically. Inside a submodule, both the superproject context and the submodule context render as two stacked rows. Settings → Sidebar → "Show worktree + branch chips in sidebar" gates the entire row (default on, live-toggleable). The branch chip carries a `*` suffix when the working tree is dirty. Readers do not need the sidebar: `c11 get-metadata --panel <ref> --sources` returns `worktree` and `branch` with `source=derived` (an empty string means none: not a repo, a main checkout for `worktree`, or no branch), and `c11 tree --json` carries `cwd`, `branch` and `worktree` per terminal panel with `null` for unknown. Remote (`c11 ssh`) workspaces are never probed: their panels report `null` in the tree and empty derived keys, because a remote path would otherwise be resolved against a local repo. A plain local shell that the operator `ssh`ed from by hand carries no host signal, so it reports the cwd the shell last announced.

### `MetadataDeriver` seam

c11 derives several pieces of metadata from ground-truth ambient state (cwd, gitfs, …). The minimal protocol seam:

```swift
public protocol MetadataDeriver: Sendable {
    associatedtype Output: Sendable
    func derive(cwd: String) -> Output?
}
```

`GitContextDeriver` is the first implementation, wrapping `GitContextResolver.resolve(...)`. New derivers (host / SSH target, container, kubectl, AWS profile, Lattice task) drop in via the same seam.

**Production wiring.** Two pieces of this seam are wired differently in production:

- **`GitContextResolverCache` is load-bearing.** `TabManager.initialWorkspaceGitMetadataSnapshot(for:)` calls `GitContextResolver.resolveCached(cwd:cache:...)` against the process-wide `TabManager.gitContextResolverCache` static. The cache key is `(cwd, mtime(headPath), mtime(superHeadPath?))`. The superproject mtime is included for submodule cwds so a superproject branch change while the submodule HEAD is stable still invalidates the combined outer+inner context. `nil`, `.stale`, and `.notInRepo` results bypass the cache entirely so a recovered worktree / `git init` / repaired HEAD is picked up on the next resolve.
- **`DerivationCoordinator` is a forward seam.** Its `run<D: MetadataDeriver>(...)` runs derivers off-main on its own queue and hops back to the main actor with the result. The existing `initialWorkspaceGitProbeQueue` in `TabManager` already provides off-main scheduling + gen-token cancellation + expected-cwd guards, so the coordinator's async-completes-on-main shape is redundant for the git-context path. It stays here as the integration point for a future multi-deriver fan-out where its async/main contract pays off.

#### How to add a `MetadataDeriver`

Once you have a second-or-later ground-truth source you want surfaced on the manifest, follow this contract:

1. **Conform to `MetadataDeriver`.** Implementation runs **off-main** — open with `dispatchPrecondition(condition: .notOnQueue(.main))`. The associated `Output` type can be anything `Sendable`; consumers downstream of you handle the projection to canonical / non-canonical metadata keys.
2. **Pick a cache key.** Most ground-truth sources are mtime-pollable. Reuse `GitContextResolverCache.Key`'s shape (`(cwd, primaryMtime, secondaryMtime?)`) or build your own keyed cache alongside `GitContextResolverCache`. If your source has no cheap invalidation signal (e.g., AWS profile, kubectl context), prefer a short TTL over no cache at all. `FSEvents` is the structural upgrade path once polling becomes a bottleneck — TODO comment in `GitContextResolverCache` flags this for the eventual rewrite.
3. **Bypass-cache the boundary states.** `nil` / "no value" / "unknown" / "stale" / "timeout" outer states must NOT be cached — the user can recover from each in seconds, and a sticky negative result would feel broken. Skip-counters in `GitContextResolverCache` (`_skipsStale`, `_skipsNoHead`, `_skipsNotInRepo`) are the reference pattern for tracking each bypass reason.
4. **Use `source: .derived` on the write path.** Writes go through `SurfaceMetadataStore.shared.setInternal(workspaceId:surfaceId:key:value:source: .derived)`. Never call the v2 socket `set_metadata` handler from inside c11 — that path rejects `.derived` for external CLI / IPC callers and would silently no-op for you too.
5. **Exclude `derived` keys from snapshot capture except `activity`.** `PersistedMetadata.encodeValues(..., sources:)` and `PersistedMetadata.encodeSources(...)` filter `.derived` entries other than `activity` when both halves are passed; thread the `sources` dict through wherever your new derived key is captured so workspace snapshots don't pickle ephemeral values.
6. **Add a projector** if the new value renders in the sidebar or title bar. `WorktreeChipProjector` (in `Sources/Sidebar/WorktreeChipModel.swift`) is the reference: pure value-types in, pure value-types out, no SwiftUI / AppKit — testable in `c11LogicTests` without a host.
7. **Write tests in `c11Tests/` with `c11LogicTests` membership.** Test the deriver against stub runners / filesystem probes (see `GitContextResolverTests` + `GitContextResolverCacheWiringTests`); test the projector against constructed values; test the apply path through `SurfaceMetadataStore.setInternal` + `getMetadata`. Skip integration tests against the real socket loop unless you're testing the protocol contract itself — the store-level tests cover what matters.
8. **Document.** Update this section's "first implementation" line if your deriver supersedes the reference, and add a one-liner at the top of the new deriver's source file explaining what it derives, on what cadence, and with what cache semantics.

Reference implementation: `GitContextDeriver` + `GitContextResolverCache` + `WorktreeChipProjector` + `applyDerivedWorktreeBranchMetadata` (`TabManager`) + `MetadataDerivedPrecedenceTests` + `GitContextResolverCacheWiringTests`.

**Non-canonical keys are yours.** Any JSON value, any key shape. The blob is Lattice's transport, your app's transport, your orchestrator's transport — c11 does not interpret non-canonical content.

## CLI

All CLI commands are sugar over the socket methods below.

```bash
# Write (merge by default)
c11 set-metadata --json '{"role":"reviewer","task":"lat-412","progress":0.4}'
c11 set-metadata --key status --value "running"
c11 set-metadata --key progress --value 0.6 --type number
c11 set-metadata --key config --value '{"shards":10}' --type json

# Replace (wipes everything; requires explicit source)
c11 set-metadata --mode replace --json '{"role":"fresh"}'

# Read
c11 get-metadata                     # full blob, no sources
c11 get-metadata --key role --key model
c11 get-metadata --sources           # include metadata_sources sidecar
c11 get-metadata --json              # raw socket result

# Clear
c11 clear-metadata --key task
c11 clear-metadata                   # clear everything (requires explicit source)
```

> **Always pass `--panel "$C11_PANEL_ID"` explicitly on panel-write commands** — `set-metadata`, `set-agent`, `set-title`, `set-description`, `rename-panel`, `clear-metadata`, etc. As of C11-165 a panel-scoped write with a missing or empty ref is **rejected** (`missing_ref` / `empty_ref`) rather than falling back to the operator-focused panel — so an omitted or empty flag now fails loudly instead of silently stomping a peer agent's metadata. Pass a valid ref: `--panel "$C11_PANEL_ID"`, or the literal `panel:<n>` from `c11 identify --json` if the env var is empty. (On older, pre-C11-165 binaries the missing-ref default silently misrouted to the focused panel — the defensive form costs one flag and is correct on every version.)
>
> ```bash
> c11 set-metadata --panel "$C11_PANEL_ID" --key status --value "running"
> c11 set-title    --panel "$C11_PANEL_ID" "TICKET-42 Impl"
> ```

### Agent-declaration sugar

`c11 set-agent` is a wrapper over `set-metadata` with `source: declare`:

```bash
c11 set-agent --type claude-code --model claude-opus-4-7
c11 set-agent --type codex --task lat-412 --role reviewer
```

Writes `terminal_type`, and optionally `model`, `task`, `role` with `source: declare`. Declaration overrides heuristic auto-detection but not user-explicit writes. Clear with `c11 clear-metadata --key terminal_type`.

### Title & description sugar

```bash
c11 set-title "My Panel Title"
c11 set-title --from-file /tmp/title.txt
c11 set-description "Long-form description of what this panel is doing and why."
c11 set-description --from-file /tmp/desc.md

# Read the rendered title-bar state (title, description, sources, collapsed,
# effective_collapsed, visible, sidebar_label). Defaults to caller's panel.
c11 get-titlebar-state
c11 get-titlebar-state --panel panel:3
```

Writes canonical `title` or `description` with `source: explicit`. `c11 rename-panel` is an alias for `c11 set-title`.

### Icon & color sugar

```bash
c11 set-panel-icon  --panel "$C11_PANEL_ID" "🧪"         # or sf:hammer.fill
c11 set-panel-color --panel "$C11_PANEL_ID" teal         # or "#006B6B"
c11 set-panel-icon  --panel "$C11_PANEL_ID" --clear      # "" also clears
```

Write canonical `icon` / `color` with `source: explicit` (`--source` overrides). Equivalent to `set-metadata --key icon|color --value …`; a blank value clears the key.

The description renders with native SwiftUI and Foundation markdown text at 11pt with a compact heading hierarchy (13/12/11). Links render styled but are **not navigable** in v1 (`OpenURLAction { .discarded }`). Images, fenced code blocks, and table rows are stripped at render time; the raw string still round-trips through the store unchanged. Content over ~5 lines scrolls internally inside a 90pt-capped region.

When `description` is empty the title bar renders as collapsed regardless of the flag (`effective_collapsed = collapsed || description.isEmpty`) — this is what the socket payload's `effective_collapsed` field reports.

## Panel flash — asynchronous attention

Flash is c11's per-panel attention primitive: a brief or persistent visual pulse on the area content and the sidebar workspace row. Reach for it when an agent produces something the operator should look at but doesn't want to steal focus to show.

```bash
c11 trigger-flash --panel <ref>                              # one-shot pulse on a non-focused panel
c11 trigger-flash --panel <ref> --persistent                 # repeats until dismissed
c11 trigger-flash --panel <ref> --persistent --color "#FF5C5C"  # per-call sRGB hex override
c11 cancel-flash  --panel <ref>                              # clear an in-flight persistent pulse
```

- **`--persistent`** repeats until *either* the operator dismisses it (clicking the area content or the sidebar workspace row) *or* an agent calls `c11 cancel-flash`. Use it for "look at this eventually," not "look right now" — the recurring pulse is what makes the panel findable when the operator is deep in another workspace. A `--persistent` call on an already-focused panel degrades to a one-shot pulse.
- **`--color`** distinguishes signals from different agents on the same workspace. Default `#F5C518` (Stage 11 warm yellow). Validation accepts `#RRGGBB` or `#RRGGBBAA` (case-insensitive, optional `#`); anything else errors. Tints the area ring and the sidebar row pulse; the Bonsplit strip pulse keeps its internal accent.
- **`flash_state` metadata key.** A persistent flash writes `flash_state=persistent` into the panel manifest; cancellation clears it. Poll it instead of subscribing to per-frame visual state: `c11 get-metadata --panel <ref> --key flash_state`. Treat it as a forward-compatible enum — match the value you care about, don't assume it's binary. Cancel when stale: an agent that flashed to wait on a long task should `cancel-flash` if the task completes by another path.
- **Duration is operator-tuned.** Settings → Notifications → Flash Duration (500–4000ms, default 1500ms) scales every channel together. Agents fire the signal; c11 paces it.

## Socket methods

All methods follow the v2 JSON-RPC convention. Responses: `{"id", "ok", "result"}`.

### `panel.set_metadata`

Merge a partial metadata object into the panel's blob.

```json
{
  "method": "panel.set_metadata",
  "params": {
    "panel_id": "<uuid-or-ref>",
    "mode": "merge",
    "source": "explicit",
    "metadata": { "role": "reviewer", "task": "lat-412" }
  }
}
```

| Param | Required | Notes |
|-------|----------|-------|
| `panel_id` | yes | UUID or ref. **Required for writes** — a missing/empty ref is rejected (`missing_ref`/`empty_ref`), never defaulted to the focused panel (C11-165). |
| `metadata` | yes | Partial or full object; ≤ 64 KiB post-merge |
| `mode` | no | `"merge"` (default, shallow) or `"replace"` (requires `source: explicit`) |
| `source` | no | Default `"explicit"`; other values: `"declare"`, `"osc"`, `"heuristic"` |

Semantics: shallow merge (nested objects are replaced, not deep-merged). Per-key precedence — some keys may land, others may be rejected with `applied: false`.

Result includes `applied` (per-key booleans), `reasons` (for rejected keys), and the full `metadata` / `metadata_sources` after the write.

### `panel.get_metadata`

```json
{
  "method": "panel.get_metadata",
  "params": { "panel_id": "<uuid-or-ref>", "keys": ["role","model"], "include_sources": true }
}
```

| Param | Required | Notes |
|-------|----------|-------|
| `panel_id` | yes | UUID or ref; defaults to focused panel |
| `keys` | no | Return only these keys; omit for full blob |
| `include_sources` | no | Default `false`; when `true`, response includes `metadata_sources` |

### `panel.clear_metadata`

```json
{
  "method": "panel.clear_metadata",
  "params": { "panel_id": "<uuid-or-ref>", "keys": ["task"], "source": "explicit" }
}
```

Omit `keys` to clear everything (requires `source: explicit`). Precedence applies as in `set_metadata`.

## Precedence & sources

Every canonical key's value carries a parallel `metadata_sources[key]` record describing who wrote it and when.

```json
{
  "metadata": { "terminal_type": "claude-code", "model": "claude-opus-4-7" },
  "metadata_sources": {
    "terminal_type": { "source": "heuristic", "ts": 1713313200.123 },
    "model":         { "source": "declare",   "ts": 1713313201.456 }
  }
}
```

### Source enum

| Value | Writer | Notes |
|-------|--------|-------|
| `heuristic` | c11 internal process-tree scan | Best-effort auto-detection. Never overwrites higher-precedence values. |
| `derived` | c11 internal projections of ground-truth state | System-computed from cwd, gitfs, or other ambient state. Agents do not write `derived` keys directly; they're recomputed on state change. Ranks above `heuristic`, below `osc`. |
| `osc` | Terminal emulator OSC 0/1/2 sequence | Writes `title` only. Newer OSC writes overwrite older `osc` writes. |
| `declare` | Agent declaration (`c11 set-agent`, env vars) | Explicit agent self-identification. |
| `explicit` | User CLI (`c11 set-metadata`, `c11 set-title`, inline edit) | Highest precedence; user intent wins. |

### Precedence chain

```
explicit > declare > osc > derived > heuristic
```

- **`explicit` always wins.** `c11 set-metadata` overwrites any prior value.
- **`declare` overwrites `osc`, `derived`, and `heuristic`**, not `explicit`.
- **`osc` overwrites `derived` and `heuristic`** and older `osc`, not `declare` or `explicit`.
- **`derived` overwrites `heuristic`**, not `osc`/`declare`/`explicit`. Used for worktree/branch chips.
- **`heuristic` only writes when the key is unset or current source is `heuristic`.**

A write that fails the precedence check returns `ok: true` with `result.applied[key]: false` and `result.reasons[key]: "lower_precedence"`. The current value is left untouched.

**Clear semantics.** `clear_metadata` with `source: explicit` always succeeds. A clear from a lower-precedence writer only succeeds if the current source is at or below the caller's.

## Liveness, age & decay

*C11-162 — the sidebar stops lying about how fresh a status is, and fills in an honest activity read when an agent goes silent. Two deterministic mechanisms, no model inference.*

### Last-updated timestamps

Every canonical key's `metadata_sources[key]` record carries a `ts` (seconds since 1970) marking when that value was last **changed**. It is set on every applied write, **persists across relaunch** (it round-trips through the workspace snapshot alongside the value), and is returned by `get_metadata` when `include_sources: true`. A same-value + same-source rewrite is an idempotent no-op that *preserves* the original `ts` — the canonical `ts` is "last changed," not "last touched."

**Sidebar freshness is "last reported," not "last changed."** The visible sidebar status pill (`set-status` / `set_status`) tracks the last time the agent *reported* the value: re-reporting the same status is a **heartbeat** that refreshes its freshness clock, so a live agent that keeps asserting the same status never false-decays. (Only the visible sidebar entry works this way; the canonical `metadata_sources` `ts` stays "last changed.") Progress freshness is likewise stamped on every write and round-trips across relaunch.

**`set-status` / `set-progress` also mirror the canonical key into the panel store.** When the entry's key is a canonical agent-reportable key (`status`, `task`, `role`, `model`, `progress`), the fast path writes it through the evented `SurfaceMetadataStore` at the `explicit` tier — so `get-metadata` returns it with a last-changed `ts`, and a `status` change emits a `metadata.changed` event (`progress` records a `ts` but is deliberately not evented, for flood-control). Arbitrary display-only chips (e.g. `build`, `deploy`) stay in the sidebar store only. The mirror targets the explicit `--panel` (resolved from a ref) when you pass one, else the workspace's focused panel — pass `--panel "$C11_PANEL_ID"` so your status lands on *your* panel in a multi-agent workspace.

### Status/progress decay

Sidebar `status`/`progress` pills decay visually as they age against two operator-tunable thresholds:

| Stage | When | Rendering |
|-------|------|-----------|
| **fresh** | age < *stale* | normal |
| **stale** | *stale* ≤ age < *expiry* | dimmed + a relative-age hint (e.g. `5m`) |
| **expired** | age ≥ *expiry* | grayed out; derived `activity` (if any) takes over the pill |

Defaults: **stale 5m / expiry 15m**. Tune under **Settings → Sidebar** ("Stale After" / "Expire After"). For scripted demos/tests, the env vars `C11_SIDEBAR_STALE_SECONDS` and `C11_SIDEBAR_EXPIRE_SECONDS` (read at launch, not persisted) override the thresholds so decay is observable in seconds.

### Derived liveness (`activity`)

c11 derives a per-panel activity state — `working` or `idle` — from signals it already observes (shell-integration prompt state: a command running ⇒ `working`, back at the prompt ⇒ `idle`), reconciled on a coarse timer. It is written to the canonical `activity` key at the **`derived`** precedence tier, so it **never overwrites a fresh `explicit` status**. Workspace snapshots retain `activity` as the exception to the derived-key filter so restore can seed the live projection; c11 then recomputes it on state change. No agent cooperation is required — a panel that never self-reports but produces output still shows a derived `working`.

**Takeover.** While an explicit `status` is fresh, it renders as the agent claimed. Once it ages past *expiry*, the sidebar shows the derived `activity` instead, styled **visually distinct** (a "derived/sensed" pill, not agent-claimed). When the agent reports again, the fresh `explicit` status resumes. This is a render-layer decision keyed on `ts`; the store still holds the last `explicit` value at its own tier.

Agents do not (and cannot) write `activity` over the external socket — it is runtime-derived, like `worktree`/`branch`.

## Errors

| Code | When |
|------|------|
| `surface_not_found` | the panel ref doesn't resolve |
| `invalid_json` | `metadata` is not a JSON object, or a ref is invalid |
| `payload_too_large` | Post-merge blob exceeds 64 KiB |
| `reserved_key_invalid_type` | Canonical key written with wrong type or size; `detail.key` names it |
| `invalid_mode` | `mode` is not `"merge"` or `"replace"` |
| `invalid_source` | `source` is not in the enum |
| `invalid_keys_param` | `keys` is present but not an array of strings |
| `replace_requires_explicit` | `mode: "replace"` requested with non-`explicit` source |
| `lower_precedence` | Soft; per-key in `applied: false`, not a top-level error |

## Consumer patterns

**Lattice.** Writes `task` and `role` on the orchestrator's panel and on each sub-agent's panel. Polls `get_metadata` on a ticket's known panels to render aggregate state in the Lattice UI. `source: declare` for automated writes; `source: explicit` for user-driven writes in the Lattice UI.

**Orchestrators.** Write `status`, `progress`, `role` at each milestone. The orchestrator does not need to ping the operator — canonical keys drive sidebar chips and title bars. Also use `title` / `description` for high-signal panel identity ("SIG Delegator", "Running smoke suite across 10 shards; reports to Lattice task lat-412").

**Handoffs.** Structured handoffs between agents can ride on non-canonical keys — e.g. agent A writes `c11 set-metadata --json '{"handoff":{"from":"A","to":"B","result":{...}}}'` on agent B's panel; agent B polls `get-metadata --key handoff` at its prompt loop. Pull-on-demand, no subscribe.

**Custom panels.** Any app that creates a c11 panel (via the socket `panel.create` method) owns that panel's metadata. Use it to carry domain-specific state — a markdown viewer could write `{"doc_path":"/path/to/file.md","last_modified_ts":...}` on its own panel so other agents can pull the current doc without asking.
