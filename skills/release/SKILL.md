---
name: release
description: "Prepare and ship a c11 release end-to-end: choose the next version, curate user-facing changelog entries, bump versions, open and monitor a release PR, tag the tested release-branch head, verify published artifacts, and merge the branch back. Use when asked to cut, prepare, publish, or tag a new release."
---

# Release

Run this workflow to prepare and publish a c11 release.

**Budget: cut to published in 20 minutes or less, tag to published in 15 or less.** The cut is the
moment the release branch is made; published is the moment the GitHub release goes public.

| Step | Minutes |
|---|---:|
| Build, sign, notarize (`release-local.sh --stage`) | 12 |
| Release check in guests, minimum matrix with a kit of 3 minutes or less | 4 |
| Tag gate, tag, publish (`release-local.sh --reuse-build`) | 3 |

The full matrix takes about 11 minutes of guests instead of 4, so such a release lands near 27.
Three things keep it there: everything that does not need the cut is done before it (changelog,
threat model, own-changes kit, Linux CLI), the stage run and the PR checks run side by side, and the
release check is started with `--wait-stage` so it begins the moment the staged app exists. Over
budget is a defect: say which step in the release's row in `docs/release-speed.md`.

## The build host

The build host is shared with other projects, and a cut holds it: while c11 holds, other projects' heavy
jobs wait and c11's own go through. `release-local.sh` (every mode) and `release-check.py run` and `feed`
do this themselves through `scripts/release_hold.py`; take no hold by hand.

- **Name your seat:** `export C11_RELEASE_SEAT=<your mailbox address>` in the shell that runs them, on the
  signing host too. It is what another project sees when it asks who holds the host.
- **The hold** begins before the script's first heavy step, is renewed while it runs, and ends with it:
  on success, on failure, on Ctrl-C, and within seconds of a `kill -9`. If the machine running the cut
  vanishes, the hold ends by itself in 20 minutes. Steps that overlap (the stage run and the release
  check) share it, and the last one out lets go. Between steps, while you wait for a go, nothing is held.
- **When the host is not free, the script stops before any work** and prints a numbered "Needs you" item:
  another project holds it, or too few cores are free (12 for a build, 4 with `--reuse-build`, 8 for the
  release check). Put that item to the operator at once, word for word, with the minutes it would save.
  Lowering the priority of another project's work is the operator's yes to give; no script does it.
  Afterwards run the same command again. `C11_RELEASE_NEED_CORES=0` starts it on fewer cores.
- `release-hold.<pid>.log` beside the run's other logs has each renewal. If the machine slept past the hold, or the
  host was out of reach when the run began, the hold is taken again as soon as it can be; the run's last
  lines say so when another project had the host in between.
- A host without the reservation tool, or one that can't be reached for it, stops nothing: the script says
  `reservation skipped, going ahead`.

## Pre-flight

Surface these five facts in one batch before touching anything else:

1. **Branch state.** `git branch --show-current` + `git status -s`. If HEAD
   isn't on `main`, surface it — the operator may not realize. Wrong-branch
   is easy to miss and load-bearing for every step downstream.
2. **Dirty tree disposition.** Enumerate tracked diffs. For each, surface
   what it does and ask: commit on the release branch, stash, or discard?
   Untracked files are usually fine; tracked code needs an explicit call.
3. **In-flight PRs.** `gh pr list --state open --json number,title,headRefName`.
   Each open PR is an explicit include-or-defer decision.
4. **In-flight sub-agents (c11 only).** `c11 tree --no-layout`; read each
   panel's `role` / `task` / `status` metadata. If another agent has
   unfinished work that belongs in the release, surface it now — not
   after the release branch is cut.

5. **Previous release merged back.** `git fetch origin main 'refs/tags/v*:refs/tags/v*' && git merge-base --is-ancestor "$(git tag -l 'v*' --sort=-v:refname | head -1)" origin/main` (fetching only `v*` tags avoids the moving `nightly` tag). A silent exit 0 means it merged back. If the newest `v*` tag is not on `main` (exit 1), its merge-back (step 11) is outstanding. That is a blocker: `main` still carries the old version, so the next bump would reuse it, and `git describe` on `main` would skip that tag and widen the changelog range.

