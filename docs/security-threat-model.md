# c11 security threat model

This document is the canonical, indexable surface for c11's security
posture: the trust boundaries, hardened-runtime exceptions, URL handler,
WKWebView surface, Markdown renderer, AppleScript / Apple Events, camera
and microphone access, JIT and unsigned-executable-memory entitlements,
the socket control protocol, c11's private stores, the terminal clipboard
and file drops, and the `c11 show` viewer. It is a *snapshot of current
posture*, not an aspiration. Each section ends with a code-fenced `Evidence:` list of file
paths (and line ranges where useful) so a reviewer touching that area
can confirm what's true today.

The doc is referenced from `skills/release/SKILL.md` as the
release-time recheck target. When the diff signals listed in section 9
fire, the release agent reads this doc and updates it if scope
changed.

---

## 1. Trust boundaries

c11 operates with five trust tiers. Every other section refers back to
this taxonomy:

- **Operator (trusted).** The human running c11 on their own machine.
  Has full filesystem access via the OS, full control over c11's
  configuration, full ability to launch / kill / reconfigure agents.
  c11 does not try to defend against the operator.

- **Agents inside c11 terminals (semi-trusted).** Processes spawned
  inside a c11 panel — typically Claude Code, Codex, shell sessions.
  Treated as semi-trusted by default: the socket-control mode
  (`c11Only`) admits commands only from processes it traces to the c11 app
  or to a terminal c11's own hc core holds (section 8), and those processes
  can run arbitrary code in the operator's environment. The trust
  delegation is "the operator put this agent here on purpose" — c11
  doesn't sandbox agents beyond what macOS hardened runtime gives it.

- **Agents on a linked machine (semi-trusted, remote).** They reach this
  Mac's c11 only through the relay, which is default-deny: it carries the
  talk-back verbs an agent uses about its own panel (identity, title and
  description, metadata, status, flags, journal, mail), the reads they
  need, and `c11 show` (see "The `c11 show` viewer"). It never types into
  a terminal, launches an agent, or opens a browser or markdown panel
  for them (`Sources/Relay/C11RelayPolicy.swift:14-19`).

- **Web content in WKWebView (untrusted).** Any page loaded into a c11
  browser panel. Cannot reach the c11 socket (no JS bridge from web
  content to socket). Can request camera and microphone through
  WebKit's own prompt (the UI delegate answers `.prompt`), which the
  operator approves per origin; a viewer of a linked machine's show is
  denied outright (section 6). c11 declares no location usage string,
  location entitlement or geolocation delegate.

- **External local processes (gated).** Other processes on the same
  machine attempting to talk to the c11 socket. Processes of other
  accounts cannot open it outside `allowAll` (section 8). Default
  `c11Only` admits a caller it can trace to the c11 app or to a terminal
  c11's own hc core holds, and refuses every command, reads included, from
  any other caller: one it traces elsewhere, and one it cannot identify
  because that caller had closed its connection before c11 read who it was.
  It keeps unrelated tools off c11's socket; it is a same-user
  attribution gate, not a boundary against code already running as the
  operator, which has other ways to act as the operator.
  `automation` opens to any same-uid process. `password` requires the
  shared secret. `allowAll` removes all gates and widens socket
  permissions to `0o666`.

Evidence:

```
Sources/SocketControlSettings.swift                   (mode definitions)
Sources/TerminalController.swift:1285-1310            (the peer, read once at accept)
Sources/TerminalController.swift:2555-2587            (c11Only gate: an identified caller, ancestry, then hc terminal ownership)
Sources/HC/HCProcessAdmission.swift:196-218           (admission check against c11's own hc core)
Sources/HC/HCProcessAdmission.swift:452-495           (the ownership walk)
```

---

## 2. Hardened-runtime entitlements

The app declares six hardened-runtime exceptions in
`c11.entitlements`. Camera, microphone and Apple Events serve browser
panels and programs run in c11 terminals. The other three came from
upstream cmux as fixes for menu lag in notarized builds (section 7).
Diffs to this file are a high-risk signal — see section 9.