If the operator says "skip pre-flight," skip. Otherwise run all five every time.

## Workflow

1. Determine the version:
- Read `MARKETING_VERSION` from `GhosttyTabs.xcodeproj/project.pbxproj`.
- Default to a minor bump unless the user explicitly requests patch/major/specific version.

2. Create a release branch from current `main`:
- `git fetch origin main && git checkout -b release/vX.Y.Z origin/main`

3. Gather user-facing changes and contributors since the last versioned release tag:
- `git describe --tags --abbrev=0 --match 'v*'` (artifact tags such as `nightly` and `xcframework-*` are not releases)
- `git log --oneline <last-tag>..HEAD --no-merges`
- Keep only end-user visible changes (features, bug fixes, UX/perf behavior).
- **Collect contributors:** For each PR, get the author with `gh pr view <N> --repo Stage-11-Agentics/c11 --json author --jq '.author.login'`. Also check linked issue reporters with `gh issue view <N> --json author --jq '.author.login'`.
- Build a deduplicated list of all contributor `@handle`s.

4. Update changelogs:
- Update `CHANGELOG.md`.
- The `## [X.Y.Z] - YYYY-MM-DD` section is the release body; `release.yml` and `release-local.sh` refuse a tag without it.
- Do not edit a separate docs changelog file; `web/app/[locale]/docs/changelog/page.tsx` renders from `CHANGELOG.md`.
- Use categories `Added`, `Changed`, `Fixed`, `Removed`.
- **Credit contributors inline** (see Contributor Credits below).
- If no user-facing changes exist, confirm with the user before continuing.

5. Bump app version metadata:
- Prefer `./scripts/bump-version.sh`:
  - `./scripts/bump-version.sh` (minor)
  - `./scripts/bump-version.sh patch|major|X.Y.Z`
- Ensure both `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` are updated.

### Security threat-model recheck

Before the version bump lands, look at whether this release moved any
security-sensitive surface. The canonical posture lives in
`docs/security-threat-model.md`; the diff signals below tell you when a
re-read is warranted. Run this grep against the release range and read
the threat-model doc end-to-end if any signal fires:

```bash
git diff "$(git describe --tags --abbrev=0 --match 'v*')..HEAD" -- \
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

The list names the files that own a boundary the threat model describes;
a busy folder is named by its boundary files only, so the signal fires when
a boundary moved, not on every release. `docs/security-threat-model.md`
section 9 carries the same list; change both together.

The URL handler around `Sources/AppDelegate.swift:2845` (`application(_:open:)`)
and any new `WKWebViewConfiguration` / `WKUserContentController` configuration
are the highest-attention sub-targets — they are the chief untrusted-input
vectors into the app. If a signal fires, update
`docs/security-threat-model.md` to match the new posture and surface
the change in the release notes so reviewers can see the security
posture moved. Benign diffs (NSUsageDescription string tweaks, version
bumps that touch the plist incidentally) do not require an update —
acknowledge the diff and continue.

This is a checklist trigger, not a CI gate.

6. Commit and push branch:
- Stage release files (changelog + version updates).
- Commit with `Bump version to X.Y.Z`.
- `git push -u origin release/vX.Y.Z`.

6.5. Build the tagged staging artifact:
- Build from a clean, pushed tree (`git status -s` empty), because `remote-build.sh` also ships dirty files. Write `git rev-parse HEAD` into the release PR body as the tested head; a shell variable does not survive until the tag. Every later fix or merge on the branch replaces it, and staging, the smoke and CI then run again on the new head.
- `./scripts/reloads.sh --tag rel-vX.Y.Z` produces `c11 STAGING rel-vX.Y.Z.app`
  (`com.stage11.c11.staging`), Release configuration, runs side-by-side with
  the operator's prod c11.
- To keep the Release build off the laptop, run it on the build host instead:
  `./scripts/remote-build.sh --tag rel-vX.Y.Z --mode release` runs the same
  `reloads.sh` there and returns the STAGING app (about 3 min on a fresh tag for
  v1.4.0). A fresh release worktree needs `git submodule update --init ghostty
  vendor/bonsplit` first, or remote-build refuses with "ghostty must be provisioned".
  Every release tag (`rel-vX.Y.Z`, `release-local-vX.Y.Z`) is new on the build host, so under its
  free-space floor the build stops with `refused new tag` (exit 73): prune a finished tag from the
  list it prints, or set `C11_BUILD_HOST_FLOOR_GIB=<GiB>` for this deliberate build (logged).
  Launch it on the operator's Mac yourself as soon as it is built or replaced,
  without waiting to be asked: `env -i HOME="$HOME" open --env C11_QA_LAUNCH=fresh <app>`
  keeps the startup dialogs closed. The `env -i` matters: `open` from inside a c11
  terminal passes that shell's `C11_SOCKET*`, `CMUX_SOCKET*` and `C11_PANEL_ID` to
  the app, which then holds the daily c11's socket path. If a staging copy is
  already running, ask the operator before quitting it. Prune both build-host caches
  for the tag afterwards (c11-hotload, Tag hygiene).
- Once the staging app is built and launched, write a **spin script** for it: one
  bash file the operator runs inside a staging terminal (staging accepts socket
  commands only from its own terminals). It sets up a live demo of every changelog
  item through the bundled CLI: workspaces, panels, a local page and a Markdown
  panel of clickable links, a browser-automation step, a mail round trip with
  receipts. Each step prints what it did and what to click next. It refuses to run
  unless its socket is the staging socket, and `--cleanup` removes what it created.
  Hand the operator the one command to run it.
- Before handing off, screenshot the staging window and inspect every surface
  the changelog touches (sheets, titlebar, sidebar, new or redesigned modals).
  Release-only layout regressions have shipped past Debug builds before.
- Hand off to the operator for a smoke pass against the changelog's
  user-facing bullets. The smoke list should mirror what goes in the PR's
  test plan.

6.6. When staging surfaces a bug:
- Fix on the release branch. Commit. Push.
- Then choose explicitly:
  - **Rebuild staging** (default when the fix touches anything timing- or
    layout-sensitive — SwiftUI layout, animation, focus, paste, anything
    Release-mode could behave differently from Debug). The 0.47.0 New
    Workspace dialog regression was exactly this shape: dev/staging Debug
    masked a prod-only bug.
  - **Ship without re-test** (acceptable only for trivial cosmetic / doc /
    build-script changes AND only with explicit operator accept-the-risk).
- Don't drift past this decision. Default is rebuild; deviating is explicit.

6.7. Pre-build the release on the signing host, in parallel with staging and CI:
- Releases build and publish on the signing host (`C11_SIGNING_HOST` in `~/.config/c11/dev-hosts`), so the operator's Mac can sleep. Its release folder (a c11 checkout) is used only for those two runs (6.7 and step 10); commits, pushes, the release PR and its checks stay in your release-branch checkout.
- On the signing host (over ssh), check out the tested head detached, with submodules: `cd <release folder> && git fetch origin release/vX.Y.Z && git checkout --detach <tested head> && git submodule update --init --recursive ghostty vendor/bonsplit`. Then run `C11_SIGNING_KEYCHAIN=$HOME/Library/Keychains/acetate-release.keychain-db scripts/release-local.sh --host local --dry-run vX.Y.Z` there. `--host local` builds in place through the same admission slots as `remote-build.sh`. It builds the production app (cold, wholemodule, Apple silicon only, Xcode 26.3; about 6-7 minutes), signs it with the Developer ID from the release keychain, rehearses every step up to notarization, and keeps the build in `build-release-local/vX.Y.Z/pristine` for the real run to reuse.
- Run both signing-host commands in a login shell (`ssh <signing host> 'zsh -lc "…"'`, escaping `\$HOME`): a plain ssh command lacks `/opt/homebrew/bin`, and preflight stops with `missing tool: gh`.
- The tree must be clean: a build that carried uncommitted files cannot be reused. Rerun 6.7 whenever the tested head changes.
- The pristine build keeps its dSYMs, so the real run can upload them to Sentry when `SENTRY_AUTH_TOKEN` is set there.
- Signing-keychain mode takes one launchd unlock lease of the signing host's release keychain and relocks it on every exit path. That keychain holds the Developer ID identity (team UKQ4QALWD4), the `acetate-notary` profile and the `c11mux` Sparkle key. Notarization uses `c11-notary`, else `acetate-notary` (`C11_NOTARY_PROFILE` picks one), and the log names the profile and team. Before the first release from a machine, run `scripts/atlas-signing-check.sh` and `scripts/move-sparkle-key-to-atlas.sh --check` from your own Mac, not from the signing host's shell: both drive the signing host over ssh, and it cannot ssh to itself.

7. Create release PR:
- `gh pr create --title "Release vX.Y.Z" --body "..."`
- Include a concise changelog summary in the PR body.

8. Watch CI and resolve failures:
- `gh pr checks --watch`
- Fix failing checks, push, and wait for green.
- A conflicting PR gets no `pull_request` CI. If the release PR conflicts with `main` before tagging, merge `origin/main` into the branch, push, and repeat 6.5 through 8 on the new head.
- **Update proof before the tag.** `scripts/release-local.sh --stage vX.Y.Z` on the signing host, at the tested head, runs the real run's signing, notarization and c11mux-signed appcast and stops before publishing, keeping the app, DMG, appcast and `stage.json` in `build-release-local/vX.Y.Z/stage/`. A dry run's appcast is signed with a throwaway key, which shipped apps reject. The release check below then takes that update in a guest through Sparkle's own Install and Relaunch. The real run afterwards (`--reuse-build`) signs the same build again and publishes that.

### Release check

`scripts/release-check.py` proves the staged app in disposable guests, scripted from clone to
teardown. Nothing in it tags, publishes, signs or builds.

```bash
scripts/release-check.py select                      # which legs the diff since the last tag needs, and why
scripts/release-check.py run --tag vX.Y.Z --stage '<release folder>/build-release-local/vX.Y.Z/stage' \
  --wait-stage 20 --out <evidence folder> --own <kit> [--own-agents claude,dsh]