| Entitlement                                                    | Why it's there                                                                       |
| -------------------------------------------------------------- | ------------------------------------------------------------------------------------ |
| `com.apple.security.cs.disable-library-validation`             | Inherited from upstream cmux, added to stop menu lag from library validation in notarized builds. Ghostty links statically (`libghostty.a`), not as a dylib. |
| `com.apple.security.cs.allow-unsigned-executable-memory`       | Added upstream in cmux 0.48.0 to fix context-menu lag in notarized builds. No c11 or Ghostty source maps executable memory. |
| `com.apple.security.cs.allow-jit`                              | Same 0.48.0 change (paired with `allow-unsigned-executable-memory`).                   |
| `com.apple.security.device.camera`                             | Browser panels (WebKit's per-origin prompt) and programs run in c11 terminals, whose requests macOS attributes to c11 (`NSCameraUsageDescription`). |
| `com.apple.security.device.audio-input`                        | Same as above for microphone (`NSMicrophoneUsageDescription`).                         |
| `com.apple.security.automation.apple-events`                   | Lets programs run in c11 terminals send Apple Events to other apps after the macOS Automation prompt (`NSAppleEventsUsageDescription`). Receiving scripts through `c11.sdef` (section 5) does not need it. |

Camera, microphone and Apple Events are load-bearing for the uses
above. The three inherited exceptions are kept as shipped; whether c11
still needs each is unproven (section 7). If a future commit appears
to need a new entitlement, treat that as a structural change worth
reviewing here, not a routine addition.

Evidence:

```
c11.entitlements                                       (the six declarations)
```

---

## 3. URL handler

c11 declares itself a `Default` handler for `http`, `https` and, since
1.7.6 (C11-552), `c11` in `Resources/Info.plist`. The macOS URL handler is
an **untrusted-input vector**. Any local app or process, any web page via
a link, and documents authored by other users can send `c11:` URLs. This
includes agents inside c11 terminals invoking `/usr/bin/open c11://...`.
Launch Services does not authenticate their authors or prove a human
clicked. No caller-provided title, origin or permission is trusted.

An outside link can request only selection of an **existing** panel or
workspace by exact UUID, after a fresh operator confirmation. It cannot
create a workspace or panel, launch an agent or command, type, run, close,
open a path, answer an ask, or carry any parameter. The app uses the same
canonical parser as in-app links: at most 128 UTF-8 bytes; only
`c11://panel/<uuid>` or `c11://workspace/<uuid>`; no short refs, userinfo,
port, escaping, query, fragment or extra path segment. Malformed,
oversized and unavailable targets produce a bounded notice and are
consumed, never passed to another application or treated as paths.
`c11h://` is a hidden alias for the same two forms
(`Sources/PanelLinkFormat.swift:14`). The parser and the outside
confirmation treat it exactly as `c11://`, and every in-app path that
refuses or cancels `c11://` does the same for it. A web-view anchor or bare
terminal text never activates it (section 4). No c11 build registers it
with Launch Services (see below), so it grants nothing `c11://` does not.

Every admitted outside request shows a nonmodal, nonactivating confirmation
window above the frontmost app, on the pointer's display and active Space.
When another app is active at presentation (a link clicked in a browser or
chat app), the prompt takes key focus without activating c11 or becoming
main: the frontmost app stays active and no other c11 window rises. When c11
itself is active (an agent ran `open c11://` in a terminal), the prompt never
becomes key and captures no keystrokes; typing keeps going to the terminal or
window that had it, and the prompt is click-only.
It names the live destination panel (when applicable) and workspace,
and shows the canonical UUID URL. Titles are bounded plain text with control
and bidirectional override characters removed. **Cancel is the default**;
Confirm has no keyboard shortcut. Since 1.7.8 (C11-562) the row reads Confirm
then Cancel, so Cancel is the rightmost button, where a habitual "proceed"
click lands. Since 1.7.9 (C11-565), for a prompt shown from another app,
Return, keypad Enter, Escape, Command-W or Command-period cancels on the
key-up of a press that began in the prompt; a key already held when the prompt appeared, and its autorepeat, do
nothing, so a held Return never reaches the window behind. While the prompt
is key it drops every other key, including Space, Tab and every other Command
chord (Command-Q and Command-H included, so nothing reaches c11's main menu),
and c11's shortcut monitor stands aside for it. If the operator switches to
c11 (Command-Tab, the Dock) while the prompt is key, the prompt gives up key
and stays up click-only, so typing goes to c11's own window. Its buttons refuse keyboard focus.
Keyboard users and VoiceOver AXPress cannot
confirm because the gate requires a fresh mouse-down/up sequence. It stays disabled for at least the system
double-click interval or 0.75 seconds, whichever is longer, after presentation and requires a new plain mouse-down/up
sequence begun after arming. Carried-over multi-clicks are refused. A pointer
already over Confirm must leave and re-enter before it arms. Moving or hiding
the prompt or changing Spaces cancels it, so a stale action cannot authorize
a different presentation. This mitigates surprise-overlay consent, not arbitrary
hostile desktop overlays or already-authorized OS input automation. The window never becomes main
and never calls `runModal` or starts a sheet. It can become key only when it
was shown while another app was active, and only while shown. Dismissal never
moves key focus itself: when the prompt was key, the OS returns key to the
frontmost app; otherwise key stays wherever the operator put it. Only an explicit Confirm click can select the destination. Cancel,
close and the confirmation's 60-second expiry select nothing. Notices expire
after five seconds. Confirm resolves the exact
UUID again; a closed target is refused, and a panel moved to another workspace
gets a distinct notice requesting a new click. Live panel/workspace titles are
display-only and may change without invalidating the same UUID/workspace binding.
An agent-written title stays within a fixed "Panel:" prefix and one collapsed
line; it is never instructions or authority.

There is one process-wide pending confirmation or notice, no request queue,
and a two-second cooldown after dismissal. Further outside requests during
that interval or while a window is present are dropped, never queued or
auto-confirmed. On cold launch only, one bounded URL may wait for initial
session readiness. Its original 60-second deadline survives restore; subsequent
requests are dropped and an expired held URL is discarded. A multi-URL event containing any `c11:` URL is c11-only: at most its first
c11 request is considered, even when refused or rate-limited, and every folder
in that event is ignored. File-only events retain the existing folder route. A burst
cannot replace the destination under the Confirm button or pile up windows.
The process installs a Get URL Apple Event handler before launch completes.
It consumes c11 spellings before SwiftUI's scene fallback, including rejected
and rate-limited requests, so even one outside link cannot create an extra
main window. Other URL schemes retain the existing delegate route; document
and Dock-reopen Apple Event handlers are unchanged.
The handler never activates the app or restores focus on receipt. macOS
may independently launch or activate a URL's registered handler on each send,
as `open -a c11` already can; this existing OS behavior is not authority to
navigate. A hostile local app's ability to overlay desktop windows is the
operator-tier boundary in section 1, outside this confirmation's guarantee. Logs use bounded result codes and canonical
targets, not rejected URL payloads.

Confirm is the only outside-originated path allowed to switch workspaces:
the operator's explicit consent calls the existing native navigation route,
while the external sender gains no reusable authority.

In-app terminal, browser and markdown link rules remain unchanged (section
4). CLI/browser automation still refuses c11 URLs and socket commands still
cannot switch the selected workspace. Outside-link handling adds no socket,
script, command or agent permission, and confirmation is never cached.

Only the production Release bundle (`com.stage11.c11`) claims `c11:`.
This means any Release build with that production identity, including a QA
artifact, not only `/Applications/c11.app`; it has the same scheme-registration
exposure as `http` and `https`.
The build generates its Info.plist with that identity/configuration policy;
Debug products omit only `c11`, preserving their existing web schemes. The
nightly rebrand and, since 1.7.9 (C11-556), proof-signed QA apps
(`scripts/sign_artifact.py`, purpose `proof`) also remove only `c11`. c11 does not set Launch Services
preferences or appoint itself as the default handler. Each launch
re-registers its own bundle (`LSRegisterURL`,
`Sources/AppDelegate.swift:15256-15286`), which registers only the
schemes that bundle's Info.plist declares. The source Info.plist never
declares `c11h`, and the same generator strips it from any c11 build in
every configuration (`scripts/prepare-info-plist.py:14-33`).

Staging copies use the C11-536 isolation procedure: remove the entire
`CFBundleURLTypes` entry before ad hoc signing and launch, so they claim
neither `c11` nor web schemes. Inspect the **built** release and isolated
staging, tagged Debug and nightly-style bundles to verify registration and
its absence; source-plist checks
do not prove this boundary.

Separately, incoming file URLs go through `externalOpenDirectories(from:)`
and open folders as new c11 workspaces. Only `file://` URLs enter that route;
a URL resolving through symlinks into c11's own app bundle is dropped, so
Launch Services handing c11 itself to c11 does not suppress session restore.
A delivered batch containing `c11:` never invokes the folder route. A sender's
single `open` command can instead produce separate URL and folder Apple Events;
the separate file-only event keeps ordinary folder-opening behavior, even while
a link confirmation is pending. The Services menu and folder Apple Events retain
their existing behavior (section 5). Bounded logs record event class/ID and URL
kind counts without the sender's payload, so this boundary can be inspected.

Evidence:

```
Resources/Info.plist                                   (CFBundleURLTypes)
Sources/AppDelegate.swift:2790-2872                    (Get URL handler and its install, routeExternalGetURL, application(_:open:))
Sources/AppDelegate.swift:15598-15618                  (exact live target resolution)
Sources/PanelLinkFormat.swift:14-23                    (accepted schemes: c11, and the hidden c11h alias)
Sources/PanelLinkActivation.swift                      (strict parser and outside confirmation)
scripts/prepare-info-plist.py                         (production identity and Release configuration only)
GhosttyTabs.xcodeproj/project.pbxproj                  (generated Info.plist is the build input)
scripts/reload.sh                                     (tagged Debug rebrand)
scripts/reloads.sh                                    (staging removes URL types before signing)
.github/workflows/nightly.yml                         (nightly rebrand removes c11 only)
scripts/sign_artifact.py                              (proof signing removes c11 only)
Sources/AppDelegate.swift                              (externalOpenDirectories, FinderServicePathResolver)
```

---

## 4. WKWebView and web content

c11 hosts web content via WKWebView. The substrate is shared between
the embedded browser panel and any markdown / preview panel that
renders HTML. The relevant ATS posture:

- `NSAllowsArbitraryLoadsInWebContent = true` — required by the
  embedded browser to allow non-https sites the operator points at.
  This relaxation is scoped to web content; it does not relax the
  app's own networking.
- One `NSExceptionDomains` entry: `c11-loopback.localtest.me` and its
  subdomains allow `http://`. It is the alias a `c11 ssh` workspace's
  browser uses for the remote machine's loopback (its developer servers).

The browser exposes no page-reachable bridge to the c11 socket. Markdown
uses a separate, allowlisted `c11md` script-message channel described below;
its controller is never shared with browser content. There are four
`WKScriptMessageHandler`s: `c11md` (markdown only); `c11PanelLink` (Panel
links, below), registered only in the isolated `c11.panel-links` content
world; `c11FocusState` (Page guards, below), registered only in the isolated
`c11-focus` world of every browser panel; and `c11ShowFrame` (see "The `c11
show` viewer"), registered only in the isolated `c11-show` world of a show
viewer. Page scripts can reach none of the last three. New handlers must be
recorded here when introduced. The ATS relaxation applies to markdown too,
so its CSP and native navigation policy enforce the offline boundary.

Terminal and markdown clicks on web links share one router
(`openC11WebLink`, 1.1). It accepts only `http` / `https` URLs with a
host; other terminal links (a file path, `ssh:`, `mailto:`) go straight to
`NSWorkspace`. It opens a c11
browser panel when the operator's link settings and host allowlist say
so, and otherwise hands the URL to `NSWorkspace`; Option-click forces the
external browser. It never changes the selected workspace.

Panel links (1.6, C11-515, C11-525, C11-532). A `c11://panel/<uuid>` or
`c11://workspace/<uuid>` link selects the destination workspace and window,
focuses the panel and flashes it. This is the one path by which something
other than an operator's sidebar, shortcut or menu action changes the
selected workspace, so it is gated on native operator input:

- Web views (browser panels and the markdown renderer) get a document-start
  listener in the isolated `c11.panel-links` content world. Page scripts and
  socket browser automation run in the page world (c11's own helper scripts
  retry in WebKit's default client world when the page world fails) and
  cannot call its `c11PanelLink` handler or replace the prototypes it
  reads. The listener reports only the clicked anchor's `href` and the
  event's trust bits. Native code then requires all of: a trusted event, the main frame, no socket
  command in flight, a key and visible window, the same document, a plain
  left click or Return with no modifiers and no `target` other than `_self`,
  and a matching native mouse-up (within 2 points) or Return recorded by the
  web view within one second. A recent input alone never grants navigation.
  Known fail-closed gap: the listener's pattern
  (`PanelLinkActivation.swift:561`) matches `c11://` but not the `c11h://`
  alias, so a `c11h://` anchor in a web view never activates and its
  navigation is cancelled like any other panel link.
- Browser origins are limited to main-frame `file://` pages, HTTP(S) on
  exactly `localhost`, `127.0.0.1` or `::1`, and the https origins the
  operator lists (next bullet); the markdown renderer only from its own
  entry page. Other origins, iframes, scripts, redirects, forms,
  popups, `window.open`, Cmd/middle/modified clicks and `target=_blank` are
  refused, and every `c11:` or `c11h:` navigation that reaches
  `decidePolicyFor` is cancelled, as is a popup to one; neither is ever
  handed to macOS (`BrowserPanel.swift:1784-1798`). The omnibar refuses a
  typed `c11://` URL
  with a notice; `browser open|goto` and the CLI return
  `operator_activation_required`.
- Listed origins (C11-735). Settings > Browser > Sites Allowed to Open c11
  Links (`browserPanelLinkOrigins`, one origin per line) is empty by
  default, and an empty list admits nothing beyond the local origins. A line
  counts only as an exact `https://host[:port]`: `http`, wildcards, paths,
  userinfo, queries, fragments, percent-escaped hosts and numbers not
  written as WebKit writes them (`0x7f.1`, `[2001:0db8::1]`) never match;
  case and a default `:443` are normalized, a Unicode host is compared in
  its IDNA (punycode) form, and Settings refuses to save a line that is not
  such an origin. Settings shows and saves each origin in that matched
  form, so a look-alike Unicode line (or one written with `defaults`) reads
  as the punycode host it really names. A click qualifies only when the main frame's security
  origin is on the list and the page the web view shows has that same
  origin (`PanelLinkOriginPolicy.allowsListed`), so a look-alike or
  subdomain host, another port, a frame inside the page (even one from a
  listed origin), a page a listed origin redirected elsewhere and a `blob:`
  page are refused. Every native-input requirement above applies first,
  the grant is the same navigation-only open a local page gets with no
  added prompt, and an unlisted origin gets the same notice as before.
  Listing an origin trusts every page and script it serves: on the
  operator's own click, its links may move the operator to any live panel
  or workspace whose UUID it knows, with what any followed panel link does
  (the destination's window comes forward, a zoomed split is unzoomed, and
  that panel's flag is cleared as for a visit), and nothing more. The page
  decides what a click lands on: an anchor laid over its content turns a
  click meant for something else into a panel link. Web views have no
  Cmd-hover destination preview (that is the terminal's), so the link text
  is the page's own word, as on a local page. TLS is WebKit's default: an
  invalid certificate fails the load, with no way past it. Any process that
  can write the operator's c11 preferences can add an origin. The list never
  reaches a linked machine's show: its browser viewer, like its markdown
  viewer, opens no panel link from any page, listed or local (C11-739).
- Terminals act only on a native Cmd-click on a bare `c11://` URL (Ghostty's
  `link-url` matcher, pinned in the Ghostty fork) or an OSC 8 link, or the
  plain click on an OSC 8 link in a terminal on this Mac below, in a key,
  visible window. The OSC 8 label is untrusted: the Cmd-hover preview shows
  the destination's live panel title and workspace, never the label. A
  malformed `c11:` string is consumed so it never reaches Ghostty's external
  opener. Since 1.7.9 (C11-533), a Cmd-click refused only because its window
  is not key or its view is hidden shows no notice, because that refusal says
  nothing about the target; it is still refused and logged.
- While the program in a terminal holds the mouse (Claude Code fullscreen),
  Ghostty resolves no links, so c11 reads the cell's OSC 8 target itself: a
  native Cmd click on an OSC 8 `c11:` link, or a plain one in a terminal on
  this Mac, navigates through the same policy and log (`captured_click`) and
  never reaches the program (C11H-325).
  A drag, or a release off the link, hands the press to the program; other
  schemes are untouched.
- Since 2.0.1 (C11H-427) a plain click on an OSC 8 `c11:` or `c11h:` link
  printed by a terminal on this Mac also navigates with the mouse
  uncaptured, in a plain shell. The press is
  held back from Ghostty as under capture, and the open is decided at the
  real mouse-up by the same policy (native event, key window, visible view)
  and logged (`plain_click`). It waits Ghostty's `click-repeat-interval`
  (by default the system double-click interval, 0.5 s on a stock Mac) and is
  dropped, logged `plain_click`/`cancelled`, when a key comes after the
  release, focus leaves the view, another button is pressed, a new press
  comes, or the view leaves its window or is torn down. A drag of 3 pt or
  more, a release off the link, or a press that continues Ghostty's click
  sequence with no key between replays the press to Ghostty, so selection
  is unchanged. After a Shift press
  or a captured press, the next press inside its interval and cell distance
  is never held, because c11 cannot see how Ghostty counts it. Bare URL text
  and other schemes keep Ghostty's Cmd-click.
- **Posture moved in 2.0.1:** a plain click, captured or not, follows an
  OSC 8 link whose label the printing program chooses; the Cmd-hover
  preview still shows the true destination. Before 2.0.1 a plain click
  opened one only while a program held the mouse. Since C11-727 that holds
  only for a terminal whose program runs on this Mac: in a linked machine's
  terminal or a `c11 ssh` session a plain click on a `c11:` link is a click
  on text, and only a Cmd-click, which previews the true destination first,
  follows it. A terminal that has run a `c11 ssh` session keeps that mark
  after the session ends and wherever its panel moves, and a terminal c11
  cannot place counts as another machine's. c11 cannot see a plain `ssh`,
  `docker exec` or similar started inside a local terminal; there a plain
  click still follows, under the navigation-only grant below. The
  click still grants navigation only (next bullets): it selects an existing
  panel or workspace that resolves in live inventory, nothing else, and
  every activation is logged.
- The parser accepts only the exact canonical spelling (at most 128 bytes,
  a UUID path, no user, port, query or fragment). Unknown, stale or malformed
  targets resolve nothing and show a non-modal notice (a sidebar status
  link only logs). Each activation logs one structured `panel_link` line
  (target, origin, activation, result).
- A panel or workspace link grants navigation only. It answers no asks,
  lowers no flags, and grants no page-to-agent message, structure read or
  socket capability. An answer link (next) is the one link that types.
  Following a panel or workspace link counts as the operator opening the destination: that
  panel's flag notification is dismissed, and a window on another display
  comes to the operator.
  `c11 link` formats links from live inventory and has no activation power.
  The markdown sanitizer allows `c11:` in `href` so these links survive
  rendering; activation still goes through the gate above.

Answer links (C11-798). `c11://answer/<panel-uuid>?text=<one percent-encoded
line>&ask=<ask_id>` types that line into that panel and submits it, as the
operator. It is the one path by which a page puts words in front of an agent,
so it is narrower than a panel link:

- **Only the operator's own press.** It arrives through the same isolated
  listener and passes the same native-input policy as a panel link (trusted
  event, main frame, key and visible window, same document, no modifier or
  foreign `target`, a matching native mouse-up or Return within one second, no
  socket command in flight). In addition, Return counts only as a keydown
  while the link itself has focus: one pressed elsewhere, whose focus the page
  then moved onto the link, reaches WebKit as a click and is refused. A mouse
  press is a single click. And either press comes only after the page has been
  up, in a window that has been key, for at least a double-click's length (the
  system's interval, never under 0.5 s; the clock starts again when the page
  finishes loading or comes back from history). So a website cannot ask for a
  double-click, swap in a local page or close the popup that covers one on the
  first click, and have the second land on its button.
- **Only the operator's local page.** The main frame must be a `file://` page or
  HTTP(S) on `localhost`, `127.0.0.1` or `::1`, and the page the web view shows
  must have that same origin, so an inherited origin (`about:blank`, `blob:`)
  does not count. A `file://` page whose file carries `com.apple.quarantine`
  (a download), or whose mark cannot be read, is refused. The https origins the
  operator listed for panel links, the markdown renderer, every popup window
  and every viewer of a linked machine's show never answer.
- **No other route.** `PanelLinkTarget` does not parse the spelling, so a
  terminal, a markdown panel, a mail body, the address bar, another app and
  `browser open|goto` refuse it as they refuse any malformed c11 link, and
  every navigation to it (script, redirect, form, popup) is cancelled. There is
  no socket method or CLI verb for it, and the relay carries neither
  `browser.*` nor `feed.*` methods.
- **The guarded path of `c11 feed answer`.** An eligible flag or finished turn,
  a prompt read as empty or a suggestion, one paste, a second check of the
  target, the row, the operator's typing and the composer, then Return. Text is
  one line of at most 500 characters. Any control character (C0, DEL, C1) is
  refused, in `feed answer` too, so a prompt never receives an escape sequence.
  So are invisible and reordering characters, in a link only, because the
  receipt could not show them; a single joiner or emoji mark after a visible
  character is ordinary text and passes. Empty text is refused; in `feed
  answer` it opens the panel instead. The press never changes the selected
  workspace.
- **Only the question it was drawn for.** `ask` is required. It is the feed
  row's `ask_id`, a digest of the panel and the flag's raise time, kind (id
  and label) and reason, or of the panel and the finished turn's time, and it is compared with
  the live flag and journal before the paste and again before the Return. A
  flag keeps its raise time when its reason or kind is edited, so the digest,
  not the time, is what tells the new question from the old: any edit to either
  changes it. Whatever a flag later comes to carry for the operator, such as
  choices, must join the digest; panel metadata such as `flag.choices` is not
  in it. A turn is known by when c11 recorded its end: if the agent's hook
  loses the next turn's start, c11 reads that turn's end as a repeat of the
  last, and a button for the earlier turn still fits.
- **One press sends once.** While an answer is going to a panel, and for three
  seconds after one was typed, a further press for that panel does nothing.
  After a refusal that typed nothing, a press works at once.
- **A receipt and a log line.** A notice in the source panel quotes the whole
  text that was sent, or says why nothing was and whether pressing again is safe.
  The `panel_link` log line names the panel and the result, never the text;
  `flag.lowered` records the answer and `by: operator`, as for `feed answer`.

What no check covers: **the page chooses the text and what lies under the
pointer.** c11 cannot know that a button's label matches its link, or that the
operator saw the link at all, so a local page is trusted with one press. That
trust extends to whatever can put markup in such a page: a localhost server
that renders other people's content, a port forwarded from another machine to
`localhost`, a file an agent wrote, and a program that scripts the page through
`c11 browser eval` between drawing and press. What limits it: the link must name
a live panel's UUID; the receipt shows the text that went; and any program that
can script the page through c11's socket can already run
`c11 feed answer --by operator`, so the link gives it nothing new. An
operator-only page (C11-754) is a localhost page and may answer like any other;
agents cannot script it, but the program that serves it decides its links. A
download that lost its quarantine mark (copied by a tool that drops it, or
fetched by `curl`, which sets none) counts as a local file.

Mailbox drawer links (1.7.7, C11-524). Mail bodies are written by agents
and are untrusted text. The drawer makes links only of `[Title](url)` and bare
URLs whose scheme is `c11` (or its `c11h` alias), `http` or `https`; every
other scheme and all other
markup stay verbatim text. A `c11:` link goes through the same parser and
`AppDelegate.openPanelLink` as a markdown-panel link, on the operator's own
activation in the drawer (a click, the keyboard or VoiceOver; no page script,
no socket path); `http(s)` opens in
the default browser through `NSWorkspace`. The title is untrusted like an OSC 8
label: the click lands on the parsed UUID, never on what the title says.

Page-initiated app opens (1.7.7, C11-510). A page in a browser panel or one of
its popups cannot hand a non-web URL (`smb:`, `vnc:`, `ssh:`, custom app
schemes) to macOS on its own. Main-frame and subframe navigations, popups,
`window.open` and Open Link in New Panel all go through one per-panel
`BrowserExternalOpenGate`, which asks the operator in a sheet presented through
`browserPresentModalAlert` (never `runModal`). The sheet names the requesting
origin, the scheme and the app; Open has no key equivalent, so a page cannot time
a keystroke into consent, and Return or Escape cancels. One prompt per panel,
no queue, a 2-second cooldown, scripted re-asks after Cancel dropped until the
page navigates, and a hidden panel is never prompted (the drop is logged to the
workspace log). "Always allow" stores `origin scheme` pairs in
`browserExternalSchemeAllowlist`, editable in Settings > Browser; a page with
no host gets no always-allow choice. Since 1.7.8 (C11-562) the editor is a
draft: nothing is written until Save, closing Settings discards unsaved edits,
and a line that can never match is named and keeps Save disabled instead of
being dropped silently. Since 1.7.9 (C11-567) the gate and the editor both
key an IPv6 origin in brackets (`http://[::1]:8080`). A line an earlier build
saved unbracketed (`http://::1:8080 vnc`) no longer matches, so that site
prompts again, and the editor marks the line invalid until it is removed; it is
not migrated, because `::1:8080` also parses as an IPv6 address. Only `mailto:` opens without a prompt, and only right after the operator's input on the page (C11-725).
Socket and omnibar navigation (`browser open|goto`, typed URLs) still open app
links directly: that is the socket caller's or operator's own choice, within the
existing socket trust boundary. Only a typed one opens in front; a socket
caller's, a layout's or a restored panel's opens behind the front app (C11-724).

Local-file and profile isolation (1.6):

- Download Image and Download Linked File save a `file:` link only when the
  panel itself shows a local page, only for a regular file in that page's
  folder, and copy it off the main thread (C11-495). The context menu reads
  the element under the cursor (C11-497) and no longer falls back to the
  first image or an iframe's page (C11-504).
- Open Link in New Panel, Cmd-click, `target=_blank` and `window.open` open
  a `file:` link only when a local page initiated it; a sandboxed frame's
  opaque origin is refused, and a popup never hands a `file:` URL to the
  system opener (C11-505).
- Favicon fetches and omnibar search suggestions use per-profile ephemeral
  `URLSession`s with no cookie storage and no disk cache, so neither can link
  one browser profile to another (C11-496, C11-507).

Browser-triggered modals (the `http://` navigation warning, JavaScript
`alert`/`confirm`/`prompt`) are raised by page content or by
socket-driven navigation, neither of which implies a human is present.
They are presented only as sheets on the window `browserModalHostWindow`
picks (through `browserPresentModalAlert`, or directly for the panel's own
insecure-HTTP prompt), and never with `NSAlert.runModal()` — a nested
main-thread run loop is a denial-of-service against the whole app, not a security control. When
no window exists to host the sheet, the decision resolves with its
**safe default rather than prompting**: for the insecure-HTTP prompt
that is Cancel, so the navigation is denied and the host is *not*
added to the allowlist. An unattended app therefore cannot be walked
into an `http://` allowlist entry by a page that raises a prompt
nobody can answer.

Page guards (2.0, C11H-377). JavaScript dialogs, downloads, pop-up windows
and new panels are gated on the operator, so a page opens nothing that takes
the operator's focus without the operator's own input; the plain-HTTP and
app-link prompts a page can raise answer Cancel to Return and Escape.
Operator input means a real key or mouse event AppKit delivered to that
page's web view; a page's own `click()` or `dispatchEvent` never reaches
AppKit, so it never counts as input. One gate per panel, shared with its
popups, decides:

- **JavaScript dialogs.** `alert`, `confirm` and `prompt` show at once only
  while the page is on screen and the operator is with it: the page holds
  focus in the key window, or the operator touched it in the last five
  seconds. Otherwise one dialog per web view waits, with a notice, until the
  operator clicks or types in that page; a second request while one waits
  gets its safe default. At most three dialogs show per ten seconds per panel;
  past that, the safe default. A waiting dialog answers its safe default when
  its web view is replaced (crash recovery, hibernation, a profile switch) or
  the panel closes. Presentation is still only a sheet through
  `browserPresentModalAlert`.
- **Downloads.** A download proceeds only within ten seconds of the
  operator's input on the page, an address-bar submit, or a local `browser.*`
  socket command that acts on the panel's page; otherwise it is cancelled
  with a notice.
  Closing a panel cancels its downloads and removes their partial files.
- **Popups.** A scripted `window.open` opens a window only within five
  seconds of the operator's input on that page while it is on screen. A
  refused popup does not fall back to a new panel.
- **New panels (C11-725).** Every new panel or window a page opens passes
  the same rule: a `target=_blank` link, a click the page reports with Cmd or
  the middle button, a form aimed at a new window, any navigation with no
  target frame, and a popup's link into its opener's workspace. WebKit
  reports a page's own `click()` as a link activation, so the navigation type
  never counts as input. A refused one opens nothing, shows the pop-up
  notice, and raises no plain-HTTP prompt. The operator's own click,
  Cmd-click or middle-click opens as before. A panel or popup window a page
  opens takes focus only while that page holds the keyboard in the key
  window (or the operator chose Open Link in New Panel); otherwise it opens
  without taking keys the operator is typing elsewhere. A `mailto:` link opens without
  a prompt only right after the operator's input on the page; otherwise it
  asks like any other app link. The plain-HTTP prompt a page can raise
  answers Cancel to Return and Escape; its other buttons need a click.
- **Focus tracking.** Address-bar focus restore runs in the isolated
  `c11-focus` content world in every frame. Page scripts cannot see it or
  reach its `c11FocusState` handler, which accepts only messages from that
  world and its own web view and records only whether a field holds focus;
  WebKit's `frameInfo`, not the message, names the frame. A browser
  configuration's script message handlers are removed once it and every web
  view made from it are freed; closing a panel alone removes nothing
  (C11H-390).

A socket caller may instead consent explicitly (0.65.1, C11-207):
`browser open|goto --allow-insecure-http` (socket field
`allow_insecure_http: true`) grants exactly one navigation to exactly
one host and is released when that navigation settles or is superseded.
It never writes the persistent allowlist, and the outcome is reported
structurally (`proceeded` / `prompted` / `insecure_http_blocked`) rather
than by a silent no-op. This widens nothing beyond the socket's existing
trust boundary: anyone who can issue `browser open` could already point
the panel at any https site, and the loopback hosts agents actually
validate against (`localhost`, `127.0.0.1`, `::1`, `*.localtest.me`)
were allowed by default before this change. Page content cannot set the
flag; only the socket caller can.

Browsers in a `c11 ssh` workspace (2.0). An operator-only page there is on
this Mac and uses no proxy, which would hand its sign-in to the other
machine (C11-754). Any other such panel sends its traffic
through the workspace's loopback proxy broker, which accepts only clients that
present its credential (SOCKS5 username and password, or HTTP CONNECT Basic),
drawn fresh from the system random generator at each broker start and compared
in constant time. WebKit sends literal loopback hosts around any proxy, so a
content rule list blocks every load (documents, subresources, fetch/XHR,
WebSockets) whose host is `localhost`, a `.localhost` name,
`localhost.localdomain`, `ip6-localhost`, `ip6-loopback`, 127.0.0.0/8,
0.0.0.0, `::`, `::1`, `::ffff:0:0` or an IPv4-mapped loopback address. c11's own
`c11-loopback.localtest.me` rewrite, which the proxy carries to the remote's
loopback, is unaffected, and panels outside those workspaces never get the
list. A load waits until both the broker endpoint and the list are in place.
While the broker is down, the panel proxies to a listener c11 holds on
127.0.0.1 that resets every connection, so requests fail rather than go
direct, and the panel shows a banner; if that listener cannot open, the page
is taken down and held until the broker returns. Favicon fetches take the
same route, and a favicon redirect to a loopback host is refused.

Browser profiles (1.0, C11-289/C11-311): each non-default profile has
its own `WKWebsiteDataStore(forIdentifier:)`, so cookies and storage do
not cross profiles. `browser profiles clear|delete` wipe that profile's
website data and history and require confirmation; an empty, malformed
or unknown `--profile` fails instead of falling back to the default
profile. `browser cookies clear` honors host, domain, path and secure
scope and needs an explicit `all: true` to clear a whole profile.
`browser state load` restores every cookie row in the state file under that
cookie's own domain. When the file names a page, it writes local and session
storage only after navigation settles on that page's origin, and a
wrong-origin redirect returns `navigation_failed`; when it names none, it
writes into the page already shown. State files are written with mode
`0600`. Load reads only a regular file of at most 64 MiB, never through a
symlink at its name. Neither runs on a volume that keeps no owners (FAT,
exFAT, or a disk set to ignore ownership), where any account could have
written the file: load refuses with `unsafe_state_file`, and save refuses
the same way before it gathers any cookie or storage, and again on the
file it writes (C11-729).

Context-menu downloads (Download Image, Download Linked File; 1.5.1,
C11-487) of http(s) URLs go through `WKWebView.startDownload(using:)`, so
WebKit attaches only the cookies it would send for that URL and matches them
again on each redirect. c11 never copies the profile's cookie jar into a
request of its own. `data:` and `file:` downloads do not send cookies.

Every socket-driven browser wait, eval and script injection runs off the
main thread (1.0, C11-311 B006). `browser addinitscript|addstyle` install
`WKUserScript`s through the panel's `userContentController`, and
`browser addscript` runs its script once in the current page; all three
are socket-caller features, not a page-reachable bridge, and no
`WKScriptMessageHandler` was added.

The messages page (`c11 messages view`, 1.0) is a local HTML file
c11 writes (mode `0600`) and opens in a browser panel. It embeds message
bodies as JSON inside a `<script type="application/json">` block with
`<`, `>`, `&`, U+2028 and U+2029 escaped, renders them with
`textContent` only, and carries a CSP of `default-src 'none'` with
inline script and style only, no images, `base-uri 'none'` and
`form-action 'none'`. A hostile message body therefore renders as text.
The conversation web on the same page also embeds panel and workspace
titles, mailbox addresses and open/closed state read from the session
snapshot; it builds its inspector from DOM nodes and `textContent` and
its graph from SVG text nodes, never HTML strings, so agent-chosen
titles and addresses render as text too. Its only links are
`c11://panel/<uuid>` links to live panels, which the existing link gate
handles. The browser loads the page by path long after c11 writes it, so
the page gets the launch-prompt rule (C11-729): it is written under the
`messages` folder's path with every link resolved only when no other
account can change that path and no folder on it is on a volume that keeps
no owners, and otherwise in a `0700` `messages` folder in c11's per-user
folder. A page found there from an earlier run is used only when it is the
operator's, with no group or other write bit and no allow ACL. Every load
of the page in a
browser panel goes through the writer: a load from a place the page is or
was kept (a panel restored from an earlier run, a hibernated panel waking,
the default path older c11 builds saved) goes to where the writer keeps
it now, keeping its view and scope, and until the writer has written or
found the page in this run such a load waits (a writer that will never
write a page holds nothing). A main-frame load WebKit
starts itself (a restored back or forward entry, a link in a page) is
cancelled and sent through the same path. `messages view` and the
conversation web open only that page. A frame inside another local page
that names an earlier place is not redirected.

Outbound hand-off: the browser toolbar's "Open in Default Browser"
button (v0.51.0) passes the panel's current URL to
`NSWorkspace.shared.open(_:)`. It is operator-gesture-gated (explicit
click, never script-triggered) and refuses empty/`about:` schemes; a
page can influence *which* URL is handed off only by navigating itself,
which the operator sees in the address bar before clicking. A `c11 show`
viewer of this Mac never hands out its internal `c11-show:` address. Its
button is enabled when the page maps to a path the show serves whose name
passes the hand-off type rule (HTML, plain text, an image or PDF, and not
a script), with no disk read. A click hands out that file only if it
passes the handler's place checks (symlinks resolved, held inside `--dir`)
and the same type rule applied to the content type macOS reads for the
file: a regular file's comes from its extension (with none, from its
execute bit), a Finder alias's from its
alias flag, and a folder's, FIFO's or app bundle's from its kind, so it is
what macOS will treat the file as, not what its bytes are (a `.webloc`
renamed `.html` is HTML, and opens as a document). A name the type rule
refuses (a script, a `.webloc`, an app, an executable with no extension)
disables the button. A file only the disk can refuse (missing, a folder or
FIFO with a page's name, a Finder alias with a page's name, or a page name
linked to a script) leaves the button enabled; the click opens nothing and
beeps. A show viewer's `file:` page passes the same type rules and
symlink resolution, with no `--dir` hold. The show's 8 MB cap is not
applied: it guards the viewer's memory. Open Link in Default Browser applies the
same checks to a show link. A linked machine's viewers, browser and
markdown, hand out nothing: no page, and no link from a click or a menu. The session refuses its paths itself,
and a show viewer's web view whose session is gone refuses every link.
The viewer's own fence is described in "The `c11 show` viewer".

Evidence:

```
Resources/Info.plist:206-220                           (NSAppTransportSecurity)
Sources/Panels/BrowserPanel.swift                      (browser substrate; websiteDataStore(for:) per profile)
Sources/Panels/BrowserPanel.swift:17-39                (openC11WebLink, shared terminal/markdown link router)
Sources/Panels/BrowserPanel.swift:1784-1798            (panel links never handed to macOS; c11:/c11h: navigations cancelled)
Sources/PanelLinkActivation.swift                      (c11:// parser, origin and native-intent policy, isolated-world listener, terminal policy and preview)
Sources/PanelLinkActivation.swift:561                  (isolated-world listener pattern; c11h:// not matched, fail-closed)
Sources/PanelLinkActivation.swift                      (C11-735: PanelLinkOriginSettings, allowsListed, PanelLinkWebClick verdict)
Sources/AnswerLink.swift                               (answer links: parser, press verdict, downloaded-file check, repeat guard, receipt)
Sources/SocketHandlers/FeedHandlers.swift              (answerFromLink and feed.answer: one guarded submission)
Sources/PanelLinkActivation.swift                      (PanelLinkPress: held press, held plain click, click sequence)
Sources/GhosttyTerminalView.swift                      (terminal link press, hold and replay; plain_click open and cancel)
Sources/Panels/BrowserPageGuards.swift:13-31           (operator activation windows)
Sources/Panels/BrowserPageGuards.swift:43-122          (download policy; downloads cancelled and removed on close)
Sources/Panels/BrowserPageGuards.swift:126-141         (popup policy)
Sources/Panels/BrowserPageGuards.swift:143-152         (new-panel policy: the popup rule for every panel a page opens)
Sources/Panels/BrowserPageGuards.swift:156-337         (JS dialog policy, rate limit and gate)
Sources/Panels/BrowserPageGuards.swift:346-481         (c11-focus world, c11FocusState handler)
Sources/Panels/BrowserPageGuards.swift:494             (script message handler lease)
Sources/Panels/BrowserPanel.swift:2849                 (a replaced web view's waiting dialog answers its safe default)
Sources/Panels/BrowserPanel.swift:3412                 (focus tracking installed in every browser configuration)
Sources/Panels/BrowserPanel.swift:8263                 (download decision)
Sources/Panels/BrowserPanel.swift:8338                 (JS dialogs through the gate)
Sources/Panels/BrowserPanel.swift:3518-3528            (one operator gate for popups and new panels; refusal shows the notice)
Sources/Panels/BrowserPanel.swift:8100-8117            (no-target-frame and new-panel navigations through the gate)
Sources/Panels/BrowserPanel.swift:8410-8421            (popups and the new-panel fallback need operator input)
Sources/Panels/BrowserPanel.swift:1479                 (plain-HTTP and app-link prompts: Return and Escape cancel)
Sources/Panels/BrowserPopupWindowController.swift:521,672 (a popup's own popups, opener-panel links and no-target navigations through the gate)
Sources/Panels/BrowserPanel.swift:53-68                (c11 ssh broker credential)
Sources/Panels/BrowserPanel.swift:81-190               (c11 ssh routing; favicon route and redirect guard)
Sources/Panels/BrowserPanel.swift:197                  (load gate: waits for broker endpoint and loopback list)
Sources/Panels/BrowserPanel.swift:255-359              (c11 ssh loopback content rule list)
Sources/Panels/BrowserPanel.swift:361-434              (refusing 127.0.0.1 listener while the broker is down)
Sources/Panels/BrowserPanelView.swift:611              (broker-down banner)
Sources/Workspace.swift:3756-4066                      (broker handshake: credential, constant-time compare)
Sources/Workspace.swift:4626-4641                      (fresh credential per broker start)
Sources/AppDelegate.swift                              (openPanelLink: the only link-driven workspace selection)
Sources/Panels/MarkdownWebRenderer.swift               (installs the panel-link listener for the markdown entry page)
Resources/markdown-viewer/viewer.js                    (sanitizer ALLOWED_URI_REGEXP admits c11:)
Sources/SocketHandlers/BrowserQueryHandlers.swift      (cookies, state load, init scripts and styles)
Sources/SocketHandlers/BrowserHandlers.swift           (browser profiles list, clear and delete; --profile resolution)
Sources/Messages/MessagesPageWeb.swift                 (conversation web: DOM and SVG text nodes, panel links)
Sources/PrivateFileWriter.swift                        (private state file read/write)
Sources/Messages/MessagesPage.swift                    (messages page renderer, CSP, JSON escaping)
Sources/Panels/BrowserPanelView.swift                  (panel host)
Sources/BrowserWindowPortal.swift                      (popout / portal layer)
Sources/BrowserSnapshotStore.swift                     (snapshot capture)
Sources/Panels/BrowserExternalOpenGate.swift          (page-initiated app opens: consent sheet, allowlist, coalescing)
Sources/Mailbox/MailboxBodyLinks.swift                 (mail body link scan: c11, http, https only)
Sources/MailboxDrawerView.swift                        (drawer OpenURLAction: openPanelLink or NSWorkspace for http(s))
```

---

## Markdown document renderer (1.1: C11-358, C11-359 and follow-ups)

Markdown panels load a bundled, offline WKWebView renderer through
`c11md://bundle/index.html`. They never receive `file://` read access.
1.1 replaces the 1.0 renderer; the `mmdc` subprocess 1.0 ran on Mermaid
blocks is gone, and diagrams render inside the page.
Each panel gets its own content controller and directory capabilities; the
process pool and nonpersistent website data store are shared. A panel that
has never been visible does not allocate a web view until a socket query
needs one. Every visible reader stays
live; a process-wide LRU retains at most four hidden readers. Eviction captures
source line/offset, mode and find query, then removes the message handler and
releases WebKit. Queries pin their renderer until completion. Recreation restores
transient reading state before revealing the reader; raw content queries remain
model-only even when no web view exists.

The native scheme handler sends a restrictive CSP response header and injects
the same policy before the bundled
page's scripts: scripts and fonts come only from `c11md:`, images only from
`c11md-asset:`, and inline script, connections, frames, objects, forms and
base URLs are denied. Document text enters `c11md.load` as a JSON argument,
never interpolated JavaScript or a page URL. markdown-it runs with raw HTML
off. Every rendered block passes DOMPurify, which forbids script, style,
iframe, object, embed, form and media elements and limits URLs to `http(s)`,
`mailto`, `file`, `c11`, `c11md-asset` and relative references. KaTeX runs with
`trust: false`. Mermaid runs at `securityLevel: 'strict'`. The viewer
refuses any diagram carrying an `init` or `initialize` directive in any form
Mermaid's own grammar accepts, anywhere in the source, and any frontmatter
line other than a blank, a comment, `title:` or `displayMode:` (1.5.1,
C11-498), so a diagram cannot change the renderer's configuration. Its SVG is sanitized again without links,
images, event attributes or external `url()`. HTML labels stay off, and
`foreignObject` is removed, except in a flowchart or state diagram whose
labels contain `$$` math (1.3: C11-456). There KaTeX renders each formula
to MathML (`trust:
false`, `output: 'mathml'`) before Mermaid measures it, labels become HTML,
and each `foreignObject` body is sanitized separately against a fixed
allowlist of text and MathML elements and presentation attributes
(`mathLabelTags` / `mathLabelAttrs`), with no data or ARIA attributes and a
filtered `style`. Because the CSP allows no inline script, a sanitizer
bypass still cannot run script: the only page script is the bundled
renderer.

Local raster images use `c11md-asset://doc/`. The handler percent-decodes
paths exactly once, treats remaining percent sequences as literal names,
rejects traversal, checks the resolved real path against the image root,
and opens each component relative to a pinned
directory descriptor without following symlinks. A symlink resolving within
that tree is allowed; one escaping it is denied. HTML, SVG and script files
are not image resources, and the bytes must decode as a raster image. Reads
are bounded to 20 MiB per image and run off
main; stopped scheme requests receive no late callbacks. This capability
permits the document to display images in its directory tree, including
subdirectories, and grants no arbitrary file-read bridge. The image root is
the directory of the document the reader currently shows. In-panel
navigation (links, palette, backlinks, history, `markdown.navigate`) moves
the root to the new document's directory, pinned by a fresh descriptor the
same way (1.3: C11-387). The scope never widens: each root is exactly one
document's directory, retargeting to the directory already pinned keeps the
existing descriptor (so a directory swapped in underneath is still ignored),
in-flight requests finish under the root they started with, reads stay
image-typed and bounded, and the page has no channel to send bytes out.

Only the initial bundled main-frame navigation is allowed. Document links,
redirects, frames, downloads and new windows cannot navigate the reader,
and the context menu drops WebKit's open, download, reload and copy-link
items. The page posts ten message types on `c11md`: `ready`, `state`,
`rendered`, `error`, `link`, `peek`, `corpusNavigate`, `copy`,
`outlineDismiss` and `escapeUnhandled`. Native drops any message that does
not come from the current web view's main frame loaded from
`c11md://bundle`, or whose body is not a typed dictionary. It drops an
href or path over 16 KiB and copied text over 1 MiB, and cuts a corpus
fragment to 512 characters. What a message can cause:

- `link`: native re-resolves the raw href and never trusts the page's
  resolved URL or kind. Anchors stay in the document. A relative link (no
  scheme, not absolute) to a `.md`, `.markdown` or `.mdown` file navigates
  the panel in place, or opens a new markdown panel with ⌘ or the
  open-in-new-panel setting, only if the target is still a markdown file
  after symlink resolution and lies inside the source document's scope:
  the nearest ancestor directory containing `.git` (directory or file),
  else the document's own directory. Reads use the pinned descriptor walk
  with a 20 MiB cap. HTTP(S) links with a host and no userinfo go through
  `openC11WebLink` (section 4). Mail links accept recipients, cc, bcc,
  subject and body only; hosts, ports, fragments, other fields and control
  characters are refused, and the link opens through `NSWorkspace`.
  `file:` URLs, absolute paths, other schemes and non-markdown files are
  refused. An href's scheme is read from its own text (RFC 3986), so no
  parse of the rest can make a `file:` link look relative. A document link
  never hands a local file to Launch Services. In a linked machine's show
  none of this reads this Mac (see "The `c11 show` viewer").
- `peek`: after a 280 ms hover on an anchor or relative link, native
  resolves the href as for `link`, reads the target markdown under the same
  scope with a 256 KiB cap, and returns the text for an inert preview that
  loads no images or assets. Besides the in-scope markdown that `link` and
  `corpusNavigate` load as the new document, this is the only file content
  a page message can make native read, and it stays in the page.
- `corpusNavigate`: navigates the panel only to a document in native's
  latest corpus snapshot, only to one of its known heading slugs, and, for
  a backlink, only when the snapshot records a link from that document to
  the current one.
- `copy` writes the text to the general pasteboard. `state`, `rendered`,
  `error`, `ready`, `outlineDismiss` and `escapeUnhandled` update transient
  reader state and the persisted outline choice. Content-state messages
  remain transient; durable presentation fields use the session snapshot.

No message runs a socket command, a shell or an evaluator, or writes a
file the page chooses; `state` reaches socket clients only through
`markdown.visible`.
Native does not verify a user gesture for `link`, `peek` or `copy`; those
rest on the page running only bundled script, which the CSP and sanitizers
above enforce.

Corpus index (⌘K palette, Referenced by, ticket cards). Every markdown
panel with a local file, visible or hidden and including panels restored at
launch, indexes its scope root on a utility queue. In a git checkout it
lists files with `/usr/bin/git ls-files --cached --others
--exclude-standard`; otherwise it walks the directory without following
symlinks, skipping `.git`, `.claude`, `.lattice`, `node_modules`, build
output and similar directories. It reads only markdown files that resolve
inside the root, through the pinned descriptor walk, within fixed bounds
(5,000 documents, 50,000 visited entries, 1 MiB per file, 64 MiB total,
plus heading, link and ticket caps). Ticket cards read `.lattice/ids.json`,
`config.json` and `tasks/<id>.json` read-only through the same pinned root
(4 MiB per board file, 256 KiB per task). An FSEvents watcher refreshes the
index and runs `git check-ignore` on changed paths. The page receives the
snapshot (absolute and relative paths, titles, headings, link edges, ticket
title and status) as one JSON string and renders it with `textContent`.

Both git invocations run in the corpus root through
`UntrustedRepositoryGit`, because that repository's own `.git/config` is
untrusted: an extracted archive can ship a hostile `.git/` owned by the
operator, although `git clone` does not copy a remote's config. Two keys
there would otherwise start a program with no click, on open, on restore
and on file changes. `core.fsmonitor` runs its hook on every index read. A
promisor remote (`extensions.partialClone`) lazily fetches a missing
object over a transport such as `ext::<command>`. Every invocation passes
`--no-pager -c core.fsmonitor=false -c core.hooksPath=/dev/null -c
core.untrackedCache=false -c protocol.allow=never -c
safe.bareRepository=explicit`. It runs with inherited `GIT_*` variables
removed (except `GIT_CONFIG_GLOBAL`), an empty `GIT_ALLOW_PROTOCOL` (no
transport, whatever `protocol.*` config says), `GIT_NO_LAZY_FETCH=1`,
`GIT_WORK_TREE` set to the corpus root, `GIT_CONFIG_NOSYSTEM=1`,
`GIT_TERMINAL_PROMPT=0`, an empty `GIT_ASKPASS`, `GIT_PAGER=cat`,
`GIT_OPTIONAL_LOCKS=0`, and `GIT_CEILING_DIRECTORIES` at the root's
parent. git's ownership check (`safe.directory`) stays on, so a repository
owned by another account falls back to the directory walk. Each call is
killed at a timeout, so a FIFO in place of `.gitignore` or the index
cannot wedge the indexer. For an ordinary repository the output is
unchanged. `MarkdownCorpusIndexTests` proves that a repository configured
with both programs runs neither, including with `GIT_NO_LAZY_FETCH` off
as on git that predates it. A git-aware shell prompt has the same exposure on
`cd`.

Repository blueprint files under `.c11/blueprints` and `.cmux/blueprints`
are untrusted. Starter ids, aliases and built-in names ignore case and
surrounding whitespace and always resolve to the app bundle before any
path lookup; other names prefer user and built-in blueprints over a repo
file. A repo blueprint applies only when chosen by its own non-reserved
name, `saved:<path>` or an explicit path, and then its commands run as
written. An unknown bare word is never looked up as a file in the cwd;
pass a path containing `/`, starting with `~` or `.`, or ending in `.json`
or `.md`. The remembered default accepts only known starter ids, and
exports reject reserved names and names that look like paths.

The workspace git probes (#650) run through the same helper, automatically
and with no click: when a workspace opens or is restored in a directory,
when a terminal's directory changes, and when an agent launches there.
They are `branch --show-current`, `status --porcelain -uno` and `remote
get-url origin` for the sidebar's branch and dirty state, and the
`rev-parse`, `symbolic-ref` and `config -f .gitmodules` calls behind the
worktree and submodule chips. They take the same arguments and
environment, except that git discovers the repository upward from the
working directory, as a shell does, with no `GIT_WORK_TREE` pin or
ceiling, and honors `core.worktree`, which submodules need. `status` adds
a third route to a program: it hashes every stat-dirty file, which is
every tracked file in a fresh extraction, through the
`filter.<driver>.clean` or `.process` command that `.gitattributes`
selects, and its submodule check starts a `git status` child in each
populated gitlink under that submodule's own config. Before `status` runs,
the helper visits the repository and every populated gitlink below it,
from the same directory and with the same discovery as the command, lists
`filter.*` keys with `git config --show-scope`, and empties with `-c`
every key the operator's global config does not set. A key the operator
also sets globally gets its global value back, so a globally installed Git
LFS still runs, and git hands `-c` to its submodule children. A driver
name containing `=`, a listing that fails, or more than 64 repositories
refuses the dirty check instead of running it, and one deadline bounds the
scan and the command. Output matches plain git.
`WorkspaceGitProbeHardeningTests` proves that a superproject with an
fsmonitor hook and a required clean filter, over a submodule with its own
clean filter, runs none of the three, from a subdirectory or from inside
the submodule, and still reports the branch and dirty state. Two git
callers stay unhardened: the c11 CLI's version probe, which runs only in
c11's own dev checkout, and the shell integration's `git branch` and `git
remote` calls, which run in the operator's shell like any prompt.

Agent and socket control (1.1). `markdown.scroll`, `navigate`, `history`,
`links`, `backlinks`, `visible` (with a `watch` stream), `theme`,
`typeface`, `font` and `open_external` join `markdown.open` and
`markdown.get_content`. They pass the same connection gate, password check
and explicit-target rules as every other method (section 8); the
`visible --watch` stream runs the password check itself because it bypasses
the ordinary dispatcher. `markdown.navigate`, like `markdown.open`, accepts
any readable regular file by absolute path, with no markdown or scope check,
and the history entries it creates keep that exemption for back and
forward. `markdown.open_external` hands the panel's current file to Launch
Services. Neither crosses the socket tier: a caller the mode admits can
already read or open those files itself. `markdown.visible` reports reading
state, including the find query and up to 120 characters of the operator's
selection in the reader. `markdown.links` reads up to 16 in-scope link
targets (256 KiB each, 4 MiB total) to check fragments.

Evidence:

```
Sources/MarkdownAssetPolicy.swift:19-55               (pinned descriptor reads)
Sources/MarkdownAssetPolicy.swift:58-74               (scope root: nearest .git ancestor)
Sources/MarkdownAssetPolicy.swift:80                  (CSP)
Sources/MarkdownAssetPolicy.swift:89-93               (retargeted image root, never wider)
Sources/MarkdownAssetPolicy.swift:95-151              (scheme handler path and type policy)
Sources/MarkdownAssetPolicy.swift:155-234              (link and mailto validation)
Sources/MarkdownAssetPolicy.swift:244-365              (navigation scope, markdown-only, agentCLI exemption)
Sources/Panels/MarkdownWebRenderer.swift:622-762       (c11md message validation and dispatch)
Sources/Panels/MarkdownWebRenderer.swift:826-989       (link routing and peek reads)
Sources/Panels/MarkdownWebRenderer.swift:994-1005      (navigation and new-window denial)
Sources/Panels/MarkdownWebRenderer.swift:7-58          (scheme handler; image root retargeted per document)
Sources/Panels/MarkdownWebRenderer.swift:1080-1122     (configuration and c11md handler)
Sources/MarkdownCorpusIndex.swift:100-118              (corpusNavigate validation)
Sources/MarkdownCorpusIndex.swift:245-265              (corpus bounds and skipped directories)
Sources/MarkdownCorpusIndex.swift:557-587              (git check-ignore on file events)
Sources/MarkdownCorpusIndex.swift:827-839              (git ls-files discovery)
Sources/MarkdownCorpusIndex.swift:988-1040             (read-only .lattice ticket cards)
Sources/UntrustedRepositoryGit.swift:45-59             (git -c overrides)
Sources/UntrustedRepositoryGit.swift:86-123            (git environment; work-tree pin for .topLevel)
Sources/UntrustedRepositoryGit.swift:176-256           (filter.* scan and overrides for status)
Sources/WorkspaceBlueprintStore.swift:29-49            (reference normalization, path shape and safe default)
Sources/WorkspaceBlueprintStore.swift:278-287          (builtInEntry and reserved reference lookup)
Sources/WorkspaceBlueprintStore.swift:291-307          (resolveLayoutReference: saved URL and name precedence)
Sources/WorkspaceManager.swift:2354-2416               (workspace git probe, hardened status)
Sources/Metadata/GitContextResolver.swift:198-266      (ProcessGitRunner via UntrustedRepositoryGit)
Sources/SocketHandlers/MarkdownFeedbackHandlers.swift:286-313   (markdown socket methods)
Sources/SocketHandlers/MarkdownFeedbackHandlers.swift:460-517   (markdown.navigate, agentCLI origin)
Sources/SocketHandlers/MarkdownFeedbackHandlers.swift:860-902   (markdown.open_external)
Resources/markdown-viewer/viewer.js:28-33              (markdown-it config)
Resources/markdown-viewer/viewer.js:200-203            (DOMPurify config)
Resources/markdown-viewer/viewer.js:1041-1194          (Mermaid config, math labels and SVG cleaning)
Resources/markdown-viewer/BRIDGE.md                    (renderer contract)
c11Tests/MarkdownAssetPolicyTests.swift               (positive and negative capabilities)
c11Tests/MarkdownCorpusIndexTests.swift               (corpus discovery and bounds; hostile repository config)
c11Tests/WorkspaceGitProbeHardeningTests.swift        (hostile fsmonitor and filters in a workspace repository)
c11Tests/MarkdownPresentationTests.swift              (field-local restore fallback)
```

---

## 5. AppleScript and Apple Events

c11 declares an AppleScript bridge:

- `NSAppleScriptEnabled = true` in `Info.plist`.
- Scripting dictionary at `Resources/c11.sdef`.
- Two NSServices entries (`openTab`, `openWindow`) that deliver
  filename pasteboard payloads to `AppDelegate.openTab` /
  `AppDelegate.openWindow`.

What this means in practice:

- Every verb and object lookup in `c11.sdef` first checks Ghostty's
  `macos-applescript` setting. c11's Ghostty does not define that
  setting, so the check fails: every verb is refused with
  `errAEEventNotPermitted`, and object lookups return nothing, so
  `count` and `exists` see no objects.
- The Services menu sends folder paths (`NSFilenamesPboardType` /
  `public.plain-text`) to `openTab` / `openWindow`, which in turn
  call `externalOpenDirectories(from:)`.

The `c11.sdef` is the contract for what AppleScript can do; new verbs
require an entry there and must be reflected in this doc.

Evidence:

```
Resources/Info.plist:106-150                           (NSAppleScriptEnabled, OSAScriptingDefinition, NSServices)
Resources/c11.sdef                                     (scripting dictionary; 1.0 renames tab terms to workspace, old names kept as hidden synonyms)
Sources/AppleScriptSupport.swift:86-99                 (isAppleScriptEnabled, validateScript)
Sources/GhosttyTerminalView.swift:1964-1970            (appleScriptAutomationEnabled reads macos-applescript)
Sources/AppDelegate.swift:8286                         (openWindow service entry)
Sources/AppDelegate.swift:8294                         (openTab service entry)
Sources/AppDelegate.swift:8307                         (openFromServicePasteboard)
```

---

## 6. Camera and microphone

c11 declares `NSCameraUsageDescription` and
`NSMicrophoneUsageDescription` in `Info.plist`, both worded for "a
program running within c11": macOS attributes a terminal program's
camera or microphone request to c11. Web content in browser panels can
use them too: the WKWebView UI delegate answers every media request
with `.prompt`, so WebKit asks the operator per origin, and macOS gates
actual capture for c11 as a whole. A viewer of a linked machine's show is
denied outright (see "The `c11 show` viewer").

c11's first-party Swift code does **not** capture audio or video. If
that ever changes, the threat model section here needs to be rewritten
to describe the capture path, retention, and any storage location.

Evidence:

```
Resources/Info.plist:44-47                             (usage descriptions)
c11.entitlements                                       (device.camera, device.audio-input)
Sources/Panels/BrowserPanel.swift:8477-8486            (media capture: .prompt, a linked machine's viewer .deny)
Sources/Panels/BrowserPopupWindowController.swift:650-658 (the same for popups)
```

---

## 7. JIT, unsigned executable memory, disable-library-validation

These three entitlements are the most-commonly-flagged items by
hardened-runtime auditors. All three came from upstream cmux as fixes
for menu lag in notarized builds:

- **`disable-library-validation`**: library validation checked every
  library as it loaded and slowed the menu bar. Ghostty is not loaded at
  runtime: `GhosttyKit` is a static library (`libghostty.a`) linked into
  the app binary. Sparkle's appcast is an XML feed, not code.
- **`allow-jit` + `allow-unsigned-executable-memory`**: added in cmux
  0.48.0 for context-menu lag. WebKit runs page JavaScript in its own
  WebContent process, and no c11 or Ghostty source maps executable
  memory.

c11 keeps all three as shipped. Whether each is still needed is
unproven; removing one is a change to test in a signed, notarized
build, not a routine edit.

Evidence:

```
c11.entitlements                                       (the three exceptions)
Sources/Update/UpdateController.swift                  (Sparkle wiring; relevant when reviewing the update path)
Sources/Update/UpdateDriver.swift                      (SPUUserDriver, the custom update UI)
Sources/Update/UpdateDelegate.swift                    (SPUUpdaterDelegate)
GhosttyKit.xcframework                                 (Ghostty from ghostty/, a static library linked into the app)
```

---

## 8. Socket control

The c11 socket is a Unix-domain socket at
`~/Library/Application Support/c11/c11.sock` (release). Debug, staging,
nightly and tagged builds bind in c11's per-user folder,
`$(getconf DARWIN_USER_TEMP_DIR)c11`, as `c11-debug.sock`,
`c11-staging.sock`, `c11-nightly.sock` or `c11-debug-<tag>.sock` (a long
name is shortened with a hash to fit `sun_path`). That folder is created
`0700`, must be owned by the operator and must not be a symlink, so another
local account cannot take a fixed socket name first, as it could in shared
`/tmp`. For shells started with an older `/tmp/<name>.sock` path, c11 keeps a
symlink at that name pointing at its socket. It replaces the name only when it
is missing, c11's own symlink, or c11's own socket with no listener, and an
entry another account owns is left alone. Control modes are defined by
`SocketControlMode`:

| Mode         | Who can connect                                  | Socket perms |
| ------------ | ------------------------------------------------ | ------------ |
| `off`        | Nobody — listener disabled.                       | n/a          |
| `c11Only`    | Processes c11 identifies at accept whose ancestry includes the c11 app or a terminal c11's own hc core holds. | `0o600`      |
| `automation` | Any local process with the same uid.              | `0o600`      |
| `password`   | Any same-uid local process that authenticates.    | `0o600`      |
| `allowAll`   | Anyone with filesystem access to the socket file. | `0o666`      |

A `C11_SOCKET_PATH` override is honored only for a path c11 owns: one inside
an `Application Support/c11` folder, or one named `c11.sock`, `c11-….sock`
or `c11.….sock` in the per-user folder or `/tmp`. Any other path is never
bound. The breadcrumbs that name the last bound socket (in `Application
Support/c11/`, the per-user folder, and `/tmp/c11-last-socket-path` for
older readers) are written `0600` through an exclusive, no-follow temporary
file and a rename. One another account owns is left alone, and a breadcrumb
is read only when it is a regular file the operator owns with a single link.

Default mode on a fresh install: `c11Only`. Its rule, for every command:

1. c11 reads who is calling once, when it accepts the connection: the
   peer's pid (`LOCAL_PEERPID`) and the start time of the process that
   holds that pid then. The kernel names a peer only while the peer still
   holds its end of the connection. For one that has already closed, the
   pid, effective pid, executable UUID and audit token are all unreadable,
   and what remains (`LOCAL_PEERCRED`) is a uid with no process.
2. A caller c11 could not identify that way gets no command at all, reads
   included. One that was already gone when c11 accepted is dropped with
   its command unread (macOS allows no socket option on such a connection,
   so c11 could not answer it safely either). One that closed after that
   and before c11 read its pid has every command refused
   (`hc_caller_not_owned`, `stop=caller_unidentified`). Having closed,
   neither could have read a reply. A refusal writes one line to the
   unified log (`hc.admission`), with no command text. In a burst the
   first is written in full and the rest are counted, in at most one
   summary line a second (`caller_unidentified: N more refused`), so a
   flood cannot push c11's other lines out of the log. A connection that
   closed without sending anything writes none. A client that waits for
   its reply, or only shuts down its sending side, stays readable; c11's
   CLI and every sender in its shell integration wait.
3. The gate walks an identified caller's parents
   (`TerminalController.descends`). A process with c11 on that chain is
   admitted, provided every parent on the way started before its child and
   the caller's pid is still the process seen at accept (same start time).
   A process that took a dead process's number is judged neither as the
   caller nor as one of its parents.
4. Terminals that hc holds are not descendants of c11, so a caller outside
   c11's chain is traced, with the operator's uid at every step, to the
   root process of a terminal that c11's own hc core records (that recorded
   root, such as `login`, may run root-effective when its real uid is the
   operator's); commands from a caller it cannot place there are refused
   (`hc_inventory_pending` while the core's inventory settles, then
   `hc_caller_not_owned`).

Like the ancestry check, this is a same-user attribution gate, not a
boundary against code running as the operator (section 1). The other modes
ask for no ancestry: an unidentified caller is judged by the password login
in `password`, and by nothing further in `automation` and `allowAll`.

The connection reader bounds what a caller can make c11 hold before a
command is complete, checked after each 4 KiB read. One command line may
be 64 MiB; a longer one is refused (`request_too_large`), nothing of it is
run and the connection is closed, which a client still writing sees as a
failed write. c11's own clients send nothing near that: the CLI stops a
JSON workspace plan at 16 MiB and hc stops one terminal input under 1 MiB,
each somewhat larger on the wire once escaped. A connection that would be
refused at that moment (the `c11Only` rule above, or no password login
yet) may hold 1 MiB of an unfinished line; past that c11 answers with the
refusal that connection would get and closes it without reading the rest.
One whose answer at that size is `hc_inventory_pending` is held there,
unread, for up to 2 seconds, as long as the CLI retries that answer on a
short command, and is then admitted or refused. The bound is per
connection, on bytes held; it is not a limit on how many connections a
process the socket's permissions let in may open. As of v0.58.0,
command *dispatch* lives in per-domain handlers
under `Sources/SocketHandlers/`; the connection ACL and ancestry gate
remain in `TerminalController`, and the hc ownership walk is in
`Sources/HC/HCProcessAdmission.swift`. Also as of v0.58.0, the panel metadata
writes (title, description, metadata, agent) reject an empty or absent
panel ref outright, so a malformed ref can no longer route such a write
to the operator-focused panel.

Password mode reads its secret from (in order):
1. `C11_SOCKET_PASSWORD` environment variable, or its legacy twin
   `CMUX_SOCKET_PASSWORD` when that one is not set
   (`SocketControlSettings.swift:86`, `:301`; `c11Env`).
2. The file `~/Library/Application Support/c11/socket-control-password`.

c11 neither reads nor deletes the legacy cmux Keychain item and does not
migrate it (`SocketControlSettings.swift:136-147`, `:223-235`).

The CLI finds the password it sends in the same places, by the same rule:
`--password`, then the environment (`C11_SOCKET_PASSWORD` if it is set at
all, else its legacy twin `CMUX_SOCKET_PASSWORD`), then the same file
(`SocketPasswordResolver`, `CLI/CLISocketConfig.swift`). It sends `auth`
only when one of them holds a password, and it makes no Keychain call: the
built CLI links none, which `CLISocketPasswordTests` checks along with each
source against a stand-in password socket.

c11 starts ssh and scp without `C11_SOCKET_PASSWORD` and
`CMUX_SOCKET_PASSWORD`, so an ssh config that sends `C11_*` (`SendEnv`)
cannot carry the password to another machine, and the shell `c11 ssh` sets
up there unsets both again (C11-752). An ssh typed in a terminal is not
c11's and keeps that shell's environment.

Login (`auth` / `auth.login`) lasts for one connection. The mode is read
per command, so switching to password mode also locks connections that
are already open, and the `markdown.visible --watch` stream checks the
login itself because it bypasses the ordinary dispatcher (1.1, C11-347).
`SocketPasswordModeTests` drive these paths against a stub password
source, never the machine's real one.

Every mode other than `allowAll` uses `0o600` socket permissions; only
`allowAll` widens to `0o666`.

The regression boundary for the gate is three sets of tests:
`c11Tests/TerminalControllerSocketSecurityTests.swift` (socket
permissions per mode and the focus policy),
`c11Tests/HCProcessAdmissionTests.swift` (the ownership walk against
c11's own hc core) and `SocketPasswordModeTests` (password mode). New
socket modes or changes to the gate require updates to those tests as
well as this doc.

Local persistent artifacts written by the socket/telemetry layer: the
panel-metadata snapshots, the mailbox tree, and (new in v0.58.0) the
events NDJSON log under `~/Library/Application Support/c11/` — an
append-only record of panel lifecycle, canonical-metadata changes,
liveness transitions, and mailbox deliveries. All are plaintext,
uid-scoped files in the same trust class: readable by any process
running as the operator. The session snapshot that
carries the panel metadata (`c11/session-<bundle id>.json`) also carries
the scrollback of terminals hc does not keep
(`Sources/SessionPersistence.swift:574-597`), as do up to ten earlier
copies in `c11/session-history/` (`:1293-1336`), and the events log carries
sent text (below). Since 2.0.3 (C11H-439) only the release app and
its staging and nightly channels keep the mailbox tree there. A debug or
tagged build keeps its own under
`~/Library/Application Support/c11-dev/<bundle id>/`, and a test process
uses a temporary folder removed when it exits normally. Each terminal names its
app's mailbox folder to the CLI in `C11_MAILBOX_STATE_DIR`. A workspace's
mailbox folder is removed when the workspace closes for good holding no
file.

Since 1.0 the events log is no longer content-free. Every successful
`send`, `send-key` and `paste`, and each resume command c11 types itself,
writes a `panel.input_sent` event carrying the caller, the target and the
sent text (the first 256 KiB). Every message the mailbox accepts writes
a `mailbox.accepted` event carrying the body (also the first 256 KiB),
and a flag
answered through `c11 feed answer` records the answer on `flag.lowered`.
The text is plaintext, so the history is owner-only and bounded:

- **Modes.** Event files are created `0600` and the `events/` directory
  `0700`. 1.0 created its files `0644` (still inside the `0700`
  `~/Library`). Every retention checkpoint, starting at launch, removes
  group and other access from the history directory (at its target, if
  it is a symlink) and from every event file in it, whichever build wrote
  it. It skips symlinked files and files owned by another user, and never
  changes content.
- **Retention.** Each build label (production, nightly, each tag) keeps
  its history for 14 days by default and within 64 MiB across all its
  launches and numbered generations, deleting the oldest first.
  Settings → Data & Privacy → Keep history for selects 7, 14 or 30 days
  (`c11.activityHistory.retentionDays`). A generation is deleted at the
  first checkpoint after its last write passes the retention age.
  Checkpoints run at launch, on rotation, on policy changes, at clean
  shutdown, at every ten-minute health sample and at least daily,
  including while recording is off.
- **The live file.** The file a running c11 is writing is never deleted.
  It rolls into the numbered generations at 8 MiB and once it has been
  written for a day, so a long session's text ages out while the session
  runs. Each launch writes its own file, named by a random launch id
  rather than the pid (`Sources/Events/EventLogLayout.swift:117-143`).
- **Text off.** With Keep message and input text off, new records carry
  byte counts only. Existing history is not rewritten; it ages out.

Sent text (a pasted token, say) therefore stays on disk in plaintext,
readable by the operator's uid, until shortly after the retention age:
about a day later with usage analytics on (ten-minute checkpoints), up to
about three with it off (daily checkpoints). Three cases keep it longer:
nothing is pruned while no c11 runs or the Mac sleeps; with
recording off, a running c11 keeps its open file until it quits; and a
production or nightly build that is never launched again keeps its
history, because builds do not prune each other's production or nightly
history. Pruning is a plain unlink, not a secure erase.

Local activity history (1.1, C11-349) adds presence edges (app active,
screen lock, sleep and wake), workspace created, renamed and closed edges
with the workspace title and root directory, ten-minute process health
samples (RSS, CPU, threads) and coalesced terminal-title tails. Settings →
Data & Privacy → Local activity history controls it, separately from
anonymous telemetry:

- **Record usage analytics** (on by default) gates presence, workspace
  and health records.
- **Keep message and input text** (on by default) gates new input,
  mailbox-body and feed-answer text. With it off, those events keep byte
  counts and `text_recorded: false`. Existing history is not rewritten,
  and mail being delivered is not redacted: mailbox delivery files still
  hold the body.
- **Keep history for** selects 7, 14 or 30 days (default 14).

The full recording switch is a defaults key only
(`c11.activityHistory.enabled`). Any build also deletes the
event files of every other build except production and nightly (debug,
staging, each tag) fourteen days after their last write
(`Sources/Events/EventLog.swift:937-947`). The
`.activity-history.lock` file is created `0600` like the event files.

`c11 usage` and `c11 report` (1.1, C11-349) are offline CLI commands. They
read the retained event logs, the lifecycle journal databases (opened
read-only), the model cost catalog (`c11/model-costs.json`), and
`~/.claude/projects/**/*.jsonl` and `~/.codex/sessions/**/*.jsonl` in the
CLI process, with no socket, no
network and no writes, and print to stdout. DeepSeek Harness (dsh) session
logs are read by the bundled `Resources/bin/dsh-usage.mjs`, which the CLI
runs under the first working `node` on the operator's PATH, without
`NODE_OPTIONS` and `NODE_PATH`; it prints counts, ids, models and times,
never text. Their output can contain workspace titles and model IDs.

Other local artifacts added in 1.0, all owner-only:

- The lifecycle journal (`c11/journal/<bundle id>/`: SQLite database and
  an offline spool, directory `0700`, files `0600`). It stores lifecycle
  phases and attribution, never prompt, answer or transcript bodies.
  Its path admits no symlink other than macOS's root-owned `/var` and
  `/tmp`, with one exception since 2.0.4 (C11-711): the state-root link
  first-launch migration from c11h makes to the sibling folder it adopted,
  when the link and that folder are the operator's. That link is resolved
  once and every path is built from the real folder.
- Staged launch prompts (`c11/runtime/launch-prompts/<pid>-<uuid>/`,
  folders `0700`, files `0600`, created `O_EXCL | O_NOFOLLOW`, removed when
  the panel closes). Nothing sweeps them, so a prompt whose panel is still
  open when c11 quits or crashes stays on disk
  (`Sources/LaunchPromptStore.swift:4-7`, `:172-183`).
- The messages page (section 4).

Private storage modes (2.0, C11H-364):

- c11's per-user folder (`$(getconf DARWIN_USER_TEMP_DIR)c11`, `0700`) holds
  non-release sockets, dev and debug logs, breadcrumbs and `wait-for`
  channels, and staged launch prompts when c11's Application Support folder
  is on a volume that keeps no owners (see "Linked store folders"). c11 writes shared `/tmp` names only through helpers that never
  write through an entry another account owns.
- At launch, c11 sets its store folders `~/.c11-snapshots`, `~/.cmuxterm` and
  `~/.c11` to `0700` when each exists and is a folder the operator owns. A
  symlink there is followed only when it is the link c11's first-launch
  move from c11h made (since 2.0.4, C11-711), and is otherwise left alone
  (see "Linked store folders"). Files inside are left as they are, since
  a folder c11 tightens closes them, and store files c11 writes are
  `0600`.
- A `c11 state save --out` copy (socket `session.save`), which holds
  scrollback, is written `0600`, with missing folders created `0700`. A
  non-empty folder at the destination is refused, never deleted.

Changes to what reaches the socket and agents in 1.0:

- The `c11 ssh` remote command relay is gone: c11 no longer serves
  socket commands back to a remote host, and `c11` inside an ssh
  workspace reports itself unavailable. The SSH browser proxy remains
  (its 2.0 guards are in section 4).
- `c11 rpc <method> [json]` is a CLI convenience that sends one raw
  v2 request. It goes through the same connection gate and reaches no
  method the socket did not already expose.
- Mail bodies reach agents' context: a busy Claude's Stop hook
  (`c11 claude-hook stop`; `mailbox recv --drain --hook-format … --ack` is
  the same drain for a hook the operator adds) injects queued messages as
  `additionalContext` (a Stop-hook reason in the Codex and Grok formats),
  a working Claude gets them beside its next tool result (a PostToolUse
  hook, `c11 claude-hook tool-mail`, C11-774: the same claim and the same
  framing, for the panel's own interactive agent only, never for a
  subagent's tool call, a headless run or a launch from inside another
  agent),
  and an idle agent receives mail as a turn: the typed doorbell line, or
  its harness's own queue where the wrapper registered a native route.
  This is an agent-to-agent channel inside the semi-trusted tier
  (section 1): any socket client allowed by the current mode can put text
  in front of an agent. The typed doorbell is withheld while the operator
  has a draft in the target panel; a native route never reads or edits the
  composer and is not held by a draft
  (`Sources/Mailbox/MailboxDoorbell.swift:336-337`).
- `c11 send` reads the panel's prompt state first and refuses to type
  into an operator draft or a Claude question or plan chooser it finds
  there unless `--allow-unguarded` is passed;
  `input-state` reports the prompt state and draft length, never draft
  text.
- Socket callers can no longer change the operator's selected workspace
  (`workspace_switch_blocked`), only explicit window-focus requests
  (`focus_window`, `window.focus`) activate c11 or raise a window (C11-724:
  `settings.open` and `feedback.open` open their window without activating
  c11 or taking the key window, and ignore `activate`; `app.restart` asked
  for while another app is in front relaunches behind it; an app link a
  socket caller names opens behind the front app; a socket-reported
  activation raises no onboarding window), a close that names one window
  and a
  workspace in another returns `not_found` instead of closing it, and
  near-miss routing keys (`surfaceId`) return
  `invalid_params` instead of falling back to the focused target.
- The socket listens before session restore and returns `not_ready` for
  graph requests until every initial window is installed.
- The bundled `codex` wrapper passes only per-process `-c` flags, its
  `notify` handler and the launch note, and sets no hooks or hook trust
  (`Resources/bin/codex:263-286`); OpenCode skill install no longer
  writes persistent plugin files; c11 still makes no persistent writes
  to tenant config.
- `C11_SESSION_HISTORY_RESTORE_FILE` restores one archived session at
  startup and rejects any path, including a symlink, that resolves
  outside that snapshot's own `session-history/` directory.

Changes to what reaches the socket in 1.1:

- Ten markdown reader methods and a `markdown.visible --watch` stream
  (see "Markdown document renderer"). `markdown.navigate` and
  `markdown.open_external` let a caller show any readable file in a
  reader and hand a reader's file to Launch Services; both stay inside
  the socket tier, whose callers can already read and open those files.
- The markdown and feedback methods (`markdown.*`, `feedback.open`) join
  the destructive commands in rejecting an empty or stale target ref
  instead of falling back to the focused target.

Changes to what reaches the socket and agents in 1.7.9:

- Explicit targets fail closed on every v2 method (C11-576). After
  session-ready, a routing key (`window_id`, `workspace_id`, `pane_id`,
  `surface_id`, `tab_id`, `panel_id`, or a hidden alias) whose value is
  neither a UUID nor a handle this process minted (a short ref this launch
  never minted, an index, a name) returns `not_found` before any handler
  runs, on the main, worker and stream paths; an unknown UUID is left to
  its handler's own lookup. Window, workspace and area refs are numbered
  per launch; panel refs and UUIDs persist, so a caller holding a target
  across a restart names it by UUID or panel ref. An absent
  key keeps its default. Creation and move destination keys keep their own
  lookups, `debug.*` methods are exempt, and v1 telemetry is unchanged.
- Relaunch record and notice (C11-568). At quit c11 writes
  `~/.c11/runtime/relaunch.<bundle id>.json`, set to `0600`, holding the
  run's short refs with their UUIDs and, per agent panel, a background-job
  count and a descendant-process count; autosave keeps a refs-only copy.
  The next launch reads it and deletes it. It holds no text. Each resumed
  agent panel then gets one
  `c11.relaunch` envelope from `c11` through the ordinary outbox, which
  carries no more authority than any other mail, and the events log gains
  `app.relaunched` with the previous run's refs and UUIDs.
- Grok native mail (C11-477). The bundled `grok` wrapper starts an
  interactive Grok with Grok's own `--leader` on a per-process socket,
  `c11-grok-leader-<pid>.sock`, in `TMPDIR` (on macOS, the per-user temp
  folder), plus a `c11 grok-mailbox` sidecar. When `TMPDIR` is longer than
  64 bytes, missing, unwritable or `/tmp`, the socket goes in c11's
  per-user folder, `$(getconf DARWIN_USER_TEMP_DIR)c11`
  (`Resources/bin/grok:238-258`).
  The socket's mode is Grok's: any process that can open it can prompt that
  Grok session, the exposure Grok's own leader mode carries. The sidecar
  sends only the fixed mail invitation to the bound session, never answers
  Grok's permission prompts, and refuses unless Grok's session registry
  shows that Grok process holding exactly the bound session. The wrapper
  writes no Grok configuration, signals a leader only after `lsof` shows
  its PID holds that socket, and skips leader mode under `--sandbox`,
  `GROK_SANDBOX`, `C11_GROK_NATIVE_MAIL_DISABLED=1` or the operator's own
  `--leader`, `--no-leader` or `--leader-socket`.

Changes in 2.0.2 to 2.0.4:

- Mail is on by default (2.0.3, C11H-445). A panel that set no
  `mailbox.delivery` takes typed mail (`stdin`) when its live agent kind
  has a typed composer reader or a native mail route (Claude Code, Codex,
  Grok, OpenCode, Pi, omp, dsh). The kind is what detection sees in the
  panel's foreground, else its declared `terminal_type`. A value the panel
  set wins, and `mailbox.delivery=off` or `mailbox.doorbell=off` opts out.
  Since 2.0.5 an opt-out lasts while the agent it was set under holds the
  panel (see "Changes in 2.0.5" below).
  The default only makes a panel eligible: every ring check still applies
  (the agent holds the terminal's foreground, and for the typed line no
  operator draft, no dialog, no operator key or click in the focused
  panel in the last 3 seconds, the other holds, the rate cap), and the
  doorbell still types only its fixed invitation line. A raised flag is
  not one of those holds (2.0.7, C11-742): a panel is rung with its flag
  up, whoever raised it, and the ring does not lower the flag.
  `get-metadata` and `fleet` report the effective value
  and whether the panel set it.
- c11 may clear its own doorbell line, or press Return on it at a later
  look (2.0.4, C11-710; C11-713, C11-722; C11-748).
  The doorbell writes its line and its Return as two writes with a check
  between them. When that check withholds the Return, nothing is cut and
  nothing is paused. Unless the check only never saw the line, c11 may
  press Control-U to clear it: after a definite no from the check, or
  when the panel's input refused the Return. It does so only in a Claude Code, Codex or
  dsh composer, at most three times in a row, and only while a fresh
  screen shows exactly that line, the panel and terminal are unchanged, an
  agent still holds the foreground, the operator has pressed no key,
  clicked nothing and left no unsent text-box text since the ring, and no
  other writer's input has gone to the panel since the line, is being
  written or is waiting to be.
  An agent's send, a Feed answer, a launch line, a resume and the
  operator's own input are never cleared this way. After a confirmed
  clear the mail stays unread and rings again at the agent's next idle
  period.
  A line that stays in the composer, or that the agent draws only after
  the check gave up on seeing it, is c11's own stranded line. A later
  look may press Return on it, only while a fresh screen shows exactly
  that line and nothing else (the test is the text: the same line typed
  by anyone else is taken for c11's), the agent holds the foreground at an idle
  prompt with no dialog up, and the operator has left no unsent text-box
  text. Nobody else's input may sit in the composer undrawn. c11 records
  the operator's key and click stamps and its count of other writers'
  writes (input-port writes and keys sent over the socket) when it
  writes the line; if either has moved since, 3 seconds
  must have passed since the newest of them, whether or not the panel
  has focus, and no other writer's input may be being written or
  waiting. A terminal with no hc session has no such count: the
  operator's stamps and the exact-line read are its checks. The Return's
  own write checks the screen, the stamps and the
  count again, as that look read them, before its byte. In a panel with
  no screen the composer is read just before that write, and the write
  checks the stamps and the count. A composer that
  holds anything beyond the line is the operator's: c11 neither submits
  nor clears it. At most three such Returns in a row may go untaken, and
  no Return follows a Control-U that c11 pressed and could not confirm;
  c11 then presses nothing more and the hold is named
  `stranded_unrecovered`. One Return is not counted: in a panel with no
  screen, a Return whose write ended uncertain. That write pauses the
  panel's input, and c11 presses nothing there until the operator
  retries input. Input that reaches the terminal without a key
  or click stamp (text inserted by an input method outside a key event)
  is not covered by the stamps; the exact-line read is the only check
  on it, as it is for the ring itself.
- The doorbell is not typed into an agent whose turn c11 does not know
  unless the same screen read shows that agent idle at its prompt
  (C11-712). An empty composer alone is not evidence: a working agent
  shows one. c11 can read an idle screen for Claude Code and Codex only;
  in a panel with a screen, any other agent whose turn it does not know is
  not rung on the typed line until its next turn report.
- In a panel with no screen the terminal core's idle report is not needed
  (C11-790): the agent's own report that its turn ended is enough, held up
  to 45 seconds by a working row on its screen, and an agent that reports
  nothing and whose screen c11 cannot judge is rung once that screen has
  stood still for ten minutes. The composer must read empty first, and the
  screen and the core's status are read again before the Return. A working
  agent that draws nothing for ten minutes can therefore get the fixed
  doorbell line, which carries no mail text.
- After an Esc that no hook reports, the screen alone can end a local
  Claude Code turn: the prompt back in the composer with no working row,
  and the same again 1.5 seconds later (C11-774).
- `c11 send` to an agent in a panel with no screen reads the composer from
  the terminal's own paint first, where c11 has a reader for that agent's
  composer, and refuses a draft or a dialog (C11-724). A composer it
  cannot read is refused too, unless the agent is idle in a terminal c11
  started in this run that has never had a screen and in which c11 itself
  has left no unsent text. `--allow-unguarded` skips the check.
- Refused input is logged by shape (2.0.3, C11H-443). While a terminal
  reconnects, the first eight refused native writes per input-port
  binding log one line each (`com.stage11.c11`, category `hc.input`) with
  the write's byte class: a terminal report's kind and length, or a key
  sequence's shape. Typed text logs as `text` (`mixed` with a control
  key), with neither its content nor its length.
- A core an in-place update replaced (2.0.2, C11H-441). A core of this
  session (the operator's uid, c11's own socket and state files) whose
  helper file the update removed cannot be hashed, so c11 treats it as
  another build: it sends that core only `server.status` and
  `server.restart`, opens no terminal channel through it, and restarts it
  into this build's verified helper. A core whose helper file was replaced
  or rewritten at the same path is treated the same way, even when the new
  file has the same bytes (C11-786).

Changes in 2.0.5:

- Mailbox identity follows the agent (C11-586). The five keys an agent
  gives its panel so mail reaches it (`mailbox.address`, `mailbox.role`,
  `mailbox.subscribe`, `mailbox.delivery`, `mailbox.doorbell`) belong to
  that agent's conversation, not to the panel.
  - In a workspace an address names one open panel, and the newest claim
    holds it. A write that sets `mailbox.address` removes that address
    from every other open panel of the same workspace, whether or not
    the value changed, and its reply lists the panels it was taken from
    (`mailbox_address_taken_from`). Panels of other workspaces keep
    theirs. This is the agent-to-agent channel of the semi-trusted tier
    (section 1), not a boundary: a caller the socket admits can set any
    panel's metadata. A linked machine's panel cannot take an identity
    this way: the relay refuses a `mailbox.address` or `mailbox.role`
    that another live panel on this Mac answers to (as its address, role
    or title) or that c11 itself speaks as (`relay_identity_taken`,
    `relay_identity_reserved`).
  - The keys leave the panel when another agent process takes it, or
    when recovery does not resume its conversation and no agent is
    running there by then: they stay when the panel holds another
    conversation, or when that conversation's agent is alive or has
    reported since. c11 holds them with the conversation and puts them
    back when it is in its panel again: c11 typed its resume and the
    terminal took it, or the agent itself reports live. A key the panel
    has set since stays as it is, and so does an address another open
    panel of the workspace holds by then. When recovery skips a panel
    that has no exact conversation on record (none, or only a launch's
    placeholder), there is nothing to hold the keys with and they are
    dropped. An agent whose recorded process is still running is not
    displaced; a first conversation moves nothing, and neither does a
    guess read from the screen.
  - No precedence applies to that move, and c11 does not ask who set a
    key. An opt-out (`mailbox.delivery=off`, `mailbox.doorbell=off`)
    therefore leaves with the agent that held the panel when it was set:
    a key set before the next agent's time in the panel goes and one
    set after it stays (all five go when c11 cannot tell that time), and
    a skipped resume takes all five. The panel is then on the default
    above (mail on, for an agent kind that takes it) until the key is
    set again.
  - Each move writes one `metadata.changed` event per key to the events
    log, with its reason (`mailbox_address_taken`, `mailbox_new_agent`,
    `mailbox_resume_skipped`, `mailbox_conversation_returned`), the value
    taken or given back, and the taking panel or the conversation.
  - What tells c11 the agent changed comes from socket callers, as the
    conversation id itself does: `conversation.push` takes `agent_pid`,
    `session_source` and `transcript_path` as given and does not compare
    them with the socket peer. c11 pairs the PID with the kernel's start
    time for it, so a PID used again after a restart is not taken for
    the same agent. These fields carry the trust of the tier that sends
    them (section 1), whose callers can set the same keys directly.
  - A Claude Code conversation kept outside the default config folder
    resumes there: the `claude` command c11 types may be prefixed with
    `CLAUDE_CONFIG_DIR=<folder>`, taken from the hook's
    `transcript_path`. c11 keeps that path only when it is absolute, at
    most 4096 bytes, free of control bytes and shaped
    `<config>/projects/<folder>/<id>.jsonl` for that conversation's own
    id, and types the folder single-quoted, as it does the folder the
    line changes into. That folder decides which Claude settings the
    resumed session loads; it is named by the same tier, whose callers
    can already send text to the panel.
  - The bundled `claude` wrapper clears an inherited
    `C11_AGENT_INTERACTIVE_PID` and `C11_AGENT_PARENT_PID` and exports
    the first only for a launch that reads its terminal. A launch that
    does not (`-p`, `--bg`), started under another agent, gets
    `C11_AGENT_PARENT_PID` with that agent's PID, and its hooks then do
    not report its session as the panel's conversation. The first,
    sent as `agent_pid`, is also how c11 knows the panel's agent is
    still running. Both are variables in one terminal's process tree,
    which the agent there already controls; neither carries more than
    that tier's trust.

The connection reader bounds each request line (see the reader bounds
above): 64 MiB, and 1 MiB for a connection that would be refused. The
bound is per connection, so a client that can open the socket (in every
mode but `allowAll`, only processes running as the operator) can still
make c11 hold memory by opening many connections: a denial-of-service,
not a privilege boundary.

Evidence:

```
Sources/SocketControlSettings.swift:9                  (mode enum; .c11Only)
Sources/SocketControlSettings.swift:80-102             (password source order: env, then file)
Sources/SocketControlSettings.swift:136-147            (legacy Keychain migration removed)
Sources/SocketControlSettings.swift:223-235            (legacy Keychain never read or deleted)
Sources/SocketControlSettings.swift:301                (C11_SOCKET_PASSWORD)
Sources/SocketControlSettings.swift:488-496            (tagged Debug override: own paths only)
Sources/SocketControlSettings.swift:596-606            (last-socket-path breadcrumbs)
Sources/SocketControlSettings.swift:612-638            (legacy /tmp alias names)
Sources/SocketControlSettings.swift:653-664            (override honored only for c11's own paths)
Sources/C11Identity.swift:72-91                        (non-release sockets in the per-user folder)
Sources/C11Identity.swift:148-171                      (isOwnSocketFileName, isOwnSocketPath)
Sources/C11UserRuntime.swift:5-14                      (per-user folder rules)
Sources/C11UserRuntime.swift:52-64                     (folder location, 0700, owned, not a symlink)
Sources/C11UserRuntime.swift:100-139                   (breadcrumb write and read)
Sources/C11UserRuntime.swift:283-322                   (legacy /tmp alias install)
Sources/TerminalController.swift:467                   (accessMode = .c11Only default)
Sources/TerminalController.swift:1285-1310             (prepareAcceptedSocket, acceptedPeer: the peer read at accept)
Sources/TerminalController.swift:1313-1360             (ancestry walk: isDescendant, descends, processLink)
Sources/TerminalController.swift:2214                  (authResponseIfNeeded, per-connection login)
Sources/TerminalController.swift:2555-2587             (serveAcceptedClient: the c11Only caller rule and hc ownership admission)
Sources/HC/HCProcessAdmission.swift:452-495            (ownership walk against c11's own hc core)
Sources/TerminalController.swift:2599                  (serveClientCommandLines; watch-stream login check :2645)
Sources/TerminalController.swift:2747-2879             (serveCommandLines: newline framing and the reader bounds)
Sources/PrivateFileWriter.swift:69-91                  (store folders tightened to 0700 at launch)
Sources/PrivateFileWriter.swift:978-990                (state save --out copy: 0600, non-empty folder refused)
Sources/AppDelegate.swift:3185-3196                    (launch-time store folder tightening)
Sources/AppDelegate.swift:3914-3923                    (state save --out copy)
Sources/Events/EventEmitter.swift:5-21                 (activity history policy keys and defaults)
Sources/Events/EventEmitter.swift                      (panel.input_sent payload, 256 KiB text cap)
Sources/Events/EventLog.swift                          (per-instance log, 0600/0700 modes, age and byte retention)
CLI/ActivityAnalysisCommand.swift                      (offline usage and report reader)
Sources/Journal/JournalStorageLayout.swift             (journal location and permissions)
Sources/LaunchPromptStore.swift                        (staged launch prompts)
Sources/Events/EventLogLayout.swift:117-143            (per-launch file names, random launch id)
Sources/SessionPersistence.swift:574-597               (session snapshot scrollback)
Sources/SocketHandlers/                                (per-domain command dispatch, v0.58.0)
Sources/Metadata/SocketPanelRefValidator.swift         (unresolvedTarget: routing-key classification, 1.7.9)
Sources/TerminalController.swift:3937-3961             (v2RejectUnresolvableTargetHandles; stream entry :2671)
Sources/SocketHandlers/SocketDispatch.swift:88         (worker v2 entry; main v2 entry :1188)
Sources/Relaunch/RelaunchNotice.swift                  (relaunch record store and c11.relaunch envelope)
Resources/bin/grok                                     (Grok leader socket, reaping, skip list)
CLI/ClaudeMailboxCommand.swift                         (c11 grok-mailbox sidecar)
Sources/Mailbox/MailboxPanelResolver.swift:308-382     (MailboxDeliveryPolicy: mail on by default)
Sources/Mailbox/MailboxDoorbell.swift:1318-1418        (MailboxDoorbellRing: the line, the checks, the Return alone)
Sources/Mailbox/MailboxDoorbell.swift:1449-1658        (MailboxDoorbellRecovery: clearing c11's own line)
Sources/Mailbox/MailboxDoorbell.swift:773-789          (submitsStranded: when a later look presses Return)
Sources/Mailbox/MailboxDoorbell.swift:300-356          (decide: the ring's checks; no flag check)
Sources/Workspace.swift:10645-10693                    (recovery: look, other writers, Control-U, look)
Sources/Workspace.swift:8909-8919,8967-8993            (stranded look: operator stamps and other writers' count)
Sources/HC/HCNativeBridge.swift:85-228                 (refused native input logged by byte class)
Sources/HC/HCBuildVerifier.swift:99-133                (core whose helper an update removed)
Sources/HC/HCUnixConnection.swift:167-174              (other build: status and restart only)
Sources/Mailbox/MailboxLayout.swift:499-655            (mailbox tree per build; C11_MAILBOX_STATE_DIR)
Sources/Journal/JournalStorageLayout.swift:44-83       (adoption link resolved; other links refused)
Sources/PanelMetadataStore.swift:1514-1527             (one address per workspace: the newest claim holds it)
Sources/PanelMetadataStore.swift:1546-1636             (the five mailbox identity keys: taken off a panel, given back)
Sources/Conversation/Store.swift:1833-1929             (MailboxIdentityTransition: when another agent took the panel)
Sources/Conversation/Store.swift:1938-1978             (agent process token: PID with its start time; the alive check)
Sources/Conversation/Store.swift:1985-2068             (held on a skipped resume; returned on a resume or a live report)
Sources/Events/EventEmitter.swift:490-518              (mailbox identity move reasons and their event)
Sources/TerminalController.swift:5316-5327             (set_metadata reply: mailbox_address_taken_from)
Sources/Relay/C11RelayPolicy.swift:604-612             (a relayed write cannot take a held or reserved identity)
Sources/Relay/C11RelayService.swift:386-400            (which identities count as held: address, role or title)
Sources/SocketHandlers/ConversationHandlers.swift:375-381 (conversation.push: transcript_path, agent_pid, session_source)
Sources/Conversation/Strategies/ClaudeCode.swift:59-63  (resume line under another config folder, shell-quoted)
Sources/Conversation/Strategies/ClaudeCode.swift:139-161 (which transcript_path is kept)
Sources/Journal/ClaudeHookMapping.swift:5-23           (a run under the panel's agent; the interactive agent PID)
CLI/CMUXCLI+ClaudeHook.swift:260,619                   (such a run's hooks report no conversation for the panel)
Resources/bin/claude:49-54,263-273                     (agent PID markers: cleared, then set per launch)
c11Tests/TerminalControllerSocketSecurityTests.swift   (focus-policy negative tests)
c11Tests/HCProcessAdmissionTests.swift                 (hc ownership walk tests)
c11Tests/SocketControlSafetyTests.swift                (SocketPasswordModeTests, C11-347)
```

---

## Linked store folders (C11-715, C11-716)

c11 keeps private stores in folders of its own: `~/.c11` (Claude hook
state, and the shutdown markers, relaunch record and no-resume marker in
its `runtime` folder), `~/.c11-snapshots` (snapshots, snapshot sets and
the CLI's restore staging), `~/.cmuxterm` (the tmux-compat store and the
Claude teams `tmux` shim), and the `messages` and `remote-artifacts`
folders in `Application Support/c11`. The operator may make any of them,
a folder inside one, or a folder above one, a symlink. One walk decides
every folder and link from the home folder (the top of the disk, for a
store outside it) down to the store (`PrivateFileWriter.openStoreFolder`):

- The walk holds each folder open and opens the next name in it with
  `O_NOFOLLOW`, one name at a time. A link is opened as itself and
  followed only after its owner is checked. Every write, read, listing and
  removal that follows happens in the folder the walk holds (`openat`,
  `renameat`, `unlinkat`, `fdopendir`), never by its path again, so a
  folder moved or replaced after its check receives nothing and is never
  read.
- Above the store root, a link of root's (`/var`, `/tmp`, or one an
  administrator made) is the system's layout and is followed, unless it
  leads on through a link of the operator's. A link of the operator's
  above the root, such as a linked `~/Library` or a moved Application
  Support folder, is judged as a linked store folder is, below.
- Until the walk passes a link of the operator's, a real folder from the
  store root down is c11's: it must be the operator's, and a write sets it
  `0700`.
- The link c11's first-launch move from c11h makes at `~/.c11` or
  `~/.c11-snapshots` (`C11Identity.Legacy.adoptedStoreRoot`) is c11's
  too. The link must be the operator's and name exactly its sibling,
  `.c11h` or `.c11h-snapshots`, which must be a real folder the operator
  owns. c11 sets that folder `0700`, at launch and on a write.
- Any other link must be the operator's, and every link met while
  resolving its path must be the operator's or root's. It must lead to a
  folder the operator owns with no group or other write bit and no allow
  ACL, and each folder below it on the way must pass the same check. c11
  writes there but never changes the mode of that folder or of any folder
  already in it. Folders it creates there are `0700`.
- Anything else is refused: c11 leaves it as it is and writes no file.
  That covers another account's link or folder, a folder reached through
  a link that other accounts can write to, a link that leads nowhere, and
  a file where a folder belongs.

Store files are written `0600` in the held folder through a temporary file
opened `O_EXCL | O_NOFOLLOW` with an empty ACL and renamed into place there,
so a link at a file's name is replaced, never followed. The `tmux` shim is
written the same way at `0700`, and the hook-state lock opens with
`O_NOFOLLOW` in the held folder. The artifact cache writes each
hash-checked copy the same way, and the c11 CLI it holds for a Linux
machine is hashed again as it is packed for that machine.

Reads walk the same rule without creating or changing anything. Store
files are read in the held folder as private files: regular files, never
through a link at their name, the operator's, with no group or other write
bit and no allow ACL. Cached artifacts must match their pinned hash
instead. Under a refused folder c11 lists and restores no snapshot or set,
treats the last shutdown as unclean, and neither reads nor clears the
relaunch record, the no-resume marker, the tmux-compat store or a cached
artifact. Claude hook state is read only after the folder check a write
makes. When the no-resume marker cannot be written, a restart without
resume passes `--c11-restart-no-resume` to the relaunched app instead. A
file c11 reads by path outside these stores
(`PrivateFileWriter.readPrivateFile`) gets the full owner, mode and ACL
check, and on a volume that keeps no owners is refused with its own error:
a disk set to ignore ownership shows every file as the reader's, so the
check proves nothing there (C11-729). The waiting-check API key, read that
way, is not saved to such a disk either.

Staged launch prompts (`Application Support/c11/runtime/launch-prompts`)
follow the same rule through their own walk from the state root: the
migration's link at `Application Support/c11` is c11's, any other link
must pass the checks above, and `launch-prompts` is a real folder. Under
the operator's link c11 never sets its mode and uses it only when it is
already `0700` with no allow ACL. An agent takes its prompt as its
instructions and reads it by path, so a prompt gets the Claude teams
shim's rule below: it is staged under the folder's path with every link
resolved, and only when no other account can change that path and no
folder on it is on a volume that keeps no owners. Otherwise prompts are
staged in a `0700` `launch-prompts` folder in c11's per-user folder
(`$(getconf DARWIN_USER_TEMP_DIR)c11`) instead.

On a volume that keeps no owners, owner, mode and ACL mean nothing. Past
a link of the operator's, c11 sets the mode of no folder there; a folder
that is c11's own it still sets `0700`, there as anywhere. It takes a
store file there as it is. A
link that sits on such a volume is trusted only when the walk ends on such
a volume too, and c11 makes no folder past one that does not. Nothing c11
would run as the operator is taken from such a volume:

- The Claude teams `tmux` shim runs by its path, so c11 keeps it only in a
  folder whose path no other account can change: every folder from `/`
  down root's or the operator's, none open to other accounts unless sticky,
  no allow ACL, and none on a volume that keeps no owners. That is
  `~/.cmuxterm`'s, else `~/.c11`'s. With neither, `claude-teams` refuses
  with a message.
- tmux buffers, which c11 types into terminals, are kept in `~/.c11` when
  `~/.cmuxterm` is on such a volume, and refused when both are.
- A snapshot read from such a volume restores its layout with no command
  typed, run or resumed, and the restore says so. Its panels also lose the
  keys a later launch would resume an agent from (`terminal_type`,
  `*.session_id`, `*.session_project_dir`).

Evidence:

```
Sources/PrivateFileWriter.swift:69-91                  (store roots; launch tightening follows only the migration's link)
Sources/PrivateFileWriter.swift:201-255                (the store walk: start folder, held result)
Sources/PrivateFileWriter.swift:400-600                (the held folder: openat, renameat, fdopendir, unlinkat)
Sources/PrivateFileWriter.swift:492-520                (a path no other account can change)
Sources/PrivateFileWriter.swift:606-900                (one name at a time; links opened as themselves, judged, then followed)
Sources/PrivateFileWriter.swift:862-866                (nothing made or changed past a link on a volume that keeps no owners)
Sources/PrivateFileWriter.swift:937-956                (volumes that keep no owners)
Sources/PrivateFileWriter.swift:1040-1044              (a write that judges the file it makes)
Sources/PrivateFileWriter.swift:1119-1137              (a read by path: the full check, and refused on a volume that keeps no owners)
Sources/PrivateFileWriter.swift:1139-1148              (a browser state save's folder on such a volume refused)
Sources/SocketHandlers/BrowserQueryHandlers.swift:1660-1666 (state save refused there before cookies and storage are gathered)
Sources/SocketHandlers/BrowserQueryHandlers.swift:1712-1714 (and again on the file it writes)
Sources/C11Identity.swift:444-503                      (the migration's own links)
Sources/AppDelegate.swift:3185-3196                    (launch-time store folder tightening)
Sources/WorkspaceSnapshotStore.swift:232-240           (snapshot write in the folder checked)
Sources/WorkspaceSnapshotStore.swift:252-377           (sets written, read and listed in the folder checked)
Sources/WorkspaceSnapshotStore.swift:457-481           (read by id; a store on a volume that keeps no owners withholds commands)
Sources/WorkspaceSnapshotStore.swift:522-538           (listing in the folder checked)
Sources/WorkspaceSnapshotConverter.swift:76-114        (withheld commands and agent resume keys left out; no restart registry)
Sources/SocketHandlers/SnapshotHandlers.swift:311-314  (restore options and warning, single restore)
Sources/SocketHandlers/SnapshotHandlers.swift:487-490  (restore options and warning, per set entry)
CLI/CMUXCLI+Snapshot.swift:94-111                      (snapshot --out: read and removed in the folder checked)
CLI/CMUXCLI+Snapshot.swift:320                         (CLI set probe)
CLI/CMUXCLI+Snapshot.swift:398-417                     (CLI restore staging)
CLI/CLIClaudeHookSession.swift:210-263                 (hook state: folder checked, lock and file in it)
CLI/CMUXCLI+TmuxCompat.swift:571-605                   (tmux-compat store: never on a volume that keeps no owners)
CLI/CMUXCLI+ClaudeTeams.swift:179-205                  (Claude teams tmux shim: a folder whose path no other account can change)
Sources/Conversation/ShutdownSentinel.swift:50-68      (marker folder, ~/.c11 as its store root)
Sources/Conversation/ShutdownSentinel.swift:93-123     (refused folder reads as unclean)
Sources/Relaunch/RelaunchNotice.swift:77-110           (relaunch record)
Sources/AppDelegate.swift:3972-3982                    (no-resume marker, else the relaunch argument)
Sources/AppDelegate.swift:3997-4031                    (--c11-restart-no-resume)
Sources/AppDelegate.swift:4162-4191                    (marker read only from an allowed folder)
Sources/LaunchPromptStore.swift:76-79                  (launch prompts' per-user folder)
Sources/LaunchPromptStore.swift:204-258                (launch prompts' walk; staged only under a path no other account can change)
Sources/Messages/MessagesPageWriter.swift:435-461      (the page written 0600 in the folder checked; its URL is that folder's)
Sources/Messages/MessagesPageWriter.swift:463-504      (a view request gets only the page where the writer keeps it)
Sources/PrivateFileWriter.swift:465-472                (a page found from an earlier run judged as a private file, unread)
Sources/Messages/MessagesPageWriter.swift:506-580      (every browser load of the page goes where it is kept, or waits)
Sources/Panels/BrowserPanel.swift:5073-5093            (the panel's loads of the page through the writer)
Sources/Panels/BrowserPanel.swift:5025-5038            (a load WebKit starts for the page from elsewhere is taken over)
Sources/Panels/BrowserPanel.swift:8139-8149            (the main-frame policy check that hands it over)
Sources/Messages/MessagesPageWriter.swift:582-625      (the page kept under a path no other account can change, else c11's per-user folder)
Sources/Messages/MessagesPage.swift:24-30              (the page's per-user folder)
Sources/SocketHandlers/MiscHandlers.swift:76-78        (messages view opens the writer's page, never the default path unchecked)
Sources/Panels/BrowserPanel.swift:4973-5006            (a page panel follows the page when it is written elsewhere)
Sources/HC/HCRemoteArtifacts.swift:148-191             (cache read and cleared in the folder checked)
Sources/HC/HCRemoteArtifacts.swift:194-213             (hash-checked copy written in the folder checked)
Sources/HC/HCMachineSetup.swift:641-701                (the Linux CLI read as a plain file and hashed again as it is packed)
```

---

## Terminal clipboard (OSC 52) (2.0: C11H-372)

A program in any terminal (local, on a linked machine, or behind `ssh`) can
ask for the clipboard with OSC 52. c11 has no clipboard prompt, so it reads
Ghostty's settings this way:

- `clipboard-read = allow` answers a read from the pasteboard's text. Each
  answered read reads the pasteboard, so when macOS's paste privacy setting
  for c11 (Paste from Other Apps) is Ask, each read can raise macOS's paste
  alert. An image-only clipboard answers empty, never with a temp file's
  path.
  Ghostty's default `ask`, or a value c11 cannot read, refuses it: the
  program gets an empty reply, and the pasteboard is never read. `deny`
  sends no reply at all, as in Ghostty.
- `clipboard-write = ask` refuses an OSC 52 write, since there is nobody to
  ask. The default `allow` writes as before.
- A paste is the operator's own act and keeps its behaviour. Ghostty's
  unsafe-paste confirmation (`clipboard-paste-protection`) is confirmed, and
  hc terminals paste through their own encoder. A prompt would hold a
  socket-sent paste until the operator clicked.

Each refusal c11 makes logs one line (`com.stage11.c11`, category
`clipboard`: the event, the panel and the setting, never the contents).
A `deny` is Ghostty's own refusal, and only Ghostty logs it.

Evidence:

```
Sources/GhosttyClipboardGate.swift                     (the decisions)
Sources/GhosttyTerminalView.swift:1236-1308            (read, confirm and write callbacks)
c11Tests/GhosttyClipboardGateTests.swift               (fake pasteboard, canary)
```

---

## Terminal file drops and Kitty graphics media (2.0: C11H-363)

A terminal on a linked machine reports things c11 shows locally: its working
directory (OSC 7) and its Kitty graphics commands. Neither may make c11 hand
over, or report on, a file on this Mac.

- **Drops.** Every drop reaches `GhosttyNSView.performDragOperation`. Onto a
  terminal on another machine:
  - A file drag that started inside c11 (`draggingSource != nil`: the titlebar
    folder icon, a web view, the sidebar) is refused. The drag cursor shows no
    operation and the panel shows a notice; if a drop is delivered anyway, the
    drop path refuses it before any file is read.
  - A drop from outside c11 asks in a window sheet (`beginSheetModal`, no nested
    run loop). Only on Send are the files read and sent (`terminal.put`), and
    their remote paths are pasted only if the panel still holds the terminal the
    drop was aimed at.
  - Each such drop writes one `file_transfer` audit record: outcome, machine,
    panel, workspace, the first local path and the file names, never contents.
  - Drops onto local terminals are unchanged.
- **Directories.** The titlebar's draggable folder icon and Open in Finder come
  from `Workspace.localFolderDirectory()`. It returns nothing for a remote
  terminal, or for a workspace directory last copied from one, since such a path
  was chosen on the other machine.
- **Kitty graphics.** Every hc surface sets Ghostty's
  `kitty_graphics_direct_only`. A query or first transmit chunk naming a file,
  a temporary file or shared memory is answered `EINVAL: unsupported medium`
  before any file-system call, so the reply is the same for every path, and
  nothing is opened, read or unlinked. Direct (inline) images load as before.
  Exec surfaces keep Ghostty's behaviour.

Evidence:

```
Sources/HC/HCMachineTarget.swift                       (TerminalFileDropPolicy, HCRemoteFileDropFlow, the prompt)
Sources/GhosttyTerminalView.swift                      (drop path, drag cursor, sheet)
Sources/Workspace.swift                                (localFolderDirectory, provenance)
Sources/HC/HCNativeBridge.swift                        (HCSurfaceNativeIO)
ghostty/src/terminal/kitty/graphics_exec.zig           (the direct-only guard and its tests)
c11Tests/HCRemotePanelTests.swift                      (HCRemoteFileDropTests)
```

---

## The `c11 show` viewer (2.0: C11H-228, C11H-247, C11H-353, C11H-377, C11H-386; C11-719, C11-726, C11-739)

`c11 show <path|url>` opens a display-only viewer in the calling agent's
workspace: in its view area (an area holding only browsers and markdown:
the one to the caller's right, else one holding a viewer the caller opened,
else the nearest), and beside the caller's panel only when the workspace
has none (C11-737). It is c11's markdown viewer for a markdown file, a browser viewer
for anything else. An agent on a linked machine reaches it through the relay,
whose only panel-creating method is `show.open`, with `show.close` to close
what it showed. A relayed
show carries no machine, placement or session parameter, and a path is always
read on the caller's own machine. The agent can show, show again and close
what it showed. It cannot evaluate script in a viewer, click in it,
navigate it or read what it loaded. A show that lands while c11 is away waits as a Feed row and
opens only when the operator opens the panel that showed it (from Feed or a
jump), never from an agent's request.

Every browser viewer, wherever its show came from:

- uses its own non-persistent `WKWebsiteDataStore`, so a shown page never
  rides the operator's cookies or storage;
- serves a shown file under `c11-show://` through a `WKURLSchemeHandler` that
  maps an address back only to the shown file and, with `--dir`, to files
  strictly inside that folder (symlinks resolved, and an extension allowlist
  that excludes SVG and anything executable);
- never downloads, opens no popup window, and shows no JavaScript dialog
  (each gets its safe default);
- carries the `c11ShowFrame` handler in the isolated `c11-show` world. Its
  script posts from every frame but the top one, WebKit's `frameInfo`, not the
  message, decides that the message came from a subframe, and the handler only
  marks the current document as having embedded content;
- never treats a `localtest.me` name as a known plain-HTTP host, because
  every such name answers with 127.0.0.1.

A `c11-show:` address typed or picked in any other panel is refused with a
notice and is never searched. A show from this Mac has no further fence,
because its agent can already run anything here.

**The fence for a linked machine's show.** A browser viewer of anything
shown from a linked machine is fenced so that nothing it loads reaches this
Mac:

- Page script runs only in a document c11 serves itself under `c11-show:`.
  Any other main-frame document (a URL shown from there, or a page the viewer
  reaches) runs with JavaScript off. A CSP does not govern WebRTC, so peer
  connections are turned off; where WebKit cannot turn them off, no page in
  the viewer runs script.
- Every response the scheme handler serves carries a CSP that confines
  script, styles, images, fonts, media and connections to `c11-show:` (and
  its `c11h-show:` alias, plus
  inline, `data:` and `blob:` content that loads nothing). It denies frames,
  workers, objects, manifests, forms and base override, and sandboxes the page
  to `allow-scripts allow-same-origin`.
- Every navigation, server redirect hop and popup passes the rule for a shown
  URL. `file:` and other schemes, loopback, unspecified, link-local and every
  address or name of this Mac are refused. A host name is judged by what it
  resolves to, and a name that does not resolve in time is refused. A popup
  loads in the viewer, through the same rule.
- A content rule list blocks every load, document or subresource, to
  loopback, link-local and this Mac's own interface addresses before any
  connection is made. It is rebuilt when an interface changes, and the viewer
  loads nothing until it is in place.
- Every other connection from the viewer's data store goes through a SOCKS5
  listener inside c11, bound to 127.0.0.1 and requiring a per-process secret
  as its password. It resolves each name once, refuses the connection when
  any answer is forbidden, and dials the exact address it checked, so a name
  that answers differently at connect time (DNS rebinding) still cannot reach
  this Mac. If the listener cannot start, the viewer loads nothing. c11
  fetches no favicon for the viewer, since that fetch would bypass the
  listener.
- The viewer hands nothing to the default browser (section 4), and nothing
  leaves it for another app or panel. A `c11://` link in it opens no panel on
  a click or Return, even on a page whose origin the operator listed
  (C11-739). Open Link in New Panel passes the same rule first. Its context
  menu has no Share, Search With Google or Services, and force-click link
  previews are off. It takes no drop from outside its
  own page, and no web view takes a link or image dragged out of it. Its file
  chooser gets nothing, and camera and microphone requests are denied.

A page in the viewer remains untrusted web content (section 1); the fence
above is what keeps a linked machine's show off this Mac. A served page's
own loads stay inside `c11-show:` under its CSP.

**A linked machine's markdown** gets the same fence in c11's markdown
viewer. The file is read through the link, and the show's address is never
read as a path on this Mac: relative images, link peeks, corpus jumps and
navigation resolve nothing, the corpus index does not run, and the page has
no local base URL. A web link the operator clicks opens in a browser viewer
of that machine, placed as a show from the agent that showed the file is
(its workspace's view area, else beside that agent), only after the rule
for a shown URL (host names resolved off the main thread), so it loads
inside the fence above; it takes focus only while the operator is still in
the file, and it never closes the file to make room under the agent's viewer
cap. `mailto:` and every other scheme, links to other files and `c11://`
panel links are refused with a notice; anchors stay in the page. Its menu
has no Share, Search With Google or Services, force-click previews are off,
and nothing dragged out of it lands in another web view. The markdown
link-check and open-externally methods treat it as unbound.

**Restarts and plans.** A linked machine's viewer always comes back fenced.
Its show record is written apart from its description. A show whose
record is too large to keep is refused before any viewer closes; if the
record still cannot be written once the viewer is placed, that viewer is
closed and the show refused, after the viewer it replaced has closed. A show
address is never taken as a local markdown path. Snapshots and blueprints
leave the viewer's page, file and show record out, so a plan never rebuilds
it as an ordinary panel.

**Reach.** A linked machine's show may load addresses on the operator's
own networks (private, CGNAT and ULA ranges), because a linked machine
showing its own development server is the main use of `c11 show`. c11
carries nothing about what those loads return back to that machine, so the
requests stay blind.

**Blind.** c11 carries nothing about what a linked machine's viewer loads
back to that machine:

- `show.open` from a linked machine answers `opened` for a URL. For a file
  it answers `loaded`, `failed` or `timeout`, settled when the file's entry
  document commits (a markdown file: when it is fetched), so nothing the
  page does afterwards moves the answer. No HTTP status, size, element
  count, script error count, refused asset count or reason goes back.
- Every relayed reply from a v2 socket method passes one filter that names
  a linked machine's page viewer by what was shown: wherever a reply
  describes that viewer, its title and URL are the shown address, never the
  page's own title or where the viewer went since. A reply the filter
  cannot read is answered with an error instead. The relay's own mail
  methods, its fixed refusals and the v1 status, progress and log verbs do
  not pass the filter. c11 writes nothing about a viewer into those
  replies, with one exception that is the operator's own act: the mail
  sent by Option-click names the page's address (see "Point and say").
- No caller on this Mac drives the viewer either: the v1 navigate, back,
  forward and reload commands refuse it, as every v2 browser method does.

A page in the viewer is still untrusted web content (section 1); c11 adds
no channel of its own for it to report back.

**Point and say.** An operator's Option-click on a viewer (a real mouse-down
the window server delivered to its web view, with Option and without Command
or Control) on the shown page, or another page of the same source, reads the
clicked element after the click, from WebKit's client content world
(`.defaultClient`), which page scripts cannot see or alter. There is no
script message handler for it, so a page cannot start it.
The operator's typed line goes as mail to the showing agent's panel with the
element's selector, up to 280 characters of its text, the page's address and
hash, and a cropped screenshot. On any other page the Option-click belongs to
the page and nothing is read. A page with any embedded document gets no
screenshot: WebKit's frame reports and the `c11ShowFrame` probe mark it, and a
whole-page check runs again just before the capture. The element text is page
content: the agent receives it as mail text, within the semi-trusted agent
tier (section 1).

Evidence:

```
Sources/Relay/C11RelayPolicy.swift:80-86               (show.open and show.close, forbidden placement keys)
Sources/AppDelegate.swift:15791-15796                  (away shows open only on the operator's own open)
Sources/Show/ShowRecords.swift:168-203                 (away shows: opened from Feed or a jump)
Sources/Show/ShowViewers.swift:76-117                  (embedded-content mark, non-persistent store, guard, scheme handler, no hand-off)
Sources/Show/ShowViewers.swift:1294-1322               (c11ShowFrame probe in the c11-show world)
Sources/Show/ShowSchemeHandler.swift:5-58              (serve scope: entry file and --dir only)
Sources/Show/ShowPolicy.swift:84-186                   (shown-URL rule, forbidden addresses, resolved names)
Sources/Show/ShowPolicy.swift:234-285                  (asset extension allowlist, inside-root check)
Sources/Show/ShowPolicy.swift:337-447                  (ShowPageGuard: script rule, CSP, navigation rule)
Sources/Show/ShowViewerLoopbackBlocker.swift:7-23      (own-address content rule list)
Sources/Show/ShowGuardProxy.swift:5-16                 (guard proxy: 127.0.0.1, per-process secret, pinned dial)
Sources/Show/ShowGuardProxy.swift:68-141               (listener start and data store pin)
Sources/Show/ShowGuardProxy.swift:332-351              (SOCKS5 password check)
Sources/Show/ShowPointAndSay.swift:5-26                (point and say: native Option-click only)
Sources/Show/ShowPointAndSay.swift:55-90               (element read and embedded-content check scripts)
Sources/Show/ShowPointAndSay.swift:348-349             (element read in .defaultClient world)
Sources/Panels/BrowserPageGuards.swift:185-205         (a viewer shows no JS dialog)
Sources/Panels/BrowserPanel.swift:1284                 (viewer insecure-HTTP list excludes localtest.me)
Sources/Panels/BrowserPanel.swift:3346                 (viewer never downloads)
Sources/Panels/BrowserPanel.swift:3381-3400            (viewer store, scheme handler, probe, script off, peer connections off)
Sources/Panels/BrowserPanel.swift:3781-3788            (no popup window in a viewer)
Sources/Panels/BrowserPanel.swift:3906-3913            (guard proxy pinned on a fenced viewer's store)
Sources/Panels/BrowserPanel.swift:3939-3982            (own-address list installed before load)
Sources/Panels/BrowserPanel.swift:4733-4734            (no favicon fetch for a fenced viewer)
Sources/Panels/BrowserPanel.swift:5354-5365            (c11-show addresses never searched)
Sources/Panels/BrowserPanel.swift:8037-8053            (navigation and redirect rule; script per main-frame document)
Sources/Panels/BrowserPanel.swift:8376-8383            (popup rule)
Sources/Show/ShowViewers.swift:995-1035                (operator link from a linked machine's markdown: rule, refusals, focus)
Sources/Show/ShowViewers.swift:1060-1076               (menu items and drag sources a fence refuses)
Sources/Show/ShowViewers.swift:451                     (a show whose record cannot be kept closes its viewer)
Sources/Show/ShowViewers.swift:484                     (a linked machine's file is judged on its entry)
Sources/Show/ShowViewers.swift:1162-1165               (entry judged at commit)
Sources/Show/ShowViewers.swift:854-856                 (a linked machine's markdown judged on its fetch)
Sources/Show/ShowModel.swift:55                        (the clicked file is never replaced at the cap)
Sources/Panels/MarkdownWebRenderer.swift:837           (link routing of a linked machine's markdown)
Sources/Panels/MarkdownWebRenderer.swift:897-912       (web link to a fenced viewer, every other target refused)
Sources/Panels/MarkdownWebRenderer.swift:1075-1076     (no image root for a linked machine's markdown)
Sources/Panels/MarkdownWebRenderer.swift:612           (no local base URL)
Sources/Panels/MarkdownWebRenderer.swift:97-99         (no Services in its menu)
Sources/Panels/MarkdownWebRenderer.swift:1097-1100     (no panel links, no force-click preview)
Sources/Panels/BrowserPanel.swift:3351-3354            (no panel links in a linked machine's browser viewer)
Sources/PanelLinkActivation.swift:513-514              (admits: a refusing viewer admits no origin)
Sources/Panels/MarkdownPanel.swift:221                 (a linked machine's markdown navigates nowhere)
Sources/Panels/MarkdownPanel.swift:649                 (a show address is never a local path)
Sources/Panels/CmuxWebView.swift:1035                  (no force-click preview in a fenced viewer)
Sources/Panels/CmuxWebView.swift:1040-1047             (menu fence, no Services)
Sources/Panels/CmuxWebView.swift:1473-1476             (no drop across the fence)
Sources/Panels/BrowserPanel.swift:5873                 (Open Link in New Panel passes the viewer's rule)
Sources/Panels/BrowserPanel.swift:8464-8466            (the file chooser gets nothing)
Sources/Panels/BrowserPanel.swift:8485                 (camera and microphone denied)
Sources/WorkspacePlanCapture.swift:177                 (plans drop the show record)
Sources/WorkspacePlanCapture.swift:264-277             (plans drop a linked machine's page or file)
Sources/SocketHandlers/ShowHandlers.swift:108-125      (show.open load reply)
Sources/SocketHandlers/ShowHandlers.swift:222-266      (relayed-read filter)
Sources/Relay/C11RelayHC.swift:130                     (every relayed v2 reply passes the filter)
Sources/TerminalController.swift:9012-9019             (v1 browser verbs refuse a linked machine's viewer)
Sources/MarkdownAssetPolicy.swift:182                  (link scheme read from its text)
```

---

## 9. Release checklist

This threat model is reviewed at release time. The release agent
running `skills/release/SKILL.md` is instructed (in the skill itself)
to grep the release diff for the signals below. When any signal fires,
the agent must:

1. Read this document end-to-end.
2. Update the relevant section if the signal reflects a behavior change.
3. Surface the change in the release notes so reviewers know the
   security posture moved.

Diff signals (single grep expression, callable from the release skill):

```
git diff <last-tag>..HEAD -- \
  Resources/Info.plist \
  c11.entitlements \
  Resources/c11.sdef \
  Sources/SocketControlSettings.swift \
  'Sources/SocketControl*' \
  Sources/AppDelegate.swift \
  Sources/Panels/BrowserPanel.swift \
  Sources/Panels/BrowserPanelView.swift \
  Sources/BrowserWindowPortal.swift \
  Sources/Panels/MarkdownWebRenderer.swift \
  Sources/UntrustedRepositoryGit.swift \
  Sources/MarkdownAssetPolicy.swift \
  Sources/MarkdownCorpusIndex.swift \
  Sources/SocketHandlers/MarkdownFeedbackHandlers.swift \
  Resources/markdown-viewer/ \
  Sources/Events/EventLog.swift \
  Sources/PanelLinkActivation.swift \
  Sources/AnswerLink.swift \
  Sources/PanelLinkFormat.swift \
  scripts/prepare-info-plist.py \
  Sources/TerminalController.swift \
  Sources/HC/HCProcessAdmission.swift \
  Sources/HC/HCBuildVerifier.swift \
  Sources/Relay/C11RelayPolicy.swift \
  Sources/Relay/C11RelayAuth.swift \
  Sources/Relay/C11RelayHC.swift \
  Sources/Panels/BrowserPageGuards.swift \
  Sources/Panels/BrowserExternalOpenGate.swift \
  Sources/Panels/BrowserPopupWindowController.swift \
  Sources/Panels/CmuxWebView.swift \
  Sources/GhosttyClipboardGate.swift \
  Sources/HC/HCMachineTarget.swift \
  Sources/Show/ShowPolicy.swift \
  Sources/Show/ShowSpec.swift \
  Sources/Show/ShowGuardProxy.swift \
  Sources/Show/ShowSchemeHandler.swift \
  Sources/Show/ShowViewerLoopbackBlocker.swift \
  Sources/Show/ShowPointAndSay.swift \
  Sources/Show/ShowViewers.swift \
  Sources/SocketHandlers/ShowHandlers.swift \
  Sources/PrivateFileWriter.swift \
  Sources/LaunchPromptStore.swift \
  Sources/Journal/JournalStorageLayout.swift \
  Sources/Mailbox/MailboxDoorbell.swift \
  Sources/Mailbox/MailboxPanelResolver.swift \
  Sources/Mailbox/MailboxLayout.swift \
  CLI/CLISocketConfig.swift \
  Sources/Workspace.swift \
  Resources/bin/
```

`PanelLinkActivation.swift` owns the `c11PanelLink` script handler and a
web page's route into the link-driven workspace switch,
`AppDelegate.openPanelLink`. `AnswerLink.swift` owns what a page's answer link
may type into a panel. The markdown paths cover the second WebKit
surface and its `c11md` script bridge; inside them,
`Resources/markdown-viewer/vendor/MANIFEST.json` moves when a sanitizer or
renderer library is upgraded. `EventLog.swift` owns the data-at-rest posture for
the activity history. The paths after `PanelLinkActivation.swift` are the
files that own the other boundaries this document describes: panel-link
parsing and scheme claims, the socket's connection gate and hc ownership
walk, the hc build check, the relay's policy, credentials and the
executor that filters its replies, the browser's page guards, outside-open
gate and pop-up routes, the OSC 52 and
file-drop gates, the `c11 show` fence, the linked-store rule and launch
prompts, the mail that reaches agents' terminals, the CLI's choice of socket
and socket password (`CLISocketConfig.swift`), the machine-link broker
handshake and the mail-line recovery in `Workspace.swift`, and the
session-resume wrappers in `Resources/bin/`. A busy folder is named by its boundary files
only, so the signal fires when a boundary moved, not on every release.
`skills/release/SKILL.md` carries its own copy of this list and must match
it.

Within `AppDelegate.swift`, the area around `application(_:open:)`
(currently `Sources/AppDelegate.swift:2845`, with the Get URL handler and
`routeExternalGetURL` just above it at `:2799-2833`) is the URL-handler
choke point and warrants extra scrutiny when touched. Any new
`WKWebViewConfiguration` or `WKUserContentController` configuration is a
trigger because the JS-bridge surface is the chief untrusted-input
vector into the app.

This is a checklist trigger, not a CI gate. The audit's framing was
"release checklist item"; a CI gate adds friction for benign diffs
(NSUsageDescription string tweaks, version bumps) without preventing
the actual risk class — a behavior change a reviewer would still need
to evaluate manually.

---

## Out of scope

Items intentionally not covered here (yet):

- **Sparkle update path.** The auto-update mechanism has its own
  signing chain and trust model (EdDSA via `SUPublicEDKey`); a
  dedicated audit of the update path lives at the Sparkle layer. The
  threat-model doc cross-references Sparkle from section 7 but does
  not duplicate that audit.
- **Operator threat models.** c11 does not defend against the
  operator (see section 1). If the threat model needs to assume a
  hostile operator, it's a different document.
- **Hypothetical surfaces.** mTLS for the socket or sandboxed agent runtimes.
  None exist today. This doc describes only the current posture.