scripts/release-check.py feed --tag vX.Y.Z --out <evidence folder>    # after publishing
```

- **The minimum, every release:** `update` (the previous public release takes the staged one through
  c11's own Check for Updates and Install and Relaunch, against a stand-in for the feed; a running
  process, its shell and the hc holder keep their pids; no refused-input bar; then a smoke of the
  everyday commands) and `own` (the release's own changes).
- **The full matrix,** when the diff touches a path in `scripts/release-check/full-matrix-paths.txt`
  (migration, session store, journal, startup): the same update from the release before that, from
  the last 1.x with a world in it, and on a Mac that came from c11h, plus the 1x migration e2e and
  What's New. Add a path to that file when a new file can lose what an older version left on disk.
- **The kit** is the release seat's: an executable called `<kit> <run id> <results folder>` on your
  machine once a guest has the signed app up, its first terminals made and macOS's screen-capture
  question answered, driving it through `scripts/sandbox-exec.sh`, exit 0
  for a pass. Write it before the cut, from the changelog, and keep it to 3 minutes: it is the longest
  leg, so its length is the check's length. A release with nothing to show says so
  with `--no-own '<why>'`, which the report prints.
- **After publishing, one update from the real public feed** (`feed`), and no more.
- **Guests on the Tart host** (floors in `scripts/guest_floors.py`): the first starts only with no
  other guest up and 50 GiB free, the second only beside the first, with no other owner's guest up
  and 60 GiB free. From 2 to 6 AM on that host none starts and the check stops at once;
  `--ignore-floors "<reason>"` goes past the floors and those hours. Under 40 GiB with a
  guest up, no second guest starts from then on; tell the host's owner, as for any guest that lives
  past 30 minutes. No build of yours runs there while a guest is up, and a release build stays at
  `-jobs 12`.
- It exits 0 only when every chosen leg passed. `report.md` has the table for the release PR,
  `timings.json` every step's seconds, and each leg's folder its checks, screenshots and logs. Look at
  `update/4-end.png` before you ask for the tag.

The tag goes on the tested release-branch head, never on a merge into `main`. `main` keeps moving while a release is in flight: a commit that lands after the cut ships in the next release, and nothing forces a re-cut or a merge hold.

9. Tag the tested head, after the operator's named go:
- **Gate the tag on the exact tested commit.** The tested commit is the head the staging app was built from, the smoke ran on, and `c11/pr-swift` passed on. Verify first:
  ```bash
  git fetch origin release/vX.Y.Z
  SHA=<full tested head sha from the release PR body>
  test -n "$SHA" || { echo "STOP: no tested head"; exit 1; }
  test "$(git rev-parse origin/release/vX.Y.Z)" = "$SHA" || { echo "STOP: branch moved since it was tested"; exit 1; }
  # Readers consume their whole input (no grep -q or -m1): under pipefail an early exit
  # kills the writer with SIGPIPE (141) and a valid head reads as a STOP. Each awk
  # reader exits nonzero when nothing matched. Write "${SHA}:path", braced: in zsh,
  # an unbraced $SHA before ":scripts/..." applies the :s modifier and git reads a different object.
  git show "${SHA}:GhosttyTabs.xcodeproj/project.pbxproj" | awk '/MARKETING_VERSION = X\.Y\.Z;/ {p=1} END {exit !p}' \
    || { echo "STOP: MARKETING_VERSION at $SHA is not X.Y.Z"; exit 1; }
  git show "${SHA}:CHANGELOG.md" | awk '/^## \[X\.Y\.Z\] - / {p=1} END {exit !p}' \
    || { echo "STOP: CHANGELOG.md at $SHA has no ## [X.Y.Z] section"; exit 1; }
  gh api "repos/Stage-11-Agentics/c11/commits/$SHA/status" --jq '[.statuses[]|select(.context=="c11/pr-swift")|.state]|first' | grep -x success >/dev/null || { echo "STOP: c11/pr-swift is not success at $SHA"; exit 1; }
  gh pr checks <release PR> || { echo "STOP: a PR check is failing or pending"; exit 1; }
  # The tested commit must carry the release path (an old-base hotfix may not; see Hotfix):
  ON="$(git show "${SHA}:.github/workflows/release.yml" | awk '/^on:/{f=1;next} /^[^ #]/{f=0} f')" \
    || { echo "STOP: cannot read release.yml at $SHA"; exit 1; }
  grep -E '^[[:space:]]+push:' <<<"$ON" >/dev/null && { echo "STOP: release.yml at $SHA still starts on a tag push"; exit 1; }
  grep -E '^[[:space:]]+workflow_dispatch:' <<<"$ON" >/dev/null || { echo "STOP: release.yml at $SHA has no workflow_dispatch trigger"; exit 1; }
  git show "${SHA}:scripts/release-local.sh" | awk '/C11_SIGNING_KEYCHAIN/ {p=1} END {exit !p}' \
    || { echo "STOP: release-local.sh at $SHA has no signing-keychain mode"; exit 1; }
  ```
  Run the gate as a script or in an agent's shell: `exit` closes an interactive terminal.
  A stale local tag (notably `nightly`) makes `git fetch` fail with "would clobber existing tag" and can leave refs unmoved: prune it (`git tag -d nightly` or `git fetch --prune --prune-tags origin`) and re-check.
- `git tag -a vX.Y.Z -m "Release vX.Y.Z" "$SHA"` (annotated; local git config rejects a lightweight `git tag vX.Y.Z` with "no tag message?")
- `git push origin vX.Y.Z`. A tag push starts `release.yml` only when the tagged commit's workflow still has `on.push.tags` (1.7.0 and earlier); the gate above refuses such a commit, so a tag that passed it starts no workflow. If an old-base tag was pushed anyway, cancel that run (`gh run list --repo Stage-11-Agentics/c11 --workflow release.yml --branch vX.Y.Z`, then `gh run cancel <id>`) before step 10; `release-local.sh` refuses to publish while it is active.
- **If you tagged the wrong commit:** nothing is published until step 10 finishes. Stop the release run, delete the tag in both places (`git push origin :refs/tags/vX.Y.Z && git tag -d vX.Y.Z`), re-verify the gate, then re-tag and push.

10. Publish with `scripts/release-local.sh`:
- On the signing host, fetch the new tag into the release folder and check it is the tested commit before running: `git fetch origin refs/tags/vX.Y.Z:refs/tags/vX.Y.Z && test "$(git rev-parse 'vX.Y.Z^{commit}')" = "$SHA" && git checkout --detach vX.Y.Z` (the script requires the tag locally). Then: `C11_SIGNING_KEYCHAIN=$HOME/Library/Keychains/acetate-release.keychain-db scripts/release-local.sh --host local --reuse-build vX.Y.Z`. It reuses the 6.7 build after checking its identity (commit, unsigned executable hash, bundle id, Xcode pin, arm64 app, CLI and helper), then signs, notarizes the app and the DMG, generates and verifies the appcast, publishes the GitHub release, and dispatches the Homebrew cask update. About 2-3 minutes, most of it Apple's notarization. Without a 6.7 build, drop `--reuse-build` and it builds first (about 7 more minutes).
- **Linux machines (C11H-392).** A release can carry a Linux host's hc and relay CLI. Before the cut, build the CLI for Linux at the `main` commit you will cut from, in a disposable Linux box (`tools/linux-cli/build.sh --static`). It carries no version, so it stands for the tested head as long as `xargs git diff --quiet <built commit> <tested head> -- tools/linux-cli < tools/linux-cli/sources.txt` exits 0; otherwise build it again. Take hc from the Linux host's `hc-build.sh` output (`~/hc-build/out/v<version>-x86_64-linux-musl/herdr-core` in its build user's home, beside `build.json`), whose hash `Resources/hc/hc-source.json` pins under `remote.linux-x86_64` (`kept` says where). A rebuild elsewhere can hash differently (the host C compiler counts); keep that file, or commit and review a new pin before the release. Put both in one folder as `herdr-core` and `c11` on the signing host and add `--remote-artifacts <folder>` to both `release-local.sh` runs: the app names them by hash before it is signed, and they publish with the release (`herdr-core-linux-x86_64`, `c11-linux-x86_64`, `c11-linux-checksums.txt`). Without it the app carries no Linux files, and Add Machine refuses Linux hosts.
- The summary prints each step's seconds and appends them to `build-release-local/timings.jsonl`. Add the release's two rows to `docs/release-speed.md` (cut to published, and the `release-local.sh` table).
- Add the signed helper's hash (the published app's `Contents/Resources/hc-pin.json` `executableSHA256`, the helper hashed to match) with the version, build number and commit to `HCCoreBinary.shippedHelperSHA256` on `main`, in a PR the same day, so a later build adopts this release's cores (C11H-394).
- Confirm the release exists in GitHub Releases, is neither a draft nor a prerelease, and includes `c11-macos.dmg`.
- `gh api repos/Stage-11-Agentics/c11/releases/latest --jq .tag_name` prints `vX.Y.Z`, and `releases/latest/download/appcast.xml` serves `X.Y.Z` with the new build number.

11. Merge the release branch back into `main`, right after step 10 succeeds:
- `gh pr merge <release PR> --merge`. Use a merge commit, never a squash: the tag must stay an ancestor of `main`, and a squash leaves the shipped commit off `main`'s history.
- Never rebase, amend or force-push the branch after tagging. If the PR conflicts, merge `origin/main` into the release branch, push, then merge the PR. Usually only `CHANGELOG.md` conflicts. The result is `## [Unreleased]` holding the entries `main` added, followed by the `## [X.Y.Z]` section.
- Delete the remote branch (`git push origin --delete release/vX.Y.Z`).
- Confirm with `git fetch origin main && git merge-base --is-ancestor vX.Y.Z origin/main`.

12. Lift a skill-sync hold:
- If `AGENTS.md` carries a "Hold until c11 1.0 is installed" line under the skill-sync hard rule, wait until the maintainer has installed this release, then run `scripts/sync-installed-skills.sh` and check one live copy (`~/.claude/skills/c11/SKILL.md` matches `skills/c11/SKILL.md`).
- Delete the hold line from `AGENTS.md` and the matching "(until 1.0 is installed, follow the sync hold in the repo's AGENTS.md)" clause from `skills/c11/SKILL.md` (Editing this skill) in one PR; after it merges, sync `c11` again.

## Hotfix

A hotfix branches from the shipped tag, not from `main`:

- `git checkout -b release/vX.Y.(Z+1) vX.Y.Z`, then `git cherry-pick -x` each fix from `main`.
- A base tag from before the local release path (1.7.0 and earlier) still starts `release.yml` on a tag push and lacks the release tooling. Bring both from `main` in one commit before staging: `git checkout origin/main -- .github/workflows/release.yml scripts/`. The hotfix then ships Apple silicon only, like every release after 1.7.0. The tag gate in step 9 refuses a tested head without it.
- Then run the normal flow on that branch: a patch bump, a changelog section, staging, checks, the tag gate on the tested head, and the merge back.
- A hotfix is valid only while `vX.Y.Z` is the newest shipped release. A hotfix tag takes `releases/latest` and gets a higher build number, so Sparkle would offer it to users already on a newer release. If a newer release has shipped, stop and ask the operator.
- On the merge back, `main`'s `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` win in `project.pbxproj`. Place the hotfix's changelog section by date, below `[Unreleased]` and any newer release sections.

## Changelog Rules

- Include only user-visible changes.
- Exclude internal-only changes (CI, tests, docs-only edits, refactors without behavior changes).
- Write concise user-facing bullets in present tense.

## Contributor Credits

Credit the people who made each release happen:

- **Per-entry:** Append `— thanks @user!` for code contributions, including c11 maintainers when they made the change. Use `— thanks @user for the report!` for bug reporters (when different from PR author). When a release imports an upstream commit, preserve its original authorship and credit that contributor; do not credit manaflow-ai's core team by default.
- **Summary:** Add a `### Thanks to N contributors!` section at the bottom of each release with an alphabetical list of linked handles for people who contributed to that release, including c11 maintainers and authors of imported upstream commits.
- **GitHub Release body:** The release workflow automatically uses the changelog section, including its "Thanks to N contributors!" section with linked handles.

## Version bumping

Prefer `./scripts/bump-version.sh`:

```bash
./scripts/bump-version.sh          # bump minor (0.15.0 → 0.16.0)
./scripts/bump-version.sh patch    # bump patch (0.15.0 → 0.15.1)
./scripts/bump-version.sh major    # bump major (0.15.0 → 1.0.0)
./scripts/bump-version.sh 1.0.0    # set specific version
```

Updates both `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` (build number). The build number is auto-incremented and is required for Sparkle auto-update to work.

**Default policy:** bump the minor version unless the user explicitly asks for patch or major.

## GitHub fallback (signing host unavailable)

`release.yml` runs the same job on a GitHub `macos-26` runner (Xcode 26.3, arm64) when the local path cannot run. It starts only by hand, on an existing tag:

```bash
gh workflow run release.yml --repo Stage-11-Agentics/c11 --ref vX.Y.Z
gh run watch --repo Stage-11-Agentics/c11
```

It takes about 25-35 minutes. `release-local.sh` refuses to publish while a `release.yml` run for the same tag is active, so the two never race. Use the annotated tag form (`-a -m`): a lightweight `git tag vX.Y.Z` is rejected with "no tag message?" by local git config.

## Local release notes

- `scripts/release-local.sh --help` lists the options; `.claude/commands/release-local.md` walks through a run.
- A real run needs a signing-host build whose `DTXcode` matches the script's `RELEASE_DTXCODE` pin (2630, Xcode 26.3).
- Without `C11_SIGNING_KEYCHAIN` the script signs from the login keychain of the Mac running it, and without `--host local` it builds on the build host (`C11_REMOTE_HOST`) over ssh, so it can also run from the operator's Mac.
- Releases are Apple silicon only; 1.7.0 is the last build for Intel Macs. The appcast step fails closed unless an arm64-only item carries the hardware requirement and the information-only guard for older updaters.
- The guards match CI's: existing release assets are never overwritten (`scripts/release_asset_guard.js`), and the release stays a draft until every asset is verified, so the `latest` slot always carries `appcast.xml`.

## Reference

- **Release asset:** `c11-macos.dmg`, attached to the tag
- **Download URL:** `https://github.com/Stage-11-Agentics/c11/releases/latest/download/c11-macos.dmg`
- **Changelog file:** `CHANGELOG.md` (the docs changelog page at `web/app/[locale]/docs/changelog/page.tsx` renders from it — do not maintain separately)
- **Required GitHub secrets:** `APPLE_CERTIFICATE_BASE64`, `APPLE_CERTIFICATE_PASSWORD`, `APPLE_SIGNING_IDENTITY`, `APPLE_ID`, `APPLE_APP_SPECIFIC_PASSWORD`, `APPLE_TEAM_ID`
