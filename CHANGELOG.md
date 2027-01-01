# Changelog

All notable changes to c11 (and, before the fork, cmux) are documented here.

Note: historical entries below pre-date the `c11mux` → `c11` rename and reference the old binary / cask / artifact / bundle-ID names (`cmux`, `c11mux`, `c11mux-macos.dmg`, `stage-11-agentics/c11mux`, `com.stage11.c11mux`). Those entries are preserved as-is for historical accuracy; see the 0.38.0 section for the rename.

## [Unreleased]

### Added

- **One press on a page's button answers the agent that asked.** A page on your Mac, open in a c11 browser panel, can carry answer buttons: links such as `c11://answer/<panel>?text=Yes&ask=<ask_id>`. Click one, or press Return on it, and c11 types that line into the agent's empty prompt, sends it and lowers its flag, without leaving the page. A notice says what was sent, or why nothing was and whether pressing again is safe. It refuses a prompt with unsent text, an open dialog, a closed panel and a question that has since been answered, replaced or reworded. Only your own click counts, and only on a local file or a localhost page: no script, frame, website or downloaded file can answer for you. `c11 capabilities --json` lists it as `links.answer`, and each `c11 feed list --json` row names its question in `ask_id` for the link to carry. (C11-798)

### Fixed

- **`c11 raise-flag` no longer refuses a reason that ends in a space.** It trims spaces and line breaks around the reason and raises the flag; an empty reason is still refused. `launch-agent --flag` does the same. (C11-799)
- **`c11 feed answer` refuses every control character.** It already refused the common ones, escape included; it now refuses the 8-bit ones too. (C11-798)
- **An agent that compacts while idle no longer looks busy, and its mail arrives.** Claude Code now compacts an idle session before its prompt cache expires. If a second Claude had run in the same panel during the agent's last turn, that compaction made c11 show the agent as working until someone typed to it, and its mail waited just as long. c11 now remembers that the turn had ended. (C11-796)
- **A Claude that an agent's own `claude -p` starts no longer takes over the agent's panel.** c11 already kept a `claude -p` run by an agent apart from that agent; one started a level further down, or through Codex, Grok, OpenCode, Pi or omp, became the panel's session, so the panel showed the wrong agent's state. It starts with the agent's next launch or resume. (C11-796)
- **A sign-in code arriving in Messages or Mail no longer interrupts a terminal.** macOS 26 offers such a code in a small popup at the text cursor of any app, and in c11 it appeared over the terminal and held the keyboard until it was dismissed. c11 now tells macOS not to offer codes. This covers the whole app, so a sign-in page in a c11 browser panel may not offer them either; type or paste the code there.

## [2.0.9] - 2026-12-26

Headline: **c11 2.0.9. Mail reaches your agents sooner: a Claude Code agent gets it while it works, and an idle agent gets it in a workspace you are not viewing; a panel says why its mail is waiting; a `dsh web` you type opens its page for you alone; and terminals no longer come back stuck on Reconnecting after you quit during a launch.**

### Fixed

- **Mail reaches a Claude Code agent while it works, not only when its turn ends.** A message sent to a busy agent used to wait for the whole turn, often minutes. It now arrives with the agent's next tool result, and is delivered once. It starts with the agent's next launch or resume; `C11_MAILBOX_HOOK_DRAIN=0` turns it off. An agent that is thinking without using a tool still gets its mail when the turn ends, and so does one on a linked machine or launched with `C11_CLAUDE_NATIVE_MAIL=1`. A `claude -p` that an agent runs from its own tools no longer takes that agent's mail. (C11-774)
- **Mail reaches an agent in a workspace you are not viewing.** An idle agent whose panel had never been on screen could leave its mail unread for half an hour or more, until you opened its workspace or someone typed to it. c11 trusted only the terminal engine's word that the agent was idle, and that word can stay at "working" after a turn ends. c11 now also goes by the agent's own report that its turn is over and by what its screen shows, as it does for a panel you can see, so mail to an agent whose turn is over arrives within a minute. An agent that is mid-turn, has a question open or has unsent text in its input box is still left alone. While mail waits, the mail count's tooltip and the mailbox drawer say that the panel is not on screen. (C11-790)
- **An idle agent no longer sits on its mail after a stray Return or Esc.** Pressing Return on an agent's empty prompt held its mail for two minutes. Pressing Esc before Claude Code began to answer left c11 thinking it was still working, so its mail waited until its next turn, even after you cleared the prompt that Esc puts back. c11 now checks the screen after either key. After that Esc the mail waits behind the returned prompt, as behind any unsent text, and arrives within a minute of your clearing it. A mail notice c11 could not type is also tried again within seconds, where it used to be dropped. (C11-774)
- **A panel says why its mail is waiting.** The mail count's tooltip and the mailbox drawer name the reason in plain words: the agent is mid-turn and since when, a question is open, or unsent text is in its input box. The line in the drawer keeps its place, so nothing under it moves. (C11-774)
- **`dsh web` typed in a c11 terminal opens its page for you alone.** The page, where you answer dsh's approvals, opened signed in but in an ordinary browser panel, which any agent could read and click; it did not show the terminal's session, and it stayed open after dsh ended. It now opens as `/web` opens it: on that session, in a panel only you can use, which closes with dsh. If c11 cannot show it, it opens in your default browser. With **Intercept open http(s) in Terminal** off, it opens there as before. (C11-789)
- **Quitting c11 while its terminals are still opening no longer leaves them stuck on Reconnecting.** If you quit in the first seconds of a launch, a terminal that had not started yet came back refusing all typing with "Input was not sent while this terminal reconnects", at that launch and every later one. It now opens as a fresh terminal, and so does one cut off by a crash, about 30 seconds after the relaunch. c11 also lets a terminal it is already opening finish before it quits, for at most half a second. Panels already stuck this way recover the next time c11 opens. (C11-779)
- **Copying the same c11 build over itself no longer leaves every new terminal blank.** If a copy or a rebuild replaced the files inside c11.app while its terminal engine was running with nothing open, that engine refused every new terminal until it was restarted. c11 now notices when it next opens and restarts the engine, as it does after an update; running programs carry on. Updates from inside the app were not affected. A terminal the engine refuses to start is now logged. (C11-786)

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [2.0.8] - 2026-12-25

Headline: **c11 2.0.8. DeepSeek Harness (dsh) is a c11 agent, on this Mac and on your linked machines; the prompt that has your agent add a machine is one click away; links opened in a terminal reach c11's browser again; and c11 never types its mail line into an open question.**

### Added

- **DeepSeek Harness (dsh) is a c11 agent.** Pick it in the agent picker or run `c11 launch-agent --type dsh`. dsh has no terminal interface of its own, so c11 gives its panel a line prompt: replies print above it, and `c11 send`, mail, Waiting and Done work as they do for any agent. It resumes the same session after a restart. Approvals and questions are answered on dsh's web page: `/web` opens it beside the agent, signed in and on the same session, in a panel whose page no browser command can read or click, and which no agent, dsh's own included, can close or point elsewhere while dsh runs. It follows a restarted agent and closes with it. Agents start with full access: no approval prompts and no dsh sandbox. `C11_DSH_CONSOLE_DISABLED=1` drops the prompt, and `C11_DSH_HOOKS_DISABLED=1` runs dsh as it is outside c11. (C11-753, C11-754)
- **dsh works across your machines, and its mail and tokens are counted.** Mail now reaches a dsh agent as a message of its own, so a line you are typing in its panel stays as it is. `c11 launch-agent --type dsh --on <machine>` starts dsh on a linked machine with the same prompt; update that machine's link first (`c11 machine link --host <ssh-target> --update`). dsh's web page there cannot be opened from your Mac. `c11 usage` counts dsh sessions beside Claude Code and Codex. (C11-755)
- **`c11 browser open --operator-only --url-stdin`** opens a page only the operator can use. Browser commands that read or act on it are refused, it has its own cookies, it sends its sign-in to no other local server, and its address, which may hold a sign-in token, stays out of arguments, history, saved sessions and logs. With `--handle-stdin`, only the program that opened the page, or the operator, can re-point or close it while that program runs. A `c11 show` viewer now also refuses `navigate`, `back`, `forward`, `reload`, `focus-webview` and `keep-live` when named by a short ref, as it did by id. (C11-754, C11-761)
- **Have your agent add a machine: the prompt is one click away.** **Copy Prompt for Your Agent** now sits beside **Add Machine…** at the top of Settings ▸ Herder Topography, in the machine list on a terminal's title bar and in the help sheet. Paste it into Claude Code, Codex or any agent in a c11 terminal: the agent checks the machine, then hands you the one command that links it. The prompt no longer tells the agent to add `--yes`, which c11 refuses in its own terminals. (C11-773)

### Fixed

- **`open https://…` in a c11 terminal opens in c11's browser again.** The page went to your default browser even with **Intercept open http(s) in Terminal** on, because c11 looked for its command under a name it no longer ships. Local HTML files follow the same setting; turn it off to keep using your default browser. Other files and `open` with options such as `-a` work as before. (C11-766)
- **c11 no longer types its mail line into an agent's open question or plan approval.** An agent's question dialog could take c11's mail line as its answer. It happened when the agent was working on a message you had queued while it was busy: Claude Code starts that turn without the report c11 was waiting for, so c11 read the agent as idle, typed its line into the composer, and pressed Return after the question had opened over it. c11 now does not ring at the end of a turn that had a message queued in it until it knows the agent is idle, sees the queued message's turn from its first tool call, holds mail while a question or a plan approval is open whatever the screen shows, and recognises those dialogs on screen in every form, including one drawn over the composer. `c11 mailbox status` and `c11 fleet` name the hold `dialog` while the dialog is open, and go back to naming the turn once it is answered. A panel no longer reads as waiting on a question for the rest of the turn after you answer it. Mail rings when the turn ends. (C11-751)
- **`c11 mailbox recv --ack` says so when it cannot mark mail read.** In an agent sandbox that may not write to c11's mail folder, it printed nothing and reported success while the mail stayed unread. It now prints the mail it can read, names the folder and the reason, and exits with an error; the mail stays unread and is shown again. `recv --peek`, `mailbox status`, `mailbox trace` and `mailbox tail` also report a folder or log they may not read, where they used to show nothing or say the message was not there. (C11-756)
- **`c11 ssh` no longer lets your socket password reach the other machine.** If your ssh settings send `C11_*` variables, a `C11_SOCKET_PASSWORD` set on your Mac could reach the remote shell and the commands c11 runs there. c11 now starts ssh and scp without it, or the older `CMUX_SOCKET_PASSWORD`, and removes both again in the remote shell. (C11-752)
- **A terminal's prompt no longer goes blank when you close a tab, come back to a workspace, or zoom.** c11 gave terminals a wrong size for a moment, cleared the prompt row for the program to draw again, and never told the program. A DeepSeek Harness or shell prompt disappeared, and `c11 send` to a DeepSeek Harness panel was refused until someone pressed a key there. It could happen each time a tab or split opened or closed, if macOS had changed scroll bars to always visible while c11 was running, as it can when a mouse is connected. It could also happen on coming back to a workspace that has a split inside a split with uneven sizes. In both cases a terminal now gets its own size straight away, and its last columns sit beside an always-visible scroll bar, not under it. After a zoom the program is told its new size. (C11-762)

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [2.0.7] - 2026-12-22

Headline: **c11 2.0.7. An agent that raised its own flag gets its mail at once, a mail notice that was typed but not sent is sent within seconds, and c11 commands no longer look up the macOS Keychain.**

### Fixed

- **An agent that raised its own flag to ask you something now gets its mail at once.** Its mail used to wait until you typed in its panel, sometimes for hours. The flag stays up after the mail rings, and c11 still never types its mail line into a draft you are writing or into a panel you typed in a moment ago. `c11 mailbox status` also names every reason c11 does not ring a panel, such as `mailbox.doorbell=off`, where it used to say the mail was waiting for the agent's next idle prompt. (C11-742)
- **An agent whose mail notice was typed but not sent now gets it within seconds.** When an agent was slow to draw the line c11 typed, c11 held back the Return and then never came back to it, so the agent missed its mail until someone pressed Return by hand. c11 now keeps looking, and presses Return as soon as its own line is in the composer with nothing else, the agent is idle, and you have not typed in the panel in the last moments. It never sends or clears anything you typed. If the agent still does not take the line after three tries, c11 stops, and `c11 mailbox status` and `c11 fleet` say so (`stranded_unrecovered`). (C11-748)
- **c11 commands no longer look up the macOS Keychain.** A `c11` command that found no socket password in `--password`, the environment or the password file asked the Keychain for one before it talked to the app. In the default setup that was every command. c11 never writes that Keychain item, so the lookup could only come back empty. The password now comes from `--password`, then the `C11_SOCKET_PASSWORD` environment variable (`CMUX_SOCKET_PASSWORD` still works when that one is not set), then the password file that Settings saves in password mode. When both variables are set, `C11_SOCKET_PASSWORD` now wins in the CLI, as it already did in the app. (C11-745)

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [2.0.6] - 2026-12-12

Headline: **c11 2.0.6. A page or a file opens in the view area you already have, a website you choose can open c11 links, and a Grok, OpenCode or Pi panel says at once when c11 is holding its mail.**

### Added

- **A `c11://panel` or `c11://workspace` link can work on a website you choose.** These links worked only on local pages. List a site's exact https address under Settings > Browser > Sites Allowed to Open c11 Links (for example `https://mail.example.com`), and a link you click on that site's own pages opens the panel or workspace just as it would from a local page. Links inside a frame on the page, pages the site sends you elsewhere, `http`, and any other site or port still show the notice they did before. The list is empty until you add to it. (C11-735)

### Fixed

- **A page or a file opens in the view area you already have.** In a workspace that keeps a browser and a markdown file together in one area beside its terminals, `c11 show`, `c11 browser open` and `c11 markdown open` run from a terminal split that terminal's area and put the new viewer in a third column between the two. The viewer now joins the view area: the one to the terminal's right, else one that holds a viewer the same terminal opened before, else the nearest. c11 splits beside the terminal only when the workspace has no area that holds only browsers and markdown. (C11-737)
- **A Grok, OpenCode or Pi panel says at once when c11 is holding its mail.** When c11 does not know such an agent's turn it cannot ring it until the agent reports one, because it has no way to read that agent's idle screen. The panel's mailbox cell and drawer now say so from the first moment (`1 message waiting: c11 cannot tell that this agent is idle, so it has not rung it`), where they stayed silent for 10 minutes. Claude Code and Codex panels, which c11 rings as soon as their screen shows them idle, still say so after 10 minutes. (C11-712)

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [2.0.5] - 2026-12-12

Headline: **c11 2.0.5. c11 no longer types its mail line into an agent that is working, a mailbox address follows its agent, and c11's folders, control socket, web pages and linked machines' viewers are held to tighter rules.**

### Fixed

- **c11 no longer types its mail line into an agent that is working.** When c11 has no report of where an agent's turn stands (its lifecycle reports are unavailable, or two minutes passed with nothing behind a working state), it used to ring on an empty composer alone. A working Claude Code or Codex keeps an empty composer for its whole turn, so a turn longer than two minutes had `c11 mail waiting: run c11 mailbox recv --ack` typed into it. c11 now rings such an agent only when its screen also shows it idle at its prompt. An agent that has simply sat idle is rung on arrival as before. Otherwise the mail waits as `turn_unknown`, `c11 mailbox status` and `c11 fleet` say why, and once it has waited 10 minutes the panel's mailbox cell and drawer say that c11 cannot tell the agent is idle and has not rung it. Limit: c11 can read an idle screen for Claude Code and Codex only, so Grok, OpenCode and Pi on the typed line now wait for their next turn report when c11 does not know their turn (their native mail routes are unchanged). The mail is in the inbox for `c11 mailbox recv` throughout. (C11-712)
- **A mail ring that c11 holds back no longer pauses the panel's input.** c11 types its mail line and the Return as two separate steps and checks the composer between them. When that check says no, the Return is simply not sent: nothing is cut partway, so the Input paused bar no longer appears for it. c11 still clears its own line in a Claude Code or Codex panel when the composer holds exactly that line. For the moment between the two steps, `c11 send` and `c11 send-key` to that panel answer busy, so nothing is joined to the mail line; nothing was typed, and sending again is safe. (C11-713)
- **Clearing its own held-back mail line never clears someone else's text.** Before it presses Control-U on its line, c11 now also checks that no `c11 send`, Feed answer or other input has gone to the panel since it typed the line, is going in, or is waiting to. Such input may not be on screen yet, and the clear would have taken it. (C11-722)
- **`c11 send` no longer submits a draft someone left in a panel with no screen.** In a panel with no screen (a hidden workspace's panel after a relaunch, or one started behind a locked screen), `c11 send` asked only whether the agent was idle, so text left in its composer before the relaunch was sent along with the new text. It now reads the composer first: an empty one takes the send as before; a draft or a dialog refuses it; a composer c11 cannot read refuses it unless the agent is idle in a panel c11 started in this run that has never had a screen and that c11 itself has left no unsent text in. A refusal types nothing and says so, so sending again is safe, and `--allow-unguarded` still overrides it. Limit: agents whose composer c11 has no reader for (omp, GitHub Copilot) are sent to as before. (C11-724)
- **A Claude session whose agent moved into another folder is resumed where it started.** When Claude compacts or resumes, it reports the folder the agent is working in at that moment, and c11 took that as the session's folder. After a restart the resume then started from the wrong folder. c11 now keeps the folder a session started in for the session's whole life, and records the transcript file Claude itself names, so a session kept under another Claude config folder (`CLAUDE_CONFIG_DIR`) is found too. c11 looks for that file by name and never opens it when it knows where the session started. It is then resumed under that config folder. A `claude -p` run that an agent of another kind (Codex, Grok) starts from its own tools is no longer taken for its panel's session.
- **In a workspace, a mailbox address reaches one panel.** Two open panels of one workspace could hold the same `mailbox.address`, and mail to it reached both. The panel that sets an address last now holds it alone: c11 removes it from the panel of that workspace that had it, and `c11 set-metadata` says which panel that was. This is how a seat's address moves to its replacement. The same address in another workspace is left alone, and `mailbox.role` may still be shared.
- **A new agent no longer answers to the last agent's mailbox address.** A panel kept its `mailbox.address`, `mailbox.delivery` and the other mailbox identity keys when the agent that set them was gone, so the next agent started there received the old agent's mail. When c11 does not resume a panel's conversation after a restart, or a different agent starts in the panel, the keys that agent set now leave the panel and are kept with its conversation; they return when it is resumed in that panel, unless another panel has claimed the address since. An agent that clears its context with `/clear` keeps its address, and so does one that is still running. Each change is a `metadata.changed` event that says why.
- **"c11 processes only" now holds for a caller c11 cannot identify.** In the default socket mode, c11 reads who is calling when it accepts a connection, and it can only do that while the caller is still connected. A command from a caller that closed its connection before c11 had read who it was is no longer run, whatever the command; it is refused and noted in the system log (a burst of them as one line, then a count each second). Nothing changes for the `c11` CLI, agent wrappers and hooks, which wait for their reply. A script of your own that writes to the socket must wait for the reply before it closes (or call `c11`). The other socket modes are unchanged. (C11-721)
- **With `ncat` installed, a c11 shell's folder, branch and port reports reach the sidebar.** The shell integration prefers `ncat` when it is on your PATH, and its `ncat` sender closed the connection before c11 could take the report, so those reports were usually lost. It now waits for c11's reply, as the `nc` and `socat` senders already did. A stock macOS shell uses `nc` and is unchanged. (C11-721)
- **c11 no longer buffers an endless command from its socket.** One command line may be up to 64 MiB, well above anything c11's own tools send (a workspace plan stops at 16 MiB, one terminal input under 1 MiB); a longer one is refused (`request_too_large`) and the connection is closed. A connection c11 refuses (the wrong caller for the socket mode, or no password login yet) is closed once it has sent 1 MiB of an unfinished command; one whose terminal list is still loading is held at that size for up to 2 seconds first. `c11 workspace apply` now refuses a plan over 16 MiB itself, as `c11 workspace new --blueprint` already did. (C11-721, C11-724)
- **A web page no longer opens a new panel on its own.** A link a page opens in a new panel or window now opens only right after your own click or key press in that page while it is on screen, as pop-up windows already did; otherwise nothing opens and the page says it blocked a pop-up. Your own click, Cmd-click or middle-click on such a link opens it as before, and a panel or window a page opens takes the keyboard only while that page has it, so a page you just left cannot catch what you type next. A page that opens a mail link on its own now asks first; a mail link you click opens Mail as before. Return and Escape on the plain-HTTP warning now answer Cancel, so a key meant for something else never opens the page. (C11-725)
- **Pop-up and download notices read as whole sentences for a page with no host.** For a page opened from a file, which has no host name, the "Blocked a pop-up window" and "Blocked a download" notices put a capitalised "This page" in the middle of the sentence. They now read "from this page".
- **Settings and the feedback form no longer bring c11 in front of your other apps when an agent or a script opens them.** `c11 shortcuts`, `settings.open` and `feedback.open` open their window without activating c11 or taking your typing; with another app in front, the window opens behind it. Only an explicit window-focus request brings c11 forward. `c11 feedback` opens the form in the window of the panel it ran in, wherever that panel has moved, and a `feedback.open` that names a window or workspace that does not exist now returns `not_found` instead of opening the form in the front window. The same holds elsewhere: `c11 restart` run while another app is in front brings c11 back behind it, an app link an agent opens in a browser panel opens behind your front app, a link `browser.open_split` sends to your default browser opens behind it, and the notifications-off prompt an agent's notification can raise answers Not Now to Return and Escape. (C11-724)
- **A `c11:` link printed by a terminal on another machine follows only on Cmd-click.** In a linked machine's terminal or a terminal that has run a `c11 ssh` session, a plain click on such a link is an ordinary click on text; Cmd-click, which shows where the link really goes when you hover, still follows it. Terminals on this Mac keep the plain click. (C11-727)
- **A link you click in a markdown file shown from a linked machine stays inside the show's fence.** A web link there opened in an ordinary browser panel, with your cookies and none of the viewer's fence, or in your default browser, and a `mailto:` link opened your mail app. A web link now opens in a fenced viewer of that machine, under the same rule as a URL that machine shows, so a link to this Mac is refused. A mail link, a link to another file and every other kind of link are refused, with a line in the viewer that says so. Relative images, link previews and `c11://` panel links in such a file reach nothing on this Mac. A markdown file of your own, and one an agent on this Mac shows, work as before. (C11-719)
- **A viewer of a linked machine's page or file keeps everything else inside its fence too.** Open Link in New Panel no longer hands a `mailto:` or other app link to macOS, the context menu has no Share, Search With Google or Services, force-click link previews are off, links and files are not dragged into or out of it, and the page cannot ask for a file, the camera or the microphone. Clicking many links in a linked machine's file never closes that file to make room. Such a viewer always comes back fenced after a restart, and a snapshot or blueprint leaves its page or file out rather than saving it as an ordinary panel. (C11-719)
- **A linked machine's show stays blind on this Mac.** Nothing about what its viewer loads goes back to that machine. `c11 show` from a linked machine now reports only that a URL's viewer opened (status `opened`), and for a file only whether the file itself loaded (`loaded`, `failed` or `timeout`), with no size, count, HTTP status or reason. Its agents read the viewer's title and address as what they showed, never the page's own title or where you browsed since. The older navigate, back, forward and reload commands no longer drive such a viewer. A show from this Mac still reports how its load went. On a linked machine whose c11 is older, `c11 show` of a URL prints `show_load_failed` although the viewer opened, until that machine updates. (C11-726)
- **c11 writes, reads and lists its folders only through the folder it checked.** c11 checks each of its folders before using it, but then used it again by name, so another account able to change a folder on the way could swap in a folder of its own between the check and the write. c11 would then write snapshots, Claude Code session state, tmux buffers or shutdown markers into that folder, or read that account's files back. c11 now opens each folder once, one name at a time, and does every write, read, listing and removal in the folder it opened. A linked `~/Library`, or an Application Support folder you moved, is now treated like any other folder you linked: c11 writes through it, never sets it owner-only, and refuses it when other accounts can write to it. A link on a disk that keeps no owners (FAT, exFAT) is trusted only when it leads to a folder on such a disk, and c11 makes no folder past one that does not. (C11-716)
- **c11 no longer runs anything another account could have written.** The `tmux` helper c11 gives Claude Code teams now runs only from a folder whose path no other account can change and that is not on a disk that keeps no owners: `~/.cmuxterm`, else `~/.c11`. When neither qualifies, `c11 claude-teams` says so and stops. On a disk that keeps no owners, tmux buffers go to `~/.c11` instead of `~/.cmuxterm`, and are refused with a message when both are on such a disk. A snapshot read from such a disk restores its layout but types, runs and resumes nothing, now or at a later launch, and the restore says so. The prompt c11 hands an agent at launch follows the helper's rule: when c11's Application Support folder is on such a disk or behind a path another account could change, the prompt is kept in c11's own folder on the startup disk instead, and the launch works as before. A file c11 reads outside its own folders now gets the full owner and permission check on every disk. The c11 CLI that c11 sends to a Linux machine it sets up is checked against its pinned hash again as it is packed. (C11-716, C11-718)
- **c11 no longer reads or saves browser state on a disk that keeps no owners, and keeps the messages page where only you can change it.** On a disk set to ignore ownership, every file looks like your own, so the owner check c11 makes before it reads a file by path proved nothing there. `c11 browser state load`, and every other read c11 makes by path outside its own checked folders, now refuse a file on a disk that keeps no owners (FAT, exFAT, or one set to ignore ownership), and state load says why, and `c11 browser state save` refuses such a disk the same way before it gathers any cookie or storage; the waiting-check API key is not saved to such a disk either. The messages page, which c11's browser loads by its path, now follows the rule launch prompts follow: when c11's Application Support folder is on such a disk or behind a path another account could change, the page is kept in c11's own folder on the startup disk instead, and `c11 messages view` and Global Conversation View open it there. On a Mac that moved to 2.0 from c11h, the page now opens from the `c11h` folder itself rather than through the `c11` link, and a browser panel that loads the page from where an earlier run kept it (one restored from before) is sent there too. (C11-729)
- **c11 no longer changes the permissions of a folder you linked one of its folders to.** If `~/.c11`, `~/.c11-snapshots`, `~/.cmuxterm`, or the `messages` or `remote-artifacts` folder in c11's Application Support folder is a link you made, c11 set the folder it leads to owner-only the next time it wrote there, so a `~/.c11` linked to `~/Documents` left `~/Documents` closed to everyone else. c11 now writes through your link and leaves that folder, and every folder already in it, as you set them. It refuses, and writes nothing, when the folder belongs to another account, other accounts can write to it, or another account's link is on the way to it, and then reads nothing from it either: no snapshots, shutdown markers, restart notes, tmux buffers or cached downloads. On a disk that keeps no owners (FAT, exFAT, or one set to ignore ownership) c11 writes through your link and changes nothing there. The links c11's own move from c11h makes are still treated as c11's folders. (C11-715)
- **A terminal no longer stays drawn in its old place after a close collapses the area beside it.** Closing a panel so that its area collapses could leave the terminal that should fill the space drawn where it used to be, with the rest of the area blank, until a workspace switch or a window resize. It now moves into the space at once. (C11-707)
- **With "Ask which machine for new terminals" on, the machine picker asks even when every other machine's link is down.** New Terminal and agent launches skipped the picker whenever no linked machine was connected and opened on this Mac without a word, so offline the picker simply vanished. It now shows whenever another machine is linked: a machine whose link is down is listed as "Link down" and cannot be picked, and Return still takes this Mac. With no linked machine nothing changes.

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [2.0.4] - 2026-12-02

Headline: **c11 2.0.4. A mail ring c11 held back no longer leaves an agent deaf to its mail, and the lifecycle journal works on a Mac that moved to 2.0 from c11h.**

### Fixed

- **A doorbell whose Return c11 held back no longer leaves the panel's input paused.** When c11 types its mail line into an agent and then decides not to press Return, the panel's input paused, nothing lifted the pause, and the agent never heard its mail again. c11 now looks up to three times before holding the Return back, and when it still does, in a Codex or Claude Code panel it clears its own line and lifts the pause, as long as the composer still shows exactly that line and the operator has touched nothing. The mail stays unread and rings at the agent's next idle. Text anyone else typed is never touched, and a line c11 held the Return back from gets no Return later while c11 keeps running. (C11-710)
- **Mail for a paused panel says so, and rings when the pause lifts.** `c11 mailbox status`, `c11 mailbox trace` and `c11 fleet --json` report `input_paused` instead of a failed ring or a stale "line still in the composer", and Retry input or `c11 retry-input` now makes c11 look at the waiting mail at once instead of at the next message. (C11-710)
- **The lifecycle journal works on a Mac that moved to 2.0 from c11h.** While 2.0 still runs on c11h's folders, the journal never opened: `c11 agents` reported its storage unavailable, `c11 journal query` and `c11 journal export` failed, no panel had a journal state, and mail could ring an agent in the middle of a long turn. It opens now. An agent already mid-turn when you update has no journal state until that turn ends, so that one turn is not held; every turn after it is. The journal c11h kept stays where it is and is not imported. (C11-711)
- **Three more things work on a Mac that moved to 2.0 from c11h.** `c11 list-snapshots` listed nothing, although `c11 restore <id>` worked. A session-history archive named in `C11_SESSION_HISTORY_RESTORE_FILE` was ignored and the live session loaded instead. And where no agent had been launched with a prompt before the move, launching one failed with "Couldn't prepare the agent prompt". (C11-711)
- **The store folders of a Mac that moved to 2.0 from c11h are private from launch.** c11 sets its store folders to owner-only when it starts, but skipped the ones the move had turned into links, so `~/.c11h-snapshots` could stay readable by other accounts on the Mac until the next snapshot was written. At launch, c11 now follows the two links its own migration makes for these folders (`~/.c11-snapshots` and `~/.c11`), and no other link. (C11-711)

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [2.0.3] - 2026-11-30

Headline: **c11 2.0.3. Agents c11 launches get their mail without setup, the yellow reconnect bar shows only for input someone made, and a closed browser page no longer lingers on screen.**

### Changed

- **Agents c11 launches get their mail without setting anything.** An interactive Claude Code, Codex, Grok, OpenCode, Pi or omp session started through c11 (including every `launch-agent` seat) is rung when mail arrives and it is idle; before, each had to set `mailbox.delivery=stdin` itself, and a seat that skipped it sat on its replies. Plain shells and one-shot commands are never rung, and every doorbell check still applies. To opt a panel out, set `mailbox.delivery=off` (or `mailbox.doorbell=off`); a value a panel already set is kept. `mailbox status`, `get-metadata` and `fleet --json` say whether delivery is on by default or set by the panel. (C11H-445)
- **The launch note tells each agent its mail is on.** The note c11 gives an agent it launches now says that mail arrives by default and wakes the agent when it is idle, and how to take a stable address others can mail by name (`mailbox.address`). (C11H-444)
- **An agent launched with a prompt opens on `Read the file at <path>. It is your brief.`** It replaces `… and follow it exactly.` The pointer no longer tells every agent to read its brief literally; the brief itself sets how much latitude the agent has. (#955)

### Fixed

- **The yellow "Input was not sent while this terminal reconnects" bar no longer appears by itself or lingers.** After c11 relaunched, a panel could show the bar although nobody had typed there: the terminal's own automatic replies raised it, and it stayed up after the terminal was back. The bar now appears only for input someone made. One raised by a program's send clears as soon as the terminal takes input again. One raised by your own keys stays until your next input goes through, because those keys really were dropped. (C11H-443)
- **A closed browser page no longer stays drawn over the area that replaced it.** Closing a browser panel could leave its page on top of the layout: when the browser was the only panel in its area, the neighbouring area expanded underneath, but the page stayed visible until you switched workspaces and back. (#957)
- **Workspace mailbox folders no longer pile up** in `~/Library/Application Support/c11/workspaces`. A workspace closed for good takes its folder with it when the folder holds no file; tests use a temporary folder and debug or tagged builds their own (`~/Library/Application Support/c11-dev/<bundle id>/`), so neither writes the release app's; and launch no longer reads every workspace's folder (the receipt sweep first runs ten minutes in, the messages page reads the mailbox trees when someone first looks at it). A build host had 229,031 folders and took 38 s to answer its socket at launch. (C11H-439)

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [2.0.2] - 2026-11-27

Headline: **c11 2.0.2. Updating from inside the app keeps your terminals again.**

2.0.2 is 2.0.1 with one fix. 2.0.1 was pulled the evening it shipped, because updating to it from 2.0.0 stranded every terminal. What 2.0.1 brought is listed under 2.0.1 below, and all of it is in 2.0.2.

### If your terminals say Reconnecting after updating to 2.0.1

- **Update to 2.0.2** (c11 ▸ Check for Updates). Your programs kept running, and 2.0.2 reconnects to them.
- **If you can't update yet**, open Terminal.app and run `kill $(pgrep -f 'c11.app/Contents/Helpers/herdr-core serve')`. c11 reconnects within a few seconds, with your programs and screens intact.
- **Don't restart your Mac or choose End All Sessions to clear it:** both end the programs running in your terminals.

### Fixed

- **Updating c11 from inside the app no longer strands your terminals.** After 2.0.0 updated to 2.0.1, the new app could not reach the terminals the old one left running: every panel stayed on Reconnecting and new panels ended at once. c11 now hands the old version's terminal engine over to its own, and your programs keep running. (C11H-441)

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [2.0.1] - 2026-11-27

Headline: **c11 2.0.1. A panel whose session ended says so and keeps its last screen, a plain click opens c11 links, and the default theme's sidebar is plain again.**

**Pulled on 2026-11-27.** Updating from 2.0.0 to 2.0.1 stranded every terminal on Reconnecting. 2.0.2 replaces it, with everything below and the fix.

### Changed

- **A plain click opens a c11 link in a terminal.** A plain click on an OSC 8 (titled) `c11:` link now navigates in a plain shell too, not only while a program holds the mouse. The open waits one click interval (0.5 s by default), so double-click, triple-click, drag and Shift-click still select. Links of other schemes and bare URL text still need Cmd-click. A link's label is whatever the program printed: Cmd-hover shows where it really goes, and a link only ever moves you to a panel. (C11H-427)
- **The default theme's sidebar is plain again.** In Dark mode the default theme draws c11's own material and tint, as in c11 1.8, not the purple Sunset Mall gradient 2.0.0 drew behind it. A theme without its own backdrop shows the plain sidebar in both modes. Sunset Mall and Outrun Horizon stay as choices under Settings ▸ Appearance ▸ Sidebar Background, and the `c11` theme still draws Sunset Mall as its own backdrop. (C11H-438)

### Fixed

- **A panel whose session ended says so and keeps its last screen.** After End All Sessions, a panel that stayed open went black with only a cursor, and what you typed there showed nothing. It now keeps its last screen, dimmed, under a banner that says how and when the session ended (for example "Session ended (End All Sessions) at 13:51.") and that nothing typed there is sent, with **Start a new shell** and **Close**. On a panel from a linked machine, Start a new shell starts it on that machine. `c11 hc-diagnostics` reports the ended panel (`session_ended:<reason>`). (C11H-434)

### Removed

- **The `c11-debug-windows` skill.** c11 no longer ships it, and installing c11's skills removes a copy c11 installed that nobody has edited; an edited or unstamped copy stays. The Debug menu windows are unchanged. (C11H-437)

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [2.0.0] - 2026-11-22

Headline: **c11 2.0. Your terminals keep running when c11 quits, crashes or updates, they can run on other Macs you link, agents can show you what they made, and the window stays responsive under a large fleet.**

c11 2.0 is the line Stage 11 developed as c11h, a separate app built on c11 1.8.1, and it now ships under c11's own name. Your workspaces, panels and settings carry over. Ticket ids below (`C11H-<n>`) are that line's.

### Before you update

- **Quitting c11 no longer ends your terminals.** A background helper, hc, holds every terminal, so shells, agents and jobs keep running through a quit, a crash or an update, and c11 reattaches to them when it opens. A reboot still ends them. Settings ▸ General ▸ **Keep Terminals After Quit** (on by default) turns this off: then quitting ends every terminal, as in 1.x. Updates keep terminals either way. (C11H-3, C11H-4, C11H-100, C11H-267)
- **Closing a panel ends everything its terminal started**, `nohup` and background jobs included, and apps you `open` from it. In 1.x those jobs outlived the panel. The close button now says **End Session** and names what ends. (C11H-3, C11H-267)
- **The first launch after updating explains this once**, in a "What's New in c11 2.0" sheet with one short page each on terminals that outlive the app (what hc is, how to stop it, what End Session ends), terminals on other machines, and agent mail; a Mac that ran c11h reads one page on what changed instead. Help ▸ What's New in c11 2.0 reopens it. (C11H-267, C11H-335)
- **c11 2.0 sends no crash reports or analytics.** c11 1.8.1 sent them from release builds unless you turned them off in Settings. 2.0 starts neither, whatever the setting says, and Settings ▸ Data & Privacy says so. (`3304c468`, C11H-183)

### Added

- **Persistent terminals held by hc.** hc is herdr-core, an open-source terminal runtime (Apache-2.0), bundled unmodified inside c11.app; nothing else to install. **End All Sessions…** in the app menu ends every terminal on purpose, and Window ▸ hc Core shows the helper and what it holds. `c11 hc-diagnostics` reports each panel's terminal and its holder. (C11H-3, C11H-66, C11H-205)
- **Agents come back after a reboot or a lost holder.** Each saved conversation resumes once, in a fresh terminal, about 1.5 seconds apart, typed only into an idle prompt and never into a running agent. A panel that ended carries a banner saying what ended it and when, with **Resume conversation**, and a strip counts the restore ("Restored 45 of 47 agents. 2 need you."). Terminals still alive at launch simply reattach, without the "Resume previous session?" sheet. `c11 restore status` and `c11 restore run` let an agent finish a restore. (C11H-38, C11H-39, C11H-196, C11H-205)
- **A stray `kill` or `pkill` no longer silently closes an agent's panel.** The panel stays with a banner naming the signal and **Resume conversation**. When one signal ends several agents at once, the restore strip shows it once with **Resume all**, without a flag or a notification per panel. (C11H-232, C11H-235, C11H-240)
- **Terminals on other Macs, in the same window.** Settings ▸ Herder Topography ▸ **Add Machine…** (or `c11 machine link --host <ssh-target>`) links a Mac you reach over SSH. New Terminal and agent launches then ask where to run (`--on <machine>` from the CLI), and each terminal's title bar names the machine it runs on, with a name and color you choose (`c11 machine set`). (C11H-12, C11H-126, C11H-138)
- **Linux machines too.** Add Machine links an x86-64 Linux machine with systemd. c11 gets its Linux hc and CLI from the release the first time (about 75 MB, cached; https only, redirects included), or only from a folder you name with `--artifacts`, checks each against the hash the app carries, and before writing anything there checks linger and the user-service file limit, naming the command that fixes each. Its terminals start bash with the relay first on PATH. (C11H-392)
- **Agents on a linked machine work as local ones.** They set their title and status, raise flags and send and receive mail through c11's relay, each terminal with its own credential, and a Claude Code agent there gets c11's hooks. Typing into, creating or closing other panels from there is refused. Linux workspace containers can run the relay CLI too. (C11H-16, C11H-134, C11H-176, C11H-191)
- **Machines c11h linked can be linked again at once after switching from c11h.** Their running terminals stay attached, and Settings ▸ Herder Topography ▸ **Link Again…** (or `c11 machine link`) links the machine in c11's own session beside c11h's old link, so new terminals and their agents' mail work there before c11h's terminals have ended. That link is the one c11 keeps once c11h's link is removed and its terminals end. (C11H-391)
- **A workspace can name the agent that answers for it.** `c11 set-workspace-metadata captain <address>`, or a Captain line in the project's `C11.md`, names it, and a workspace group can name one for all its workspaces. The panel holding that address carries an outline, the sidebar card shows the name (hollow when no open panel holds it), and `c11 mailbox send --to-captain` reaches that panel from any panel in the workspace or group, or fails when none is named or no panel holds it. `tree --json` reports it. (C11H-289, C11H-299)
- **`c11 show <path|url>`** opens a display-only viewer beside an agent's panel, from any machine, and tells the agent whether it loaded. In a shown page, Option-click an element and type a line to mail the agent that showed it, with the element and a screenshot. A viewer opened from a linked machine is fenced: its script reaches only the files it showed, a URL shown from there runs no script, nothing in it navigates to your Mac, and a closed viewer never reopens as an ordinary panel. A page there can still send a request whose answer it cannot read (`c11 guide trust`). (C11H-228, C11H-247, C11H-353)
- **Shards (off by default).** Terminals can spread across up to eight hc sessions, so a lost holder or an output flood touches only some of them. (C11H-67)
- **Terminals a removed build left running are found and can be ended.** An hc session whose core and holder are gone (an old dev build, the c11h to c11 rename, an uninstalled build) never ends what its terminals left. `c11-core abandoned` and `c11 hc-diagnostics` list each such session with what it still runs, and `c11-core end-abandoned <session>` ends exactly those processes, chosen by hc's own record of each terminal (pid and start time), never by name. It never touches a live terminal or this build's sessions, and never runs on its own. (C11H-352)
- **A compact sidebar.** Once full workspace cards would scroll, each becomes a two-line card with its agents' marks and an info button that pins a larger summary. Settings ▸ Sidebar Density pins Cards or Compact. (C11H-221)
- **Emoji icons for groups and workspaces.** A group's **Icon…** and a workspace's new **Set Icon…** open one emoji picker: click an emoji, search by name or type any emoji, or open Emoji & Symbols. A workspace card draws its icon before the name. Saved SF Symbol group icons keep drawing, and `c11 workspace-group set-icon` and `c11 set-workspace-icon` take an emoji or a symbol name. (C11H-343)
- **The Chaos Wizard.** In Tiles, the Chaos button draws two wild commissions and starts an agent on each in a new `Chaos HH:MM` workspace; `c11 chaos draw|cast` drives it. (C11H-199)
- **`launch-agent --split right|down|left|up`** puts the agent in a new area beside the target instead of a new panel inside it. (C11H-199)
- **Windows can be named, themed and placed.** `c11 window name`, `c11 window move`, `c11 display list` and a per-window theme (`c11 themes set <name> --window <ref>`). Drag a workspace card or a panel's tab into another window to move it; terminals keep running. (C11H-197, C11H-207)
- **A Done button.** A finished turn whose last message says `Needs you: nothing` leaves Waiting and is counted by a grey Done button under it; visiting the panel clears it. Settings ▸ Agents ▸ Waiting check. (C11H-261)
- **Panels record where they came from**: the panel that launched them and when, or that c11 created them at launch. (C11H-260)
- **A mouse's back and forward buttons work in c11, however they arrive.** Side buttons 3 and 4, and ⌘[ / ⌘] (what Karabiner or Logi Options+ often turn them into), go back and forward in the browser or markdown panel under the pointer, else the focused one, without moving focus. A ⌘[ / ⌘] binding of your own still wins, and with no browser or markdown panel under the pointer or focused the key passes through.

### Changed

- **State colours: working is yellow, waiting is white, done stays gray.** Working agents' marks are now the yellow that used to mean waiting. Waiting agents, the Waiting button, waiting counts and the titlebar's unread badge are white; on light chrome the marks, counts and badge turn near-black, and the Waiting button stays white with a dark edge. Done and idle stay gray. A theme's `[states]` still sets its own. (C11H-344)
- **Flags break through.** A flag posts a time-sensitive alert with its own sound at every notification level until it is lowered; routine notifications follow a new dial (Silent, Quiet, Normal, Chatty; `c11 notify-level`). Flag kinds take eight colors, and each kind gets its own sidebar button. (C11H-223, C11H-224, C11H-246)
- **Attention jumps land on the flagged panel**, and a setting orders waiting and flagged agents. (C11H-262)
- **Mail survives a relaunch**: idle agents are rung once c11 is back, queued mail is not repeated, and a turn that ends in an API error rings the waiting mail. (C11H-184, C11H-237)
- **c11 stays responsive under a large fleet.** Work that held the main thread under about 70 agent panels moved off it, hidden terminals release their GPU memory, and terminals in hidden workspaces or on a locked screen start without drawing. `c11 events tail --filter type=main.stall` records every stall. (C11H-112, C11H-238, C11H-255)
- **Idle shells stop costing CPU.** The shell integration's per-panel watchers (the git branch watch while a command runs, the pull request poll at a prompt) no longer start a process every second. Between pull request checks a zsh panel's watcher now starts none, where it started two or three a second, and a bash one about two a minute. In a zsh whose setup never loaded `zsh/datetime`, a wedged pull request check is now timed out. (C11H-347)
- **Themes.** A new theme set with live previews in Settings, Interface Size first, and JetBrains Mono bundled. (C11H-142, C11H-168, C11H-187)
- **Text across the top of the window is larger by default** (1.30×); Compact and smaller Custom scales are kept. The sidebar can be 620 pt wide, so Large shows three tile columns. (`51cc9154`, C11H-199)
- **The quit sheet is red and counts what quitting affects.** (`9829286a`, `257d48b2`)
- **`config launch` records the calling panel as the new panel's parent** and takes `--delegated`. (C11H-236)
- **The welcome terminal of a fresh install starts `claude` with its normal permission prompts.** (C11H-130)
- **Claude Code agents get mail through the typed doorbell by default.** 1.8's delivery straight into the agent's turn arrived through Claude Code's own session inbox, which adds a permission notice of about 120 tokens to every turn. It is now opt-in per launch: set `C11_CLAUDE_NATIVE_MAIL=1` in the terminal or pass it with `launch-agent --env`. By default a Claude agent gets the `c11 mail waiting` line and its turn-end drain. (`90c098e6`)
- **The `claude` wrapper writes its hooks file into a fresh private folder**, never under a name another user could guess and point elsewhere. (C11H-354)
- **A program in a terminal can no longer read your clipboard unless you allow it.** An OSC 52 clipboard read, from a local terminal, a linked machine or a host behind `ssh`, now gets an empty reply, and the clipboard is not read. To let programs read it, set `clipboard-read = allow` in your Ghostty config; even then, an image-only clipboard answers empty. Under `clipboard-write = ask`, an OSC 52 write is refused, because c11 has no clipboard prompt. Pasting is unchanged. (C11H-372)
- **Files reach a terminal on another machine only when you send them from outside c11.** Dropping files from Finder onto a terminal on a linked machine now asks before sending (Send or Cancel), and every such drop is recorded in `c11 machine audit` (`file_transfer`). A file dragged from inside c11, such as the titlebar's folder icon or a web view, is not sent there, and the titlebar offers no folder icon for a directory a linked machine reported. Drops onto terminals on this Mac are unchanged. (C11H-363)
- **Kitty graphics in c11's terminals take only images sent inline.** A program can no longer have c11 load an image from a file, temporary file or shared memory on this Mac; it gets one refusal whatever the path, and tools such as `kitten icat` fall back to sending the image inline. (C11H-363)
- **A status pill's link opens only a c11 panel link or a web page.** A markdown pill (`c11 set-status --format markdown`) can be written by any agent, including one on a linked machine, so a `file:`, `ssh:`, Settings or app link in it now opens nothing on click. (C11H-365)
- **A snapshot restores a linked machine's terminal on that machine,** and never types a resume line for it; a resume line never types a folder holding a control byte. A file saved from a `data:` link or image carries macOS's download mark, so Gatekeeper checks it when opened. (C11H-365)
- **The c11 skill is shorter**: a card with what an agent needs at launch, and `c11 guide <page>` for the rest. It now covers persistence, other machines and `c11 show` (`c11 guide persistence`). (`30ce02da`, C11H-269)
- **c11 refuses a linked machine whose core id is missing, matches this Mac's, or is shared with another link.** One far core linked under two names (for example its LAN and tailnet addresses) now refuses both, and their terminals leave c11 until you remove one in Settings ▸ Herder Topography. (C11H-359)
- **A workspace group's header is a section label, not a card.** No folder icon (an icon you set still shows), a smaller name on a tab with a rule in the group's color, and one chip with the Captain mark, the pin and one attention count. In a narrow sidebar the name comes first: the pin, the count's glyph, the icon and the Captain mark give way in that order, and the full name is the tooltip. Selecting a member or raising a flag moves nothing in the row. (C11H-410)

### Fixed

- **Closing the panel that opened c11 no longer quits c11.** If you reopened c11 with `open -a` from one of its own terminals, closing that panel later ended c11 (its terminals kept running). c11 now drops that terminal's marks when it starts, and an End Session that would still reach a running c11 waits, with an **End held** notice, until it can end that terminal alone. (C11H-415, C11H-417)
- **Closed browser panels free their memory.** Every closed browser panel, `c11 show` viewers included, kept its page's script handlers and content controller alive for the rest of the session; they are now released when the last view using them closes. (C11H-390)

### Removed

- **Settings no longer offers Workspace Color Indicator, the workspace color palette editor or the sidebar tint controls.** Saved values still apply, and an agent can still change them. Saved per-appearance tints are ignored, and a Ghostty `sidebar-background = light:X,dark:Y` applies one color. (`51cc9154`)
- **c11 installs only its own skills** (`c11`, `c11-browser`, `c11-markdown`, `c11-debug-windows`, `c11-computer-use`, `c11-fanout`). Stage 11's workflow skills (Tone, Chord, Sounding, Resonance, distribution, venture-partner, lattice-orchestrator) no longer ship in the app; copies already installed stay where they are.

### Known limits

- **Link only machines you trust.** On a linked machine, any process running as your user can type into, read and end the terminals hc holds there. (C11H-71, C11H-176)
- **A panel's input can pause** if a write is cut off mid-send; `c11 retry-input --panel <ref>` resumes it and never resends. (C11H-124)
- **On another machine**, an agent cannot capture its runtime for conversation resume yet. (C11H-74)

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.8.1] - 2026-11-04

Headline: **c11 1.8.1. The conversation web draws who talks to whom across c11, every terminal panel has its mailbox, mail reaches Claude Code agents that started while c11 was busy, and only release builds send telemetry.**

### Added

- **The conversation web shows who talks to whom across all of c11.** The messages page (`c11 messages view`) now opens on a Web view: every panel that sent or received a message is a node, grouped by workspace, and each direction of a conversation is an edge, solid for mail, dashed for `c11 send`, orange for the last 15 minutes. Scope it to the whole c11, one workspace, or one panel and its peers; click an edge to read the thread, or a panel to see its peers and jump to it. A Since slider reaches back from 10 minutes to 30 days, Open now draws every open terminal, hovering a panel shows its title, subtitle and peers, and plain-English summaries say what each panel and conversation did. Panels keep their names after they close and stay where they are drawn when the page refreshes. The timeline moved to the page's Traffic view. Each panel's mailbox drawer has a **Global Conversation View** link that opens the web centred on that panel. ([#918](https://github.com/Stage-11-Agentics/c11/pull/918), [#919](https://github.com/Stage-11-Agentics/c11/pull/919), [#920](https://github.com/Stage-11-Agentics/c11/pull/920), [#922](https://github.com/Stage-11-Agentics/c11/pull/922))

### Changed

- **Every terminal panel shows its mailbox.** The mailbox cell in the bar under each terminal panel now shows from the start, before any mail arrives and whether or not an agent is running, so a new agent's mailbox drawer and its Global Conversation View link are always reachable. The bar no longer appears or shifts the terminal when the first mail lands. Browser and markdown panels show the cell once they have mail. ([#921](https://github.com/Stage-11-Agentics/c11/pull/921))
- **Only release builds send crash reports and analytics.** Sentry and PostHog now start only in the production app and the nightly build, which reports as its own environment. Staging, tagged Debug and every other build of c11 start neither, whatever the setting says, and log one line saying telemetry is off. Turning telemetry off in Settings still wins everywhere. ([#897](https://github.com/Stage-11-Agentics/c11/pull/897))

### Fixed

- **Mail reaches a Claude Code agent that started while c11 was busy.** When c11 was slow to answer at launch, a Claude Code panel could miss its start-up hook and stay unconnected for its whole session, so mail to it waited forever for an idle prompt c11 never saw. The start-up hook now waits up to 2 seconds for c11, and a panel that still misses it connects from Claude's next hook. When no agent is connected, `c11 mailbox status` now says c11 cannot ring the panel and the mail stays in its inbox, instead of waiting without end. ([#915](https://github.com/Stage-11-Agentics/c11/pull/915))
- **A usage limit shows on the panel whichever way it arrives.** When Claude Code's StopFailure arrived before the limit was read from the transcript, the panel showed a generic provider error; it now shows the usage limit, announced once. A limit hit right after you approved a tool no longer replaces the permission prompt: the limit shows beside it, and the panel moves to the limit when the turn ends. ([#898](https://github.com/Stage-11-Agentics/c11/pull/898))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.8.0] - 2026-11-02

Headline: **c11 1.8.0. Claude Code agents read their mail in the turn it arrives, and switching workspaces from the sidebar can no longer freeze c11.**

### Changed

- **Claude Code agents read their mail in the turn it arrives.** A waiting agent's next turn now holds the message itself, with sender, topic and body, already marked read, so it no longer spends a request running `c11 mailbox recv`. Each message is a short block with the sender, the topic, a six-character id that `--in-reply-to` accepts, and the local time it was sent. Several waiting messages arrive together in one turn, oldest first, and Claude's turn-end mail uses the same blocks. Other harnesses keep their doorbell line. ([#908](https://github.com/Stage-11-Agentics/c11/pull/908), [#911](https://github.com/Stage-11-Agentics/c11/pull/911))
- **The c11 skill asks agents to send mail only when it is needed.** Every message wakes its reader for a full-context model request, so agents now skip acknowledgements, progress pings and replies to reports that ask nothing, and send one short message instead of several. ([#914](https://github.com/Stage-11-Agentics/c11/pull/914))
- **The workspace frame's corners are square beside the sidebar and titlebar.** The gold workspace frame now rounds only the corners that sit on a window corner, so its curve no longer cuts across the selected tab. ([#896](https://github.com/Stage-11-Agentics/c11/pull/896))

### Fixed

- **Switching workspaces from the sidebar no longer freezes c11.** When the workspace cards nearly filled the sidebar, clicking a card could leave c11 spinning with a beach ball until it was force-quit, because the sidebar kept re-measuring cards it had not drawn yet. The sidebar now measures every card exactly, in both the one-column list and Tiles, and cards keep their natural height when only a few workspaces are open. ([#909](https://github.com/Stage-11-Agentics/c11/pull/909))
- **Mail to a resumed Claude Code session no longer rings twice.** A session resumed from another folder took its mail, but c11 did not see that and typed the doorbell as well. A message that reaches a running turn is now recognized the same way. ([#908](https://github.com/Stage-11-Agentics/c11/pull/908))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.7.9] - 2026-11-01

Headline: **c11 1.7.9. The sidebar button steps through one, two and three columns, resumed agents learn that c11 restarted, the outside-link prompt takes Return and Escape from another app, and commands refuse a target that no longer exists.**

### Added

- **Resumed agents are told that c11 restarted.** After a relaunch, each agent c11 resumes gets one mailbox notice at its first idle prompt. It says when c11 restarted, how many of the agent's background jobs ended (counted at quit, left out after a crash), and that its background shells, watchers and monitors are gone and short refs have renumbered, so it should re-arm what it depends on and use UUIDs. A second relaunch replaces a notice that is still unread. A new `app.relaunched` event lists the previous run's short refs beside their UUIDs. ([#884](https://github.com/Stage-11-Agentics/c11/pull/884))
- **Grok gets its mail without a line typed into its prompt.** In a c11 terminal, Grok Build now receives the mail invitation through a private Grok leader that c11 starts for that panel, the way Claude Code, OpenCode, Pi and omp already get theirs, so a half-typed draft stays as it was. c11 stops that leader when Grok exits. After `/new` or `/resume`, the typed doorbell is used until Grok restarts; a `--sandbox` or `--continue` launch, or a Grok without leader mode, uses the typed doorbell throughout. Set `C11_GROK_NATIVE_MAIL_DISABLED=1` to keep the typed doorbell. ([#876](https://github.com/Stage-11-Agentics/c11/pull/876))

### Changed

- **The sidebar button steps through column counts.** Clicking the titlebar sidebar button now goes from hidden to one column, two columns, three columns and back to hidden, setting the width each step needs. Counts the window is too narrow for are skipped. Right-click the button to pick Hide Sidebar, 1 Column, 2 Columns or 3 Columns; a checkmark shows the current choice, and a width you dragged is kept when it already shows that count. The button now acts on its own window's sidebar. The Toggle Sidebar shortcut, View menu item and command palette entry still only hide and show. ([#885](https://github.com/Stage-11-Agentics/c11/pull/885))
- **Waiting and Flagged sit side by side in Tiles.** When the sidebar is wide enough for two columns, the footer's Waiting Agent button fills the left column and Flagged Agents the right, lined up with the cards above. With three columns the third stays empty. The Flagged slot keeps its place while nothing is flagged, so Waiting never moves. A one-column sidebar still stacks the two buttons. ([#886](https://github.com/Stage-11-Agentics/c11/pull/886))
- **CLI help names the `C11_*` variables.** Subcommand help shows `$C11_WORKSPACE_ID`, `$C11_PANEL_ID` and the other `C11_*` defaults in place of the old `CMUX_*` names. The CLI already read the `C11_*` names first. ([#888](https://github.com/Stage-11-Agentics/c11/pull/888))

### Fixed

- **`--json` and `--id-format` work after a command's own flags.** `c11 new-workspace --title X --json`, `c11 mailbox recv --json` and a trailing `--id-format <format>` on commands such as `tree` and `list-workspaces` now behave the same as the flag placed before the command, instead of failing with an unknown-flag error. Text you pass through, such as `respawn-pane`'s command or words after `--`, still reaches the command unchanged. ([#883](https://github.com/Stage-11-Agentics/c11/pull/883))
- **A target that no longer exists is refused.** A command given a `--window`, `--workspace`, `--area` or `--panel` that names nothing, such as a short ref from before c11 restarted or an unknown UUID, now fails with `not_found` and changes nothing. Before, many commands quietly used the selected workspace or the focused panel instead. Leaving the flag off still uses them. ([#891](https://github.com/Stage-11-Agentics/c11/pull/891))
- **A stale divider line no longer stays over a workspace.** After a split closed, a thin gold line could stay painted where its divider had been until you opened a browser workspace. c11 now repaints that layer when an area splits, closes or resizes and when you switch workspaces. The event journal records `area.split` and `area.closed` with the areas' frames. ([#890](https://github.com/Stage-11-Agentics/c11/pull/890))
- **Mermaid pie and Gantt charts use the theme's colors** in light and dark, so slices, legends and task names stay readable. Before, Gantt task names in the dark theme were nearly invisible. ([#887](https://github.com/Stage-11-Agentics/c11/pull/887))
- **A Cmd-click no longer says a live panel is gone.** A Cmd-click that reached a window that was not in front, or a hidden view, showed "That panel or workspace is no longer available" although the target was fine. c11 still ignores that click, now without the notice. ([#887](https://github.com/Stage-11-Agentics/c11/pull/887))
- **The update popover stops offering Restart Now once c11 is quitting to install.** It reads "Installing…" instead, because a restart can no longer be requested at that point. An automatic install still restarts c11. ([#887](https://github.com/Stage-11-Agentics/c11/pull/887))
- **Sidebar cards stop refreshing for nothing.** A workspace with a plain terminal no longer redraws its sidebar card on every 10-second agent check when nothing about it changed. ([#887](https://github.com/Stage-11-Agentics/c11/pull/887))
- **`c11 mailbox send` explains a missing caller.** When `C11_PANEL_ID` is unset or is not a panel UUID, `mailbox send` and the other commands that need the calling panel stop with one translated message that says so and suggests `--from <panel>`. ([#888](https://github.com/Stage-11-Agentics/c11/pull/888))
- **`c11 link` errors are fully translated.** An invalid, ambiguous or unavailable panel or workspace target now reads as one whole sentence in every language c11 ships, instead of a translation with the English word "panel" or "workspace" spliced in. English output is unchanged. ([#888](https://github.com/Stage-11-Agentics/c11/pull/888))

### Security

- **The outside-link prompt takes Return and Escape when the link came from another app.** When a `c11://` link opened from another app asks for confirmation, Return, Enter, Escape, Command-W and Command-period now cancel it without bringing c11 forward, and focus goes back to that app. A held key cancels once and never reaches the window behind; every other key does nothing. With c11 in front the prompt stays click-only, so your typing keeps going to the terminal. Confirm still takes a click. ([#882](https://github.com/Stage-11-Agentics/c11/pull/882))
- **Sites Allowed to Open Apps accepts IPv6 addresses.** An IPv6 site is written in brackets, such as `http://[::1]:8080`, and the editor and the check now agree on it. A line an earlier build saved without brackets (`http://::1:8080 vnc`) no longer matches, so that site asks again, and the editor marks the line invalid until you remove it. ([#887](https://github.com/Stage-11-Agentics/c11/pull/887))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.7.8] - 2026-11-01

Headline: **c11 1.7.8. The mailbox drawer shows how long mail waited before an agent took it and jumps from a sender's name to that conversation, the workspace menu is shorter, and Markdown panels keep their place inside lists, callouts and footnotes.**

### Added

- **Pickup wait in the mailbox drawer's Insights.** Insights now shows how long received mail waited before the agent took it, over the last 14 days: the median, the 90th percentile, the slowest wait, the number of messages taken, a five-step spread from under a minute to over two hours, and the median for the four busiest senders. It follows whatever filter you have chosen. Mail taken before 1.7.5 has no record and is counted separately. ([#867](https://github.com/Stage-11-Agentics/c11/pull/867))
- **A sender's name opens that conversation.** In the mailbox drawer, click a sender on a Received card, a sender in an Insights message, or a recipient on a Sent card to open your conversation with that panel in the Conversations tab, placed at its first unread message. An Insights sender or recipient filter also offers Open conversation. ([#867](https://github.com/Stage-11-Agentics/c11/pull/867))

### Changed

- **The workspace right-click menu is shorter and regrouped.** Pin, Rename, Workspace Root and Close come first; then Color and Move to Group; then Move to Window and, on SSH workspaces, the SSH actions; then Hibernate, Mark as Read or Unread, and Copy Link. Move Up, Move Down and Move to Top leave the menu; dragging, the command palette, shortcuts and the CLI still reorder workspaces. ([#870](https://github.com/Stage-11-Agentics/c11/pull/870))
- **Saving an empty name in Rename Workspace restores the automatic name.** The field shows the automatic name as its placeholder and says that an empty name uses it, so Remove Custom Workspace Name leaves the menu. Renaming a workspace without typing no longer fixes "Workspace N" as a custom name. ([#870](https://github.com/Stage-11-Agentics/c11/pull/870))

### Fixed

- **The gold workspace frame follows the window's rounded corners.** On macOS 26 the frame tapered away at the window's bottom corners; it now curves with the window's real corner radius. ([#875](https://github.com/Stage-11-Agentics/c11/pull/875))
- **Markdown panels keep line positions right inside lists, callouts, footnotes, setext headings, tables and image lines.** Scrolling to a line, the visible-lines report and restoring your reading position now land on the right line in those blocks. Indented code blocks no longer sit one line off. ([#871](https://github.com/Stage-11-Agentics/c11/pull/871))
- **Insights previews no longer link a cut-off URL.** A link that the preview cuts short shows as plain text; the full message keeps its links. ([#874](https://github.com/Stage-11-Agentics/c11/pull/874))

### Security

- **The confirmation for an outside `c11://` link puts Cancel on the right**, where a habitual click lands; Confirm still needs a fresh click after its short delay. ([#874](https://github.com/Stage-11-Agentics/c11/pull/874))
- **Settings > Browser > Sites Allowed to Open Apps saves only when you click Save**, like the plain HTTP list beside it. A line that can never match is named in red and keeps Save off instead of being dropped, and closing Settings discards unsaved edits. ([#874](https://github.com/Stage-11-Agentics/c11/pull/874))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.7.7] - 2026-11-01

Headline: **c11 1.7.7. c11 brings back your previous session at launch without asking, the mailbox drawer gains a Conversations tab and clickable links, and a web page must ask before it opens another app.**

### Added

- **Conversations in the mailbox drawer.** A Conversations tab, beside Received, Sent and Insights, lists every panel this one has exchanged mail with, newest first. Open one to read the whole exchange in time order: their messages on the left, yours on the right, each of yours marked with whether it was taken. Mail without a sender stamp keeps its own row instead of being merged by name. The tab only reads; nothing is sent, claimed or deleted. ([#861](https://github.com/Stage-11-Agentics/c11/pull/861))
- **Links in mail are clickable in the mailbox drawer.** A mail body that carries `[Title](c11://panel/<id>)` now shows "Title" as a link, and a bare `c11://panel/<id>` or `c11://workspace/<id>` URL is a link too. Clicking one takes you to that panel the same way a link in a Markdown panel does, and closes the drawer. A closed or malformed target shows a notice over the drawer. `http` and `https` links open in your browser; every other scheme stays plain text. ([#859](https://github.com/Stage-11-Agentics/c11/pull/859))
- **A close button on the mailbox drawer.** An × at the drawer's top right closes it; a second click on the envelope still works. ([#855](https://github.com/Stage-11-Agentics/c11/pull/855))

### Changed

- **c11 resumes your previous session by default.** Launch no longer asks "Resume previous session?"; every workspace from your last session comes back. Settings > General > On Launch chooses between resuming the previous session, asking which workspaces to resume, or starting fresh. Hold Option while c11 starts to pick workspaces for that launch only. ([#856](https://github.com/Stage-11-Agentics/c11/pull/856))
- **Agent launches no longer carry a mission prompt.** A workspace with a `C11.md` still shows its mission on the sidebar card and still passes the file to agents through `C11_MISSION_FILE`, but c11 no longer adds "read the mission" to the launch prompt. A launch with no task opens a plain session again, and a task arrives exactly as written. The c11 skill now tells agents to read the mission when their task concerns the project, not at every launch. ([#854](https://github.com/Stage-11-Agentics/c11/pull/854))
- **Tiles show the full workspace card.** A sidebar wide enough for two or more columns now draws every workspace as the same full card a one-column sidebar shows, with its mission line, agent census and marks, the details your sidebar settings turn on, and the agent rail. The compact tile and its hover preview are gone. Cards in one row stretch to the tallest card, so their edges line up. ([#858](https://github.com/Stage-11-Agentics/c11/pull/858))
- **The subtitle bar shows its chevron only when there is more to see**: when the subtitle is cut off, or when an expanded subtitle runs past one line. A subtitle that fits shows no chevron, and nothing in the bar moves when it appears. ([#855](https://github.com/Stage-11-Agentics/c11/pull/855))

### Fixed

- **New mail reaches agents that never report a finished turn.** Some agents never tell c11 when a turn ends, so after the first doorbell their later mail could sit unread for hours. c11 now rings such a panel again for new mail 5 minutes after its last ring, and still waits for drafts, questions and the other usual holds. ([#850](https://github.com/Stage-11-Agentics/c11/pull/850))
- **OpenCode 2 mail is offered again after 60 seconds.** When a mail invitation to OpenCode 2 failed without a clear answer and its connection never came back, the message waited with no doorbell until c11 restarted. c11 now offers it the ordinary way after 60 seconds. ([#857](https://github.com/Stage-11-Agentics/c11/pull/857))
- **The CLI's invalid panel error is translated** into all six languages c11 ships. ([#859](https://github.com/Stage-11-Agentics/c11/pull/859))

### Security

- **A web page asks before it opens another app.** When a page in a browser panel tries to open a non-web link, such as `smb:`, `vnc:`, `ssh:` or an app's own scheme, c11 asks first, naming the site, the app and the link. Cancel opens nothing; Open has no keyboard shortcut, so a page cannot time a keystroke into it. "Always allow" remembers that site and link type, and Settings > Browser > Sites Allowed to Open Apps lists them so you can remove one. A panel you can't see is never prompted, and repeated requests are dropped rather than queued. `mailto:` links, and app links an agent or you open with c11's own browser commands, open as before. ([#860](https://github.com/Stage-11-Agentics/c11/pull/860))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.7.6] - 2026-11-01

Headline: **c11 1.7.6. A `c11://` link clicked in another app now opens in c11, after a confirmation that names the panel or workspace it leads to, and restored OpenCode panels ring for mail right after a restart.**

### Added

- **`c11://` links work from other apps.** Click a `c11://panel/<id>` or `c11://workspace/<id>` link in a chat app, a document or a web page outside c11, and c11 asks you to confirm, naming the panel or workspace it leads to. Confirm takes you there; Cancel leaves everything as it was. A closed, unknown or malformed target shows a notice instead. Links inside c11 work as before, with no prompt. ([#843](https://github.com/Stage-11-Agentics/c11/pull/843))

### Fixed

- **Restored OpenCode panels ring for new mail right away.** After c11 restarts, a restored OpenCode panel now rings for new mail within a second, instead of up to 20 seconds while c11 still took it for a plain shell. ([#848](https://github.com/Stage-11-Agentics/c11/pull/848))

### Security

- **Outside links can only take you to a panel or workspace that already exists, and only after you confirm.** They cannot create panels, type text, run commands, close anything or carry a path or other parameter. The prompt accepts only a fresh click on its button after a short delay, so a click already in progress, a double-click or a parked pointer cannot confirm it; moving or hiding the prompt, or changing Space, cancels it. One request is shown at a time, and a burst of links never queues. Only the released c11 app registers `c11://` with macOS; development and staging copies do not. ([#843](https://github.com/Stage-11-Agentics/c11/pull/843))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.7.5] - 2026-11-01

Headline: **c11 1.7.5. Back and Forward arrows in the titlebar retrace your jumps between panels, `c11 conversation find` brings back any past Claude or Codex session, and every message gets a receipt that says whether it arrived and was read. This is the first release for Apple silicon only.**

### Added

- **Back and Forward in the titlebar.** Two arrows beside the titlebar step back and forward through the panels you visited, the same history as the History menu. A jump by link, Feed or notification records where you left from, so Back returns there even after a quick glance. History Back and Forward now default to Option-Command-[ and Option-Command-]; shortcuts you already set are kept. ([#836](https://github.com/Stage-11-Agentics/c11/pull/836))
- **Find past Claude and Codex sessions.** `c11 conversation find [query]` searches this Mac's Claude Code and Codex sessions by title, folder and your prompts, including sessions started outside c11. A session still running in a panel is listed with its `c11://` link, so one Cmd-click takes you there; `--open` resumes an idle one in a new panel in its folder. `-a` also searches the full transcript text. The search runs in the CLI, so your queries and prompt text never reach the app or its event log. ([#837](https://github.com/Stage-11-Agentics/c11/pull/837))
- **Mail receipts.** `c11 mailbox status <id>` shows, for each recipient, when a message was sent, whether it was delivered, held behind a draft or question, or still pending, and whether the recipient read it, all in local time. It reads files only, so it works while c11 is closed. `c11 fleet --json` also reports each agent's unread mail and how long the oldest has waited. ([#840](https://github.com/Stage-11-Agentics/c11/pull/840))
- **Mailbox Insights.** The mailbox drawer gains an Insights tab beside Received and Sent: totals, mail per hour and per day, top senders and topics, and who this panel wrote to. Click any sender, topic, bar or recipient to narrow everything to that slice and list its newest 50 messages; filters stack and clear with one click. The mailbox cell shows exact counts up to 99999 instead of stopping at 99+. ([#831](https://github.com/Stage-11-Agentics/c11/pull/831), [#839](https://github.com/Stage-11-Agentics/c11/pull/839))
- **Workspace missions from `C11.md`.** A `C11.md` at a workspace's root supplies its mission: the first sentence shows on the sidebar card, the full paragraph on hover, and edits appear within a few seconds. Agents launched in that workspace receive the file through `C11_MISSION_FILE` and a pointer in their launch prompt. c11 only reads the file. ([#835](https://github.com/Stage-11-Agentics/c11/pull/835))
- **Claude usage limits are visible.** When a Claude Code turn stops on a monthly spend limit or the five-hour session limit, its panel mark turns red with a tooltip naming the limit, Feed lists it as an error, and mail traces say the recipient is at its limit. The mark clears after the next successful turn. ([#834](https://github.com/Stage-11-Agentics/c11/pull/834))
- **Supervisor events.** An agent watching other agents can follow `c11 events tail --follow --filter supervisor` and read each panel's `supervisor` metadata to see when an agent is waiting on a permission or a choice, was interrupted, or has stalled. ([#832](https://github.com/Stage-11-Agentics/c11/pull/832))
- **One read for the whole fleet.** `c11 fleet --json` returns every live agent across all windows and workspaces in one request, with identity, attention, lifecycle, cache, lineage and mailbox state. Plain `c11 fleet` prints a short table. It never changes what you are looking at. ([#830](https://github.com/Stage-11-Agentics/c11/pull/830))

### Changed

- **The sidebar picks Tiles by width alone.** It shows two columns of tiles as soon as it is wide enough for them (324 pt at the standard scale) and cards when narrower, live while you drag its edge. The Double Wide button and View > Sidebar > Double Wide are gone, and older saved windows open at their saved width. ([#846](https://github.com/Stage-11-Agentics/c11/pull/846))
- **The titlebar controls sit on one solid backdrop.** The sidebar, notifications, new workspace, Back and Forward buttons at the top left read as one group, apart from the titlebar, in light and dark themes. ([#846](https://github.com/Stage-11-Agentics/c11/pull/846))
- **A held message says why.** When a draft holds the mail doorbell, `c11 mailbox trace` and `c11 mailbox tail` print a plain line such as `held: recipient has a draft`, and the mailbox cell and drawer say how many messages are waiting behind it. A question or an unreadable prompt is named as such. ([#833](https://github.com/Stage-11-Agentics/c11/pull/833))
- **The update button says Restart to Update** when an update is downloaded and waiting for c11 to quit, and clicking it restarts. It used to read "Installing…" with nothing to click. ([#825](https://github.com/Stage-11-Agentics/c11/pull/825))
- **A missed Claude mail invitation is recorded.** When Claude does not confirm a mail invitation in time, c11 logs one `mailbox.native_unconfirmed` event naming the panel and session, without message text. ([#819](https://github.com/Stage-11-Agentics/c11/pull/819))

### Fixed

- **Updating no longer hangs when a quit confirmation is open.** A restart for an update answers a pending Quit dialog itself, and c11's CLI keeps working until the app actually quits. ([#827](https://github.com/Stage-11-Agentics/c11/pull/827))
- **Mail reaches an OpenCode session shown in two panels.** Both panels deliver to the panel that owns the session, which says so, and `mailbox recv --ack` from either view reads it. `mailbox send` names the actual recipient. ([#838](https://github.com/Stage-11-Agentics/c11/pull/838))
- **`c11 identify` finds the calling panel when no window is active.** It used to return no caller in that case. ([#829](https://github.com/Stage-11-Agentics/c11/pull/829))

### Removed

- **Intel Macs.** c11 now requires a Mac with Apple silicon; 1.7.0 is the last release for Intel Macs. Intel Macs on 1.x stay on 1.7.0: the updater does not offer them newer releases, and Homebrew installs 1.7.0 there. To run a newer c11 on an Intel Mac, build it from source. Any Mac still on a 0.x version sees this release as an information-only update with a download link, not an install; on Apple silicon, download it from the release page. ([#814](https://github.com/Stage-11-Agentics/c11/pull/814))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.7.0] - 2026-10-31

Headline: **c11 1.7.0. The sidebar can go double wide as Tiles: compact workspace tiles packed into columns, so a whole fleet fits on one screen, with the full card a hover away.**

### Added

- **Tiles: a double-wide sidebar.** Turn it on with the new glyph in the sidebar header (left of the bell) or View > Sidebar > Double Wide, or drag the sidebar edge past 300 pt from a narrower sidebar. Workspaces become fixed-height tiles packed left to right in as many columns as fit, each showing its title, WS number, agent marks, census or flag reason, and the agent rail. Hover a tile to see its full card, whose rows stay clickable; Escape or moving away closes it. Narrowing the window keeps Tiles on with fewer columns, and turning it off restores your previous width. The setting is per window and survives a restart; a sidebar already 300 pt or wider stays as cards when you drag it. Selection, reordering, folders, context menus, flashes and panel links work on tiles as on cards. Agents can read the mode with `c11 sidebar-state --json`. ([#809](https://github.com/Stage-11-Agentics/c11/pull/809))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.6.0] - 2026-10-31

Headline: **c11 1.6.0. Panels and workspaces get clickable `c11://` links that jump straight to the panel, take the keyboard and flash it, from a terminal, a markdown note or a local web page. Flags can carry a named kind, mail keeps ringing after a panel moves, and the browser closes several ways a web page could reach local files or link one profile to another.**

### Added

- **Clickable links to panels and workspaces.** `c11://panel/<id>` and `c11://workspace/<id>` jump to the destination across workspaces and windows, reveal its area, give the panel the keyboard and flash it. A workspace link keeps that workspace's focused panel. ([#798](https://github.com/Stage-11-Agentics/c11/pull/798), [#801](https://github.com/Stage-11-Agentics/c11/pull/801))
  - In a terminal, Cmd-click a bare `c11://` URL or a titled OSC 8 link. Cmd-hover shows the real destination's panel title and workspace, whatever the link's label says. ([#797](https://github.com/Stage-11-Agentics/c11/pull/797), [#801](https://github.com/Stage-11-Agentics/c11/pull/801))
  - In markdown panels and local browser pages (`file://` or `localhost`), a plain click or Return opens the link. Other sites, frames, scripts and popups cannot trigger one, and a closed or invalid target shows a small notice instead of opening anything. ([#798](https://github.com/Stage-11-Agentics/c11/pull/798))
  - `c11 link --panel <ref>` and `c11 link --workspace <ref>` print a link from live inventory as a URL, Markdown, OSC 8 or JSON, titled with the destination's name. Copy Link in a panel's tab menu and a workspace's sidebar menu copies the URL. `c11 capabilities --json` advertises `links.panel` and `links.terminal`. ([#800](https://github.com/Stage-11-Agentics/c11/pull/800), [#801](https://github.com/Stage-11-Agentics/c11/pull/801))
- **Named flag kinds.** A flag can carry a registered kind with its own name, color and emoji: `chief-of-staff` (green) and `merge-issue` (red) are built in and editable. Manage kinds in Settings or with `c11 flag-kind`, and raise one with `c11 raise-flag --kind <id>`. A flag without a kind stays the familiar violet one. ([#793](https://github.com/Stage-11-Agentics/c11/pull/793))

### Changed

- **CLI commands return faster.** Each socket reply is read the moment its line ends, instead of waiting another 120 ms; commands that check capabilities first saved that twice. ([#804](https://github.com/Stage-11-Agentics/c11/pull/804))
- **New browser panels open beside the agent that asked for them.** `browser open`, `open-split` and `new` place the browser next to the calling panel and reuse its browser area, instead of splitting whatever panel had focus. ([#792](https://github.com/Stage-11-Agentics/c11/pull/792))

### Fixed

- **Sidebar flashes draw right away.** A flash could stay dark on its workspace card until something unrelated refreshed the sidebar; it now starts on the next frame, and repeated flashes restart cleanly. A link's flash no longer waits a fixed 120 ms. ([#803](https://github.com/Stage-11-Agentics/c11/pull/803))
- **Mail keeps ringing after an agent's panel moves to another workspace.** The doorbell keeps its retry state, limits and pending delivery across the move. ([#802](https://github.com/Stage-11-Agentics/c11/pull/802))
- **Commands run from a moved panel follow it to its new workspace.** A shell keeps the `C11_WORKSPACE_ID` it started with; the CLI now looks up where its panel lives, so sidebar status, `browser open`, `markdown open`, `new-area`, `new-panel`, title-bar and panel actions, `send` and the tmux shim land in the panel's workspace. A moved agent's hook lifecycle, turn-end notice and status follow it too. ([#790](https://github.com/Stage-11-Agentics/c11/pull/790))
- **The browser's right-click Download Image, Download Linked File, Open Link in New Panel and Open Link in Default Browser act on the element under the cursor.** They picked the element mirrored vertically, and drifted at any page zoom other than 100%. ([#785](https://github.com/Stage-11-Agentics/c11/pull/785))
- **Right-click downloads stay on what is under the cursor.** Download Linked File on a link it can't download no longer saves the page's first image, and Download Image over an embedded frame no longer saves the frame's page. ([#791](https://github.com/Stage-11-Agentics/c11/pull/791))
- **OpenCode 2 sessions resume and receive mail in the right client.** c11 binds the exact OpenCode client and the session it displays, and refuses to resume when it cannot verify that session. ([#796](https://github.com/Stage-11-Agentics/c11/pull/796))
- **Inline `data:` favicons with a `#` in them decode correctly**, including on macOS 15. ([#794](https://github.com/Stage-11-Agentics/c11/pull/794), [#795](https://github.com/Stage-11-Agentics/c11/pull/795))

### Security

- **A web page can no longer make Download Image or Download Linked File read a local file.** Saving a `file:` link works only from a page that is itself a local file, only for a regular file in that page's folder, and the copy runs off the main thread. ([#784](https://github.com/Stage-11-Agentics/c11/pull/784))
- **A web page can no longer open a local file in a new panel.** Open Link in New Panel, Cmd-click, target=_blank and window.open open a `file:` link only when a local page asked for it, and a popup never hands one to the system to launch. ([#788](https://github.com/Stage-11-Agentics/c11/pull/788))
- **Browser profiles no longer share favicon cookies or cache.** Favicon fetches send and keep no cookies, and each profile caches its own icons, so a site's favicon can't link one profile to another. ([#786](https://github.com/Stage-11-Agentics/c11/pull/786))
- **Search suggestions no longer share cookies or a disk cache across browser profiles.** Each profile's suggestions keep no cookies and only an in-memory cache, so a search engine can't link one profile's typing to another's. ([#789](https://github.com/Stage-11-Agentics/c11/pull/789))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.5.1] - 2026-10-28

Headline: **c11 1.5.1. A panel moved to another workspace keeps its metadata and its mail, browser downloads stop sending another site's cookies, the Agent Skills sheet no longer replaces newer skill copies, and the markdown viewer loads long documents fast.**

### Security

- **Download Image and Download Linked File send only the cookies for that address.** The browser panel's context menu hands the download to WebKit, which attaches the cookies it would send to that URL, instead of every cookie in the panel's profile. ([#777](https://github.com/Stage-11-Agentics/c11/pull/777))
- **The markdown viewer's bundled libraries are updated.** markdown-it 15.0.3 fixes a slow parse of unclosed reference definitions that could stall a markdown panel on a crafted file. DOMPurify is 3.4.17. ([#779](https://github.com/Stage-11-Agentics/c11/pull/779))
- **Mermaid diagrams in markdown panels can no longer change the renderer's configuration.** The viewer refuses `%%{init}%%`-style directives in every form Mermaid accepts, and frontmatter keys other than `title` and `displayMode`. ([#781](https://github.com/Stage-11-Agentics/c11/pull/781))

### Fixed

- **A panel moved to another workspace keeps its metadata and its identity.** Its title, description, model, mailbox address and every other key move with it, with their sources, as do its flag, delegation, open ask and tty. Its shell still identifies, mails and reads as that panel, though its `C11_WORKSPACE_ID` names the workspace it started in, and `mailbox recv` also reads mail left in the workspaces it passed through. ([#780](https://github.com/Stage-11-Agentics/c11/pull/780))
- **The Agent Skills sheet no longer replaces a newer skill copy with the app's older one.** A copy synced from a checkout by `scripts/sync-installed-skills.sh`, or edited by hand, is a local copy: the sheet, Update and Remove leave it alone and say so, `c11 skill install` keeps it, and only Settings → Agent Skills → Replace Local Copies or `--force` replaces it. Copies a development build installs, and skill folders linked into a checkout, count as local copies too. Each row in the sheet now lists what it will update, install or replace. ([#778](https://github.com/Stage-11-Agentics/c11/pull/778))
- **A markdown panel keeps its reading position in paragraphs with hard line breaks.** Scrolling to a line, the visible-lines report and the restore after a relaunch now land on the right line. ([#782](https://github.com/Stage-11-Agentics/c11/pull/782))
- **The markdown viewer loads one very long paragraph or code block in linear time.** In tests, a 40,000-line paragraph that took minutes now opens in under half a second. ([#781](https://github.com/Stage-11-Agentics/c11/pull/781))
- **`c11 shortcuts list` aligns every row.** Its columns are sized to the widest row. The browser console action is now spelled `show-browser-javascript-console`; the old spelling still works for `set` and `reset`. ([#776](https://github.com/Stage-11-Agentics/c11/pull/776))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.5.0] - 2026-10-28

Headline: **c11 1.5.0. Rebind keyboard shortcuts live from the CLI, a delegate's mark shows its lineage instead of teal, markdown docs open beside the agent that opened them and no longer go blank after area changes, and a round of security hardening.**

### Added

- **`c11 shortcuts list|set|reset` rebinds keyboard shortcuts live.** `list [--customized]` shows every action and its chord, `set <action> <combo|none>` rebinds or clears one, and `reset <action>` or `reset --all` restores defaults. Changes reach the menus, key handling and an open Settings window at once, with no relaunch. Bare `c11 shortcuts` still opens Settings. ([#763](https://github.com/Stage-11-Agentics/c11/pull/763))

### Security

- **A repository can no longer replace a starter layout.** Starter layouts and every shipped blueprint name, `agent-room` included, always come from the app: in the New Workspace sheet, `workspace.create_in_directory` and both CLI routes. A project blueprint applies only when you choose it by its own name, by `saved:` or by a path. An unknown bare word is never read as a file in the current directory; pass `./name`. A user blueprint named like a shipped one no longer overrides it by name. ([#756](https://github.com/Stage-11-Agentics/c11/pull/756))
- **A project `.c11/agents.json` picks only the agent, model and effort.** The launch command, environment, initial prompt and system prompt always come from your Settings, on every launch route. Model and effort must be short plain tokens with no shell syntax. `launch-agent --json` lists the project fields it ignored in `ignored_project_fields`. ([#757](https://github.com/Stage-11-Agentics/c11/pull/757))
- **A malformed workspace blueprint is refused instead of stopping c11.** Duplicate panel ids, invalid split ratios, and YAML or JSON nested past the limits now return an error. Blueprint files must be regular files, at most 1 MiB (`.md`) or 16 MiB (`.json`), and JSON blueprints must be UTF-8. `workspace.apply` plans get the same nesting limit. ([#758](https://github.com/Stage-11-Agentics/c11/pull/758))
- **Browser favicons are fetched and decoded within limits, off the main thread.** Icons load over http(s) only, within 1 MiB and 4 seconds, and decode through a raster allowlist with size checks. SVG icons are skipped. ([#759](https://github.com/Stage-11-Agentics/c11/pull/759))
- **Saved browser state is private to you.** `browser state save` writes mode 0600 with no inherited ACL. `state load` refuses symlinks, files owned by someone else, files others can change, and files over 64 MiB, with `unsafe_state_file`. ([#760](https://github.com/Stage-11-Agentics/c11/pull/760))
- **The Messages page and the mailbox dispatcher read a bounded amount of each mailbox file.** ([#761](https://github.com/Stage-11-Agentics/c11/pull/761))

### Changed

- **A delegate's mark shows its lineage, not teal.** A delegate now draws a thin rule under its mark, two for a delegate of a delegate, so the mark keeps its usual colors: gray by state, blue when the prompt cache expired, violet when flagged. A cold delegate whose cache expired now reads blue. The tooltip and panel list state the depth past two. ([#767](https://github.com/Stage-11-Agentics/c11/pull/767))
- **`c11 markdown open` places a doc beside the panel that opened it, not the focused area.** The first doc splits beside the caller (or `--panel`/`--area`), and later docs join the markdown area already beside it, so several agents opening docs no longer halve one area again and again. A `--workspace` open with no anchor there adds a panel to an existing area instead of splitting. A terminal `--panel` now places beside that panel instead of erroring. `new-area` and `new-panel` also default to the caller's area. ([#775](https://github.com/Stage-11-Agentics/c11/pull/775))
- **The mail doorbell is shorter and names the c11 mailbox.** The line now reads `c11 mail waiting: run c11 mailbox recv --ack`. Claude Code frames native-inbox input as "Another Claude session sent a message:", so the line says where the mail actually came from. ([#766](https://github.com/Stage-11-Agentics/c11/pull/766))

### Fixed

- **A markdown panel no longer shows an empty body after area changes.** Closing a sibling area or splitting could leave a markdown panel with its toolbar but a blank page until you switched panels. The rendered page now stays in the panel on screen. ([#768](https://github.com/Stage-11-Agentics/c11/pull/768))
- **Markdown corpus indexing stays fast on very large or unusual documents.** Long or numerous headings, dense links and long ticket-prefix lists no longer slow the index. ([#762](https://github.com/Stage-11-Agentics/c11/pull/762))
- **Workspace metadata commands no longer mistake the `--workspace` value for a key.** `get-workspace-metadata --workspace <ref>` lists every key instead of printing `(unset)`. `set-workspace-metadata`, `clear-workspace-metadata`, `set-workspace-description` and `set-workspace-icon` use the key or value you typed, so `set-workspace-description --workspace workspace:1 hello` sets the description to `hello`, not `workspace:1`. ([#774](https://github.com/Stage-11-Agentics/c11/pull/774))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.4.0] - 2026-10-26

Headline: **c11 1.4.0. New Agent has a keyboard shortcut.**

### Added

- **New Agent has a keyboard shortcut: ⌥⌘A.** It launches the default agent in the focused area, exactly as a plain click on the panel bar's A button does; if the launch declines, the agent picker opens with the reason. Rebind it in Settings → Keyboard Shortcuts (Navigation → New Agent). It also appears under Area → New Panel → New Agent, and the A button's tooltip shows the chord. ([#750](https://github.com/Stage-11-Agentics/c11/pull/750))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.3.0] - 2026-10-25

Headline: **c11 1.3.0. Color a tab and the whole tab fills with that color, set it from the tab's right-click menu, idle agents get mail without c11 typing into their prompt, and the mailbox drawer shows what a panel sent.**

### Added

- **A colored tab fills with its color.** The selected tab shows the color at full strength and the others dimmed, with white or black text, whichever reads. Folded tab strips and the rail title take the color too, and a colored tab keeps its color in an unfocused area. Set it with `c11 set-panel-color` or the new **Panel Color** item in the tab's right-click menu (palette, Choose Custom Color…, Clear Color). ([#747](https://github.com/Stage-11-Agentics/c11/pull/747), [#748](https://github.com/Stage-11-Agentics/c11/pull/748))
- **Idle agents receive mail without c11 typing into their prompt.** Claude Code, Pi, OpenCode and omp panels opted into mailbox push now get the doorbell through their own session or extension, so an unsent draft is never touched. The typed doorbell remains the fallback, and each delivery failure is named in the dispatch log. ([#713](https://github.com/Stage-11-Agentics/c11/pull/713), [#714](https://github.com/Stage-11-Agentics/c11/pull/714), [#715](https://github.com/Stage-11-Agentics/c11/pull/715), [#721](https://github.com/Stage-11-Agentics/c11/pull/721), [#724](https://github.com/Stage-11-Agentics/c11/pull/724), [#728](https://github.com/Stage-11-Agentics/c11/pull/728), [#740](https://github.com/Stage-11-Agentics/c11/pull/740))
- **The mailbox drawer has a Sent view.** A Received | Sent switch lists what the panel sent, newest first, with each recipient marked unread, read or gone. ([#732](https://github.com/Stage-11-Agentics/c11/pull/732))
- **`c11 browser <panel> keep-live on|off|status` keeps a page running while its workspace is hidden.** Off by default and not persisted. ([#719](https://github.com/Stage-11-Agentics/c11/pull/719))
- **`c11 tree --json` reports each terminal panel's `cwd`, `branch` and `worktree`.** ([#731](https://github.com/Stage-11-Agentics/c11/pull/731))
- **About shows the c11 commit the build came from.** ([#720](https://github.com/Stage-11-Agentics/c11/pull/720))

### Changed

- **Close commands need an explicit target, and a stray word is an error.** `close-panel` (and `close-tab` / `close-surface`) requires `--panel <ref>`; it no longer closes `$C11_PANEL_ID` or the focused panel when the ref is missing, so a subagent's malformed `c11 close-panel panel:268` cannot close its parent agent. `--panel self` closes the calling panel on purpose; `close-workspace` and `close-window` accept `self` too. The close actions of `panel-action` and `workspace-action` require a target, and the tmux shim's `kill-pane` / `kill-window` require `-t`. A command that reads no positional word now rejects one before contacting the app, with a `Did you mean --panel …?` hint for refs. (C11-481)
- **Layout commands require a workspace target.** `drag-panel-to-split` and `refresh-panels` use `--workspace` or the caller's `C11_WORKSPACE_ID`. A bare shell must pass `--workspace`; `--window` alone no longer chooses that window's selected workspace. ([#717](https://github.com/Stage-11-Agentics/c11/pull/717))
- **The CLI rejects an unknown flag, a missing value or an empty panel target before contacting the app.** ([#723](https://github.com/Stage-11-Agentics/c11/pull/723), [#737](https://github.com/Stage-11-Agentics/c11/pull/737))
- **Mail replies reach a renamed sender.** A sender with no `mailbox.address` is stamped `from: id:<panel-uuid>`, which keeps resolving after a rename. ([#727](https://github.com/Stage-11-Agentics/c11/pull/727))
- **Markdown panels use Mermaid 12.2.0, and `$$…$$` math renders inside diagram labels.** Math labels are rendered as MathML and pass their own allowlist sanitizer; `docs/security-threat-model.md` records the change, along with relative-image scope following the current document. ([#733](https://github.com/Stage-11-Agentics/c11/pull/733))

### Fixed

- **A starved background watchdog can no longer freeze the app.** It could mistake its own delay for a main-thread stall and suspend a responsive main thread. ([#718](https://github.com/Stage-11-Agentics/c11/pull/718))
- **Moving a panel into a split keeps focus and the right workspace.** A background agent's `drag-panel-to-split` no longer fails, ignores `--workspace`, splits your selected workspace or steals the target workspace's focus. ([#717](https://github.com/Stage-11-Agentics/c11/pull/717))
- **Relative images follow the markdown document you navigate to.** They no longer keep showing the first document's pictures. ([#730](https://github.com/Stage-11-Agentics/c11/pull/730))
- **A read of a closed panel fails instead of returning the focused panel's data,** and a timed-out omp delivery no longer silences later mail. ([#735](https://github.com/Stage-11-Agentics/c11/pull/735))
- **The event log keeps recording after its file is deleted or replaced underneath it.** ([#736](https://github.com/Stage-11-Agentics/c11/pull/736))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.2.0] - 2026-10-21

Headline: **c11 1.2.0. Drag a panel onto a sidebar workspace to move it there, agents resume per panel after a crash or reboot, and a mail doorbell no longer gets left unsent in an agent's prompt.**

### Added

- **Drag a panel onto a sidebar workspace card to move it there.** The card under the cursor gets a gold outline, and the panel lands in that workspace's focused area. You stay on your workspace unless the panel was its last one. ([#707](https://github.com/Stage-11-Agentics/c11/pull/707), [#711](https://github.com/Stage-11-Agentics/c11/pull/711))
- **`c11 conversation resume` recovers panels that startup skipped.** Pass `--panel <ref>` or `--all-skipped`, with `--dry-run` and `--json`. A new `conversation.startup_audit` event records how long each startup phase took. ([#708](https://github.com/Stage-11-Agentics/c11/pull/708))

### Fixed

- **After a crash or reboot, c11 decides resume per panel.** Agents with an exact hook or runtime id resume without waiting on the transcript scan, and a slow or failed scan no longer marks every conversation unknown. ([#708](https://github.com/Stage-11-Agentics/c11/pull/708))
- **A mail doorbell left in an agent's prompt gets submitted.** When an agent started a turn while c11 was typing the doorbell line, the line could sit unsent in the prompt. c11 now presses Return on it at the agent's next idle prompt, with the same checks as any ring. ([#710](https://github.com/Stage-11-Agentics/c11/pull/710))
- **An unnamed workspace is titled after its `WS N` number.** The title matches the number on its sidebar card instead of the window's workspace count. ([#707](https://github.com/Stage-11-Agentics/c11/pull/707))

### Changed

- **The bundled c11 skill tells agents to open their last message with whether you need to act.** Reports are written for an operator arriving cold: a first line that says if anything needs you, then state, not story. ([#703](https://github.com/Stage-11-Agentics/c11/pull/703))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.1.3] - 2026-10-15

Headline: **c11 1.1.3. A mail doorbell never presses Return on text you just typed, more mail reaches Grok and Codex, and New Workspace works after a window closes.**

### Fixed

- **A mail doorbell never presses Return on text you just typed.** c11 checks the prompt again right before it presses Return. It holds back if you typed into the panel since the doorbell started, or if the prompt now shows a draft. ([#690](https://github.com/Stage-11-Agentics/c11/pull/690))
- **Mail reaches Grok in a wide panel.** c11 reads Grok's prompt from the bottom of the panel, so a panel wider than 256 columns no longer hides an empty prompt and holds the mail. ([#690](https://github.com/Stage-11-Agentics/c11/pull/690))
- **Mail reaches Codex after you interrupt a turn.** c11 waits for Codex to settle after an interrupt before it rings, so the doorbell is not lost between turns. ([#690](https://github.com/Stage-11-Agentics/c11/pull/690))
- **A send to a terminal that is still attaching is kept.** `c11 send` to a panel whose terminal has not attached yet is queued and typed once it attaches, instead of being dropped. A guarded send to such a panel still refuses. ([#690](https://github.com/Stage-11-Agentics/c11/pull/690))
- **Mail counts drop a closed window's panels.** Closing a window no longer leaves its panels' unread mail in the counts. ([#690](https://github.com/Stage-11-Agentics/c11/pull/690))
- **A captured workspace plan leaves out flags and delegate state.** Saving a workspace as a plan no longer copies a panel's attention state into it. ([#690](https://github.com/Stage-11-Agentics/c11/pull/690))
- **New Workspace works after a window closes.** c11 forgets closed windows before it chooses where a new workspace goes, and the New Workspace sheet opens again after a quick close and reopen. ([#689](https://github.com/Stage-11-Agentics/c11/pull/689), [#701](https://github.com/Stage-11-Agentics/c11/pull/701))
- **⌘N and ⌘P follow the window you are in.** A browser address bar focused in another window no longer turns these shortcuts into address-bar navigation. ([#701](https://github.com/Stage-11-Agentics/c11/pull/701))
- **The markdown reader's search and backlinks keep up when macOS drops file events.** c11 rescans the folder when macOS reports lost events, so ⌘K search and Referenced by no longer miss new or deleted files. ([#698](https://github.com/Stage-11-Agentics/c11/pull/698))

### Changed

- **The bundled c11 skill opens new agents and panels in the current workspace.** It tells agents to create a new workspace only when you ask for one or name a different project. ([#694](https://github.com/Stage-11-Agentics/c11/pull/694))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.1.2] - 2026-10-14

Headline: **c11 1.1.2. Agents keep working when c11 is covered, mail reaches Claude Code without a hook error, and the markdown reader's renderers carry current security fixes.**

### Fixed

- **Agent commands no longer stall when the c11 window is covered.** macOS App Nap used to throttle c11 once another window hid it, so agents' socket commands timed out after 10 seconds. c11 now holds an App Nap exemption while agents are connected or working. It still lets the Mac go to sleep when idle. ([#682](https://github.com/Stage-11-Agentics/c11/pull/682))
- **Mail delivered at the end of a Claude Code turn no longer shows as "Stop hook error".** c11 now hands the mail to Claude Code as hook feedback, and the agent still answers it in a new turn. Needs Claude Code 2.1.163 or later. ([#683](https://github.com/Stage-11-Agentics/c11/pull/683))
- **Finding a panel's inbox at the end of a turn is fast.** c11 reads the panel's own inbox directly and only falls back to its cached search of every workspace when the panel has moved. ([#683](https://github.com/Stage-11-Agentics/c11/pull/683))
- **An agent's idle signal survives a busy main thread.** Turn-end reports used to wait on c11's main thread, so a stall of a few seconds dropped them and left the panel "working" with its mail held. They are now answered off the main thread. ([#681](https://github.com/Stage-11-Agentics/c11/pull/681))
- **Mail is not held behind a no-op Return or an Esc interrupt.** A socket Return on an empty prompt, and Claude Code's Esc interrupt, no longer leave c11 thinking a turn is still running. ([#675](https://github.com/Stage-11-Agentics/c11/pull/675))
- **Mail reaches a Grok agent whose prompt lost focus.** After a click in Grok's transcript, its dimmed "Build anything" placeholder is now recognised as an empty prompt and rung, while a real typed draft stays protected. Held mail is looked at again after 5, 15 and 30 seconds, then every minute. ([#674](https://github.com/Stage-11-Agentics/c11/pull/674))
- **The mailbox drawer and subtitle bar hold still.** The bar keeps one height in every state, the drawer follows its area's width without rebuilding, and "Copy text" drops a trailing newline. ([#672](https://github.com/Stage-11-Agentics/c11/pull/672))
- **c11 builds its workspace model once at launch.** Startup used to create a second, unused set of workspaces and panels that lived until the app activated. ([#632](https://github.com/Stage-11-Agentics/c11/pull/632))

### Changed

- **The launch editor lists Grok Build's own models first for xAI.** With an empty search, the xAI provider shows the models the `grok` CLI publishes, then the OpenRouter long tail. ([#678](https://github.com/Stage-11-Agentics/c11/pull/678))
- **Security: the markdown reader's Mermaid renderer is updated to 11.16.1**, with its bundled dependencies, to pick up upstream security fixes. Mermaid still runs at `securityLevel: 'strict'`; the reader's security posture is unchanged. ([#684](https://github.com/Stage-11-Agentics/c11/pull/684))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.1.1] - 2026-10-12

Headline: **c11 1.1.1. Mail rings an agent's doorbell instead of being typed into its prompt, every panel shows its mail, and c11 records who launched whom.**

### Changed

- **Mail rings a doorbell instead of being pasted into the prompt.** When mail reaches an agent panel with stdin delivery, c11 types one line, `You have mail: run c11 mailbox recv --ack when you want to receive it.`, at the moments it used to paste the whole message. The message stays unread until the agent runs `c11 mailbox recv --ack` or Claude Code's Stop hook takes it. Every harness gets the same line. `recv` and the hook show the text of a `--body-ref` file up to 4096 bytes and name the path for the rest. ([#658](https://github.com/Stage-11-Agentics/c11/pull/658))
- **An agent that does not read its mail is rung once, not over and over.** A ring covers every message unread at that moment. New mail rings once more and covers everything still unread. ([#660](https://github.com/Stage-11-Agentics/c11/pull/660))
- **Mail held behind a draft follows when the draft is cleared.** c11 never types into a draft. It looks again after 5, 15 and 30 seconds, then every 60 seconds, and rings once the prompt is empty. ([#660](https://github.com/Stage-11-Agentics/c11/pull/660))
- **Workers an agent launches are its delegates.** `c11 launch-agent --delegated`, `c11 delegate` and `c11 undelegate` record which panel owns a worker. A delegate's routine stops stay off your sidebar and reach its owner. When the owner closes, its delegates are released and a stopped one turns gold. A delegate shows a teal mark and "Delegate of X". `--suppressed`, `suppress` and `unsuppress` still work as before. ([#664](https://github.com/Stage-11-Agentics/c11/pull/664))
- **Jumping to a waiting or flagged agent centers its workspace in the sidebar.** This covers ⌃⌘↩, the Waiting Agent and Flagged Agents buttons, Feed and notification clicks. A collapsed folder centers its header. ([#652](https://github.com/Stage-11-Agentics/c11/pull/652))

### Added

- **A mailbox cell on every panel's subtitle bar.** It shows unread mail in orange and the total received in grey. Clicking it opens a read-only drawer with the newest 200 messages in full, including sender, reply links and `--body-ref` text. Opening the drawer never marks mail read. ([#657](https://github.com/Stage-11-Agentics/c11/pull/657))
- **c11 records who created each panel.** `c11 family` shows a panel's ancestors and every descendant, including closed ones, so a chain holds together when a middle panel closes. `get-metadata`, `tree` and the panel sheet show the parent. `c11 mailbox send --to-parent` mails the panel that launched you. ([#664](https://github.com/Stage-11-Agentics/c11/pull/664))

### Fixed

- **Agents restored after a restart get their mail.** A resumed session used to stay "working" until someone typed into it, so its mail waited for hours. It now starts as unknown, and a "working" state with nothing behind it fades after 2 minutes. A real long turn is never rung. ([#663](https://github.com/Stage-11-Agentics/c11/pull/663))
- **Mail reaches a Grok agent showing its prompt suggestion.** c11 read Grok's grey italic suggestion as a typed draft and held the mail. It now recognises the suggestion, and the doorbell line replaces it. ([#661](https://github.com/Stage-11-Agentics/c11/pull/661))
- **Claude Code agents keep their idle signal.** On a long-lived install, the mail check at the end of a turn could use up the time the turn-end report needed, so c11 kept the agent "working" and held its mail. ([#659](https://github.com/Stage-11-Agentics/c11/pull/659))
- **A close confirmation is either on screen or cancelled.** A click on a panel's close button could leave an invisible confirmation that swallowed later clicks and let Return close something you never saw. A visible close card now accepts Return, and an unseen one cancels. ([#655](https://github.com/Stage-11-Agentics/c11/pull/655), [#656](https://github.com/Stage-11-Agentics/c11/pull/656))
- **New strings are translated** into Japanese, Ukrainian, Korean, Simplified and Traditional Chinese, and Russian. ([#657](https://github.com/Stage-11-Agentics/c11/pull/657), [#664](https://github.com/Stage-11-Agentics/c11/pull/664))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.1.0] - 2026-10-10

Headline: **c11 1.1. The first launch deletes event history older than 14 days and keeps the rest within 64 MiB. Markdown panels become a full offline reader that agents can drive, and c11 reports usage and sessions from its local history.**

### Changed

- **The first launch of 1.1 deletes event history older than 14 days and trims what remains to 64 MiB, oldest first.** 1.0 kept every launch's event log forever, including the text of every send, paste and mailbox message. Each build now deletes its event history 14 days after the last write and keeps its total within 64 MiB. Settings → Data & Privacy → Keep history for selects 7, 14 or 30 days. ([#627](https://github.com/Stage-11-Agentics/c11/pull/627))
- **Retention keeps running for the whole session.** The file the running c11 is writing is never deleted. It rolls daily or at 8 MiB, so a long session's text ages out too. Pruning runs at launch and at least once a day while c11 runs, including with recording off. A one-shot `c11 events tail --instance` says on stderr when that instance's log is gone. ([#643](https://github.com/Stage-11-Agentics/c11/pull/643))
- **Breaking for scripts: `c11 mailbox recv --drain` refuses when stdout is not a terminal, unless you pass `--ack`.** A drain into a pipe or file used to mark mail read even when nothing read it, so a handoff written to `/dev/null` was lost. It now exits nonzero, claims nothing, and prints the exact command to retry. Scripts that drain to a pipe must add `--ack`. ([#637](https://github.com/Stage-11-Agentics/c11/pull/637))
- **`c11 mailbox send` takes the body as one trailing argument**, the same shape as `c11 send`, and `--body` still works. A trailing body used to be dropped. An empty body (without `--body-ref`), both forms together, a second argument or an unknown flag is refused, and nothing is written. ([#637](https://github.com/Stage-11-Agentics/c11/pull/637))
- **The Close workspace card lists every panel it will close**: number, title, state and agent, under a line that counts panels, agents, and flagged, waiting and working panels. Closing several workspaces groups the rows by workspace. ([#617](https://github.com/Stage-11-Agentics/c11/pull/617))
- **Strings added for 1.1 are translated** into Japanese, Ukrainian, Korean, Simplified and Traditional Chinese, and Russian. ([#617](https://github.com/Stage-11-Agentics/c11/pull/617), [#621](https://github.com/Stage-11-Agentics/c11/pull/621), [#623](https://github.com/Stage-11-Agentics/c11/pull/623), [#626](https://github.com/Stage-11-Agentics/c11/pull/626), [#627](https://github.com/Stage-11-Agentics/c11/pull/627), [#629](https://github.com/Stage-11-Agentics/c11/pull/629), [#637](https://github.com/Stage-11-Agentics/c11/pull/637), [#640](https://github.com/Stage-11-Agentics/c11/pull/640), [#645](https://github.com/Stage-11-Agentics/c11/pull/645))

### Security

- **Opening a markdown file no longer runs programs named in its repository's git config.** The reader's search index runs git with the repository's fsmonitor hook, hooks, lazy fetches and network transports switched off. A `.git/config` shipped inside an extracted archive can no longer run a command as you when you open or restore a markdown file there. ([#647](https://github.com/Stage-11-Agentics/c11/pull/647))
- **The sidebar's git checks no longer run programs named in a repository's git config.** The branch, dirty-state and worktree checks c11 runs in a terminal's directory use the same protections. The dirty check also switches off content filters that the repository or its submodules define, so a `.git/` from an extracted archive can no longer run a command as you when a terminal enters that directory. Filters from your global git config, such as Git LFS, still run. ([#650](https://github.com/Stage-11-Agentics/c11/pull/650))

### Added

- **A new markdown reader.** Markdown panels render in a bundled offline reader with Mermaid diagrams, math, highlighted code, tables, footnotes, task lists and callouts. Diagrams no longer need mermaid-cli installed. The reader makes no network requests, renders no raw HTML, and shows local images only from the document's own folder. Document links open only markdown files in the same repository, or the same folder outside one. Live reload keeps your reading position. Only visible readers and the four most recently hidden stay loaded; the rest free their memory and reopen where you left them. ([#620](https://github.com/Stage-11-Agentics/c11/pull/620), [#621](https://github.com/Stage-11-Agentics/c11/pull/621), [#622](https://github.com/Stage-11-Agentics/c11/pull/622))
- **Reader controls.** The toolbar holds find (⌘F), source view, text size (50 to 300%, also ⌘= ⌘− ⌘0), theme (System, Light, Dark), typeface (Serif, Sans, Mono) and Open in your default app. The outline (⇧⌘O) docks beside a wide page and overlays a narrow one, filters as you type, and jumps on click. Each panel keeps its size, theme, typeface and outline choice across restarts, and new panels start from your last choice. ([#621](https://github.com/Stage-11-Agentics/c11/pull/621), [#623](https://github.com/Stage-11-Agentics/c11/pull/623), [#630](https://github.com/Stage-11-Agentics/c11/pull/630))
- **Links navigate inside the panel.** Relative document links and in-document anchors open in the same panel, with Back and Forward (⌘[ and ⌘], or the toolbar arrows). ⌘-click opens a new panel instead, and a toolbar toggle swaps the default. Hovering a link previews its target section, and a broken anchor suggests the closest headings. ([#626](https://github.com/Stage-11-Agentics/c11/pull/626))
- **Search and backlinks.** ⌘K searches file names and headings across the document's Git repository, or its folder outside one. Referenced by, in the outline, lists the documents and sections that link here. In a repository with a Lattice board, ticket IDs such as `C11-123` show a title and status card on hover. ([#629](https://github.com/Stage-11-Agentics/c11/pull/629))
- **Agents can drive a reader.** `c11 markdown scroll`, `visible` (with `--watch`), `theme`, `typeface`, `font`, `open-external`, `history`, `links` and `backlinks`, and `c11 markdown open <path>#<anchor> --panel`, act on one panel without switching your workspace or focus. `visible` reports the heading path, visible lines, reading progress and selection. A scroll sent to a hidden panel flashes gold when you next see it. ([#624](https://github.com/Stage-11-Agentics/c11/pull/624), [#626](https://github.com/Stage-11-Agentics/c11/pull/626), [#629](https://github.com/Stage-11-Agentics/c11/pull/629))
- **The reader stays steady.** A theme change repaints at once, including in a hidden panel. Source mode reads left-aligned at full width. Long code blocks scroll smoothly, including after Find. The reading position holds when the panel resizes or an image loads. A reader that hits a render error recovers on the next render. ([#636](https://github.com/Stage-11-Agentics/c11/pull/636), [#639](https://github.com/Stage-11-Agentics/c11/pull/639), [#641](https://github.com/Stage-11-Agentics/c11/pull/641))
- **Local activity history.** c11 records presence, workspace lifecycle and app health in its local event log, off the main thread, and the history never leaves this Mac. Settings → Data & Privacy → Local activity history turns usage analytics off, or keeps byte counts instead of message and input text; mail still delivers, and the Messages view shows "text not recorded". ([#627](https://github.com/Stage-11-Agentics/c11/pull/627))
- **`c11 usage` and `c11 report`.** Both read local files and work with c11 closed. `c11 usage` totals Claude Code and Codex tokens by panel, workspace, model or harness for the last 30 days (`--since all` for everything retained), with the cost at standard API prices, cache reads and writes included. `c11 report` summarizes sessions: concurrent agents, workspace time and waits, agent-hours, foreground time, hangs, mail and flags. A rate or figure c11 cannot know shows as unknown, never zero, and gaps in coverage are listed. ([#628](https://github.com/Stage-11-Agentics/c11/pull/628))
- **Workspace cards show their number.** `WS N` in the card's corner is the `workspace:N` an agent targets, gold on the selected card. Show Workspace Numbers in Sidebar is on by default. ([#640](https://github.com/Stage-11-Agentics/c11/pull/640))
- **The cold cache mark covers more agents.** OpenCode, Pi and omp report their prompt cache through c11's own plugin and extensions, and c11 reads Kimi Code's session log, so their marks turn cold when the cache expires. Pi and omp cache warming counts as a refresh. Claude Code can report its exact expiry through an opt-in statusline snippet you paste into your own script; c11 never writes it. Custom agents report with `c11 rpc agent.prompt_cache.report`, and `prompt_cache` in `c11 tree --json` gains `source` and `misses`. GitHub Copilot is not supported. ([#645](https://github.com/Stage-11-Agentics/c11/pull/645))

### Fixed

- **Event log files are private to your account.** The event log records sent text, but 1.0 created its files `0644`. New files are `0600` in a `0700` directory, and the first launch tightens the files and directory 1.0 left behind. A launch that reuses an old process id no longer appends to that process's log, so the older history still ages out. If the live event file is deleted while c11 runs, recording continues in a fresh file. ([#643](https://github.com/Stage-11-Agentics/c11/pull/643))
- **Closing one area of a split no longer turns the surviving area's terminals grey.** ([#616](https://github.com/Stage-11-Agentics/c11/pull/616))
- **Mail wakes a Codex agent waiting at its prompt.** When c11 heard Codex's turn end from its transcript before its hook, pushed mail sat buffered until something else started a turn. ([#625](https://github.com/Stage-11-Agentics/c11/pull/625))
- **Mail reaches a Grok panel.** Mail to an idle Grok panel arrives as a new turn. Mail to a busy one, which 1.0 buffered and never typed, is typed once at its next idle. ([#625](https://github.com/Stage-11-Agentics/c11/pull/625), [#646](https://github.com/Stage-11-Agentics/c11/pull/646))
- **An SSH workspace command that exits before reading its input no longer crashes c11.** ([#634](https://github.com/Stage-11-Agentics/c11/pull/634))

### Removed

- **The ⌘-digit shortcut pill on workspace cards.** ⌘1 through ⌘9 still select workspaces. ([#640](https://github.com/Stage-11-Agentics/c11/pull/640))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [1.0.0] - 2026-10-06

Headline: **c11 1.0. The vocabulary settles on window → workspace → area → panel. Agents get a Feed, a lifecycle journal and mail that arrives. A full fleet no longer hangs the app or costs you a session.**

### Added

- **Workspace groups.** Sidebar folders hold workspaces: collapse, rename, set an icon and color, pin, and move workspaces in with Move to Group or drag and drop. A collapsed folder still shows its flag, waiting and unread totals, and a thin bar in the group's color runs along its block. Deleting or ungrouping a folder never closes a workspace. Scripts get `c11 workspace-group list|create|rename|add|move|delete|ungroup|focus` and an atomic `c11 reorder-workspaces --order … [--dry-run]`. ([#504](https://github.com/Stage-11-Agentics/c11/pull/504), [#528](https://github.com/Stage-11-Agentics/c11/pull/528), [#593](https://github.com/Stage-11-Agentics/c11/pull/593))
- **The Feed.** Every agent question, plan, permission request and finished turn becomes a row, ordered flags first, then oldest first. Command-I opens it as a keyboard-first quick view: arrows move, Return opens the live panel, Tab switches Asks and Turns, Esc puts focus back. `c11 feed list|watch|open` read it, and `c11 feed answer <panel> --text …` answers a row, but only when the agent's prompt is empty and safe to type into. ([#541](https://github.com/Stage-11-Agentics/c11/pull/541), [#548](https://github.com/Stage-11-Agentics/c11/pull/548), [#566](https://github.com/Stage-11-Agentics/c11/pull/566), [#576](https://github.com/Stage-11-Agentics/c11/pull/576))
- **A lifecycle journal for agents.** Waiting, answered and completed states are kept in a bounded local journal, so an unanswered question survives a restart and a late callback no longer reopens a finished turn. Claude Code coverage widens to permission requests, subagents, compaction and failed stops, and Codex and Grok transcripts add advisory turn ends. `c11 agents --json` lists the roster, and `c11 journal query|export|clear` reads it. Prompts, answers and transcript bodies are never stored. ([#527](https://github.com/Stage-11-Agentics/c11/pull/527), [#533](https://github.com/Stage-11-Agentics/c11/pull/533), [#535](https://github.com/Stage-11-Agentics/c11/pull/535), [#539](https://github.com/Stage-11-Agentics/c11/pull/539), [#542](https://github.com/Stage-11-Agentics/c11/pull/542), [#544](https://github.com/Stage-11-Agentics/c11/pull/544))
- **Mail reaches the agent.** A message to an idle agent arrives as a new turn. A busy agent gets it at its next turn boundary through its hooks, and a panel where you have started typing is left alone. `c11 messages view` opens a live page of every send and message. Inboxes are keyed by panel, so a title with `/` or more than 64 bytes no longer loses mail. ([#491](https://github.com/Stage-11-Agentics/c11/pull/491), [#492](https://github.com/Stage-11-Agentics/c11/pull/492), [#493](https://github.com/Stage-11-Agentics/c11/pull/493), [#494](https://github.com/Stage-11-Agentics/c11/pull/494), [#497](https://github.com/Stage-11-Agentics/c11/pull/497))
- **A cold mark for expired prompt caches.** When an idle agent's prompt cache expires, its lifecycle mark turns into a dark blue line, so you can see which agents will pay to re-read their context on the next message. Exact for Claude Code (5 minutes, or 1 hour on a subscription), estimated for Codex and Grok Build. The tooltip says what expired and how many tokens the next message re-caches. `c11 tree --json` carries `prompt_cache` per panel, and a `cache` clock is available for the panel sheet. ([#598](https://github.com/Stage-11-Agentics/c11/pull/598))
- **Panel icons and colors.** `c11 set-panel-icon` takes an emoji or `sf:<symbol>`, and `c11 set-panel-color` takes a hex value or a palette name. Both show by the close button and in the panel sheet and Rail, and survive moves, restarts and blueprints. ([#596](https://github.com/Stage-11-Agentics/c11/pull/596), [#599](https://github.com/Stage-11-Agentics/c11/pull/599))
- **Guarded sends.** `c11 send` refuses to type into a draft you have started or into a Claude question or plan chooser, and exits with `input_guard_refused` without writing anything. `--allow-unguarded` overrides. `c11 input-state --panel <panel>` reports the prompt state and draft length, never the text. ([#565](https://github.com/Stage-11-Agentics/c11/pull/565))
- **More ways to drive panels.** `c11 send --raw` sends literal text, `c11 send -` and `c11 paste` read stdin, and `--` keeps flag-like text literal. `c11 read-selection` reads a terminal's selection without clearing it. `new-workspace`, splits, areas and panels take `--command`, delivered once the shell is ready. `c11 resize-window` resizes a window without focusing it, and the global `--window` flag routes any command to a window without raising it. ([#519](https://github.com/Stage-11-Agentics/c11/pull/519), [#522](https://github.com/Stage-11-Agentics/c11/pull/522), [#525](https://github.com/Stage-11-Agentics/c11/pull/525), [#529](https://github.com/Stage-11-Agentics/c11/pull/529), [#545](https://github.com/Stage-11-Agentics/c11/pull/545))
- **Focus history.** `c11 history`, `history back` and `history forward` walk the panels you actually looked at. Brief pass-throughs are not recorded, and the trail survives restore. Shortcuts are unbound by default. ([#510](https://github.com/Stage-11-Agentics/c11/pull/510))
- **Browser profiles from the CLI.** `c11 browser profiles list|add|rename|clear|delete` manage profiles, with `--dry-run` and a confirmation for destructive steps. `browser open`, `new-panel` and `new-area` take a one-shot `--profile`, and an unknown profile fails instead of falling back to the default. ([#540](https://github.com/Stage-11-Agentics/c11/pull/540))
- **`c11 guide` and `c11 rpc`.** `c11 guide` prints the guide bundled with the running app, offline. `capabilities` reports versioned features and whether the CLI and app builds match. `c11 rpc <method> [json]` calls any socket method that has no dedicated command. ([#502](https://github.com/Stage-11-Agentics/c11/pull/502), [#524](https://github.com/Stage-11-Agentics/c11/pull/524))
- **The title bar shows the workspace root** to the left of the info button, abbreviated with `~`, with the full path on hover. ([#591](https://github.com/Stage-11-Agentics/c11/pull/591))
- **A Strip | Rail switch** in the panel sheet footer and the Rail header changes the panel layout without opening Settings. ([#595](https://github.com/Stage-11-Agentics/c11/pull/595))
- **Browser and markdown panels show a glyph** in the lifecycle slot when no agent state applies, and every lifecycle mark has hover text in the panel bar, Rail and sheet. ([#594](https://github.com/Stage-11-Agentics/c11/pull/594), [#597](https://github.com/Stage-11-Agentics/c11/pull/597))

### Changed

- **Panel everywhere.** A panel is a terminal, browser or markdown view inside an area, and "tab" is no longer a c11 concept. CLI commands (`new-panel`, `close-panel`, `rename-panel`, `list-panels`, `send-panel` and the rest), flags (`--panel`, `--before-panel`, `--after-panel`, `--in-panel`), refs (`panel:N`), environment variables (`C11_PANEL_ID`, and a new `C11_PANEL_NUM`), socket methods (`panel.*`) and JSON keys (`panel_*`) all say panel. The UI follows in English and all six translations: the panel bar and panel sheet, Panel Layout: Strip | Rail, Show Panel Numbers in Panel Titles, Areas & Panels in Settings, and Panel Details. ([#600](https://github.com/Stage-11-Agentics/c11/pull/600), [#602](https://github.com/Stage-11-Agentics/c11/pull/602), [#603](https://github.com/Stage-11-Agentics/c11/pull/603), [#604](https://github.com/Stage-11-Agentics/c11/pull/604), [#605](https://github.com/Stage-11-Agentics/c11/pull/605))
- **Old spellings keep working.** Every tab and surface spelling is still accepted as input: commands, flags, refs (`tab:`, `surface:`, `pane:`), environment variables, socket methods and input keys. `C11_TAB_*`, `C11_SURFACE_*` and `CMUX_*` are still exported. Blueprints, snapshots and settings with the old keys still load, and nothing on disk is rewritten. A blueprint or snapshot exported by 1.0 uses the new keys and does not load in 0.67. ([#600](https://github.com/Stage-11-Agentics/c11/pull/600), [#601](https://github.com/Stage-11-Agentics/c11/pull/601), [#603](https://github.com/Stage-11-Agentics/c11/pull/603))
- **JSON output is panel-only.** Socket results and CLI `--json` carry `panel_*` / `area_*` keys and `panels` / `areas` arrays; `tab_*`, `surface_*`, `pane_*`, `tabs`, `surfaces` and `panes` are gone from output and still accepted as input. Flag raises store `flag_caller_panel_id` and no longer write `flag_caller_tab_id`; all spellings are still read. A 0.67 CLI talking to 1.0 still gets `tab:` refs and `tab_*` keys on its own `tab.*` requests and caller-tagged `tree` / `identify`, so its `--tab tab:N` targeting keeps working. ([#603](https://github.com/Stage-11-Agentics/c11/pull/603), [#609](https://github.com/Stage-11-Agentics/c11/pull/609))
- **Event schema v2.** `panel.created`, `panel.closed` and `panel.input_sent` replace the `tab.*` event types, with `panel` and `area` in the envelope. Older event logs still read, and `c11 events tail --filter` matches either spelling. ([#601](https://github.com/Stage-11-Agentics/c11/pull/601))
- **The event log records what is sent.** Every `send`, `send-key`, `paste` and mailbox send writes a `panel.input_sent` event with the caller, the target and the text (the first 256 KiB). The log is written under `~/Library/Application Support/c11/events/` as plaintext private to your user account. Treat it like shell history. ([#492](https://github.com/Stage-11-Agentics/c11/pull/492))
- **Settings keys.** `panelLayoutMode` (`strip` | `rail`), `c11.panelSheet.clocks` and `c11.panelRailTip.*` replace their tab-named predecessors. The old keys are read as a fallback, so a chosen layout and a dismissed rail tip carry over. ([#600](https://github.com/Stage-11-Agentics/c11/pull/600))
- **Breaking for scripts: agents can no longer change the workspace you are looking at.** A socket or CLI call that would select another workspace returns `workspace_switch_blocked`, and work in background workspaces carries on. Only an explicit `focus-window` raises c11. ([#564](https://github.com/Stage-11-Agentics/c11/pull/564), [#581](https://github.com/Stage-11-Agentics/c11/pull/581))
- **Breaking for scripts: sidebar commands need a target.** `clear-status`, `clear-progress`, `clear-log`, `list-status`, `list-log` and `sidebar-state` require `--workspace` or `$C11_WORKSPACE_ID`, and no longer act on the selected workspace. ([#563](https://github.com/Stage-11-Agentics/c11/pull/563))
- **Breaking for scripts: misspelled routing keys fail.** A socket request with a near-miss key such as `surfaceId` returns `invalid_params` instead of acting on the focused panel. ([#508](https://github.com/Stage-11-Agentics/c11/pull/508))
- **Breaking for scripts: `send-key` takes one key.** A second key argument is rejected before anything is sent. `send-key ctrl-c` now sends a chord that Kitty-protocol TUIs recognize. ([#523](https://github.com/Stage-11-Agentics/c11/pull/523))
- **Breaking for scripts: `browser cookies clear` respects its scope.** Host, domain, path and secure are honored, and clearing a whole profile needs `all: true`. `browser state load` writes storage only once the page reaches the expected origin. ([#538](https://github.com/Stage-11-Agentics/c11/pull/538))
- **Closing one thing defaults to Close.** A confirmation that closes a single panel, or an unpinned workspace with one panel, defaults to Close. Anything larger still defaults to Cancel. ([#489](https://github.com/Stage-11-Agentics/c11/pull/489))
- **Launch prompts stay out of the shell.** `launch-agent --prompt` and `--prompt-file` stage a private copy and send a short instruction to read it, so long prompts no longer stall. The receipt reports what actually started. ([#512](https://github.com/Stage-11-Agentics/c11/pull/512))
- **The panel sheet's Agent column is now Type**, showing Terminal, Browser or Markdown for panels without an agent. ([#481](https://github.com/Stage-11-Agentics/c11/pull/481))
- **Show Panel Numbers in Panel Titles is on by default.** An explicit off stays off. ([#592](https://github.com/Stage-11-Agentics/c11/pull/592))
- **The group Color menu names palette colors** instead of showing hex. ([#593](https://github.com/Stage-11-Agentics/c11/pull/593))
- **Strings added for 1.0 are translated** into Japanese, Ukrainian, Korean, Simplified and Traditional Chinese, and Russian. ([#534](https://github.com/Stage-11-Agentics/c11/pull/534), [#554](https://github.com/Stage-11-Agentics/c11/pull/554), [#577](https://github.com/Stage-11-Agentics/c11/pull/577), [#578](https://github.com/Stage-11-Agentics/c11/pull/578))

### Fixed

- **A second copy of c11 no longer kills the running one.** Launching c11 again, including a Sparkle relaunch, used to terminate the instance holding your agents. The newcomer now activates the running copy and exits. ([#531](https://github.com/Stage-11-Agentics/c11/pull/531))
- **Restart and resume keep your session.** An autosave that would shrink the session is held back for five minutes, and `C11_SESSION_HISTORY_RESTORE_FILE` restores one archived snapshot. A session with duplicate panel IDs restores instead of crashing. Claude and Codex resume in their recorded directory, do not resume twice when another live panel holds the session, and Codex resumes on every restart, not every other one. The socket answers `not_ready` until restore finishes, so early commands no longer see half a window. ([#480](https://github.com/Stage-11-Agentics/c11/pull/480), [#499](https://github.com/Stage-11-Agentics/c11/pull/499), [#516](https://github.com/Stage-11-Agentics/c11/pull/516), [#553](https://github.com/Stage-11-Agentics/c11/pull/553), [#570](https://github.com/Stage-11-Agentics/c11/pull/570), [#571](https://github.com/Stage-11-Agentics/c11/pull/571), [#572](https://github.com/Stage-11-Agentics/c11/pull/572))
- **A busy fleet no longer freezes the app.** Heavy terminal output, scrolling, browser waits and switching away from c11 no longer tie up the main thread. Terminal reads return `busy` after five seconds instead of hanging, closing a terminal can no longer deadlock, and quit no longer waits on analytics. Dozens of new background workspaces load one at a time. ([#507](https://github.com/Stage-11-Agentics/c11/pull/507), [#514](https://github.com/Stage-11-Agentics/c11/pull/514), [#526](https://github.com/Stage-11-Agentics/c11/pull/526), [#530](https://github.com/Stage-11-Agentics/c11/pull/530), [#543](https://github.com/Stage-11-Agentics/c11/pull/543), [#550](https://github.com/Stage-11-Agentics/c11/pull/550), [#569](https://github.com/Stage-11-Agentics/c11/pull/569), [#575](https://github.com/Stage-11-Agentics/c11/pull/575))
- **Agent TUIs that animate their title** no longer trigger a metadata write and title bar refresh several times a second. ([#513](https://github.com/Stage-11-Agentics/c11/pull/513))
- **Claude's Stop hook reads only the end of the transcript**, so its cost no longer grows over multi-day sessions. ([#500](https://github.com/Stage-11-Agentics/c11/pull/500))
- **Git watchers stop with their shell**, and branch reporting no longer competes with an agent's commit for `index.lock`. ([#515](https://github.com/Stage-11-Agentics/c11/pull/515))
- **`read-screen` on a panel that has never been shown** waits for the terminal to start instead of failing. ([#511](https://github.com/Stage-11-Agentics/c11/pull/511))
- **Commands land on the right workspace.** A `cd` in a background window updates its own workspace, a caller from another window can no longer close a workspace it does not own, closing an unfocused area keeps your focus where it was, and `window.close` reports `invalid_state` while a close sheet is open. ([#505](https://github.com/Stage-11-Agentics/c11/pull/505), [#555](https://github.com/Stage-11-Agentics/c11/pull/555), [#556](https://github.com/Stage-11-Agentics/c11/pull/556), [#561](https://github.com/Stage-11-Agentics/c11/pull/561), [#568](https://github.com/Stage-11-Agentics/c11/pull/568))
- **Browser panels survive a web content crash** without hanging or reopening in a loop. ([#501](https://github.com/Stage-11-Agentics/c11/pull/501))
- **Safari history import works on current Safari.** It imported nothing because of a missing column. ([#558](https://github.com/Stage-11-Agentics/c11/pull/558))
- **Updates work on macOS 26.** Sparkle 2.9.3 fixes the updater helper error 4005. ([#518](https://github.com/Stage-11-Agentics/c11/pull/518))
- **A Claude event no longer clears a neighboring panel's waiting notice**, plan approval shows as waiting, and the Notification Command receives workspace, panel and kind variables. ([#506](https://github.com/Stage-11-Agentics/c11/pull/506))
- **The bundled agent wrappers no longer re-enter one another**, `c11 claude-teams` restores default SIGPIPE handling for Claude, and OpenCode skills no longer write persistent plugin files. ([#517](https://github.com/Stage-11-Agentics/c11/pull/517), [#547](https://github.com/Stage-11-Agentics/c11/pull/547))
- **A narrow area can always close its panel.** The close control stays reachable in the panel sheet, folded bar, Rail bar and Rail rows. ([#551](https://github.com/Stage-11-Agentics/c11/pull/551), [#590](https://github.com/Stage-11-Agentics/c11/pull/590))
- **Smaller fixes.** Rail tip Undo now clears the area's rail, divider darkening keeps the right hue for dynamic colors, theme colors written as RGBA literals keep their alpha, browser panels append at the right position, and `mailbox --help` prints help. ([#497](https://github.com/Stage-11-Agentics/c11/pull/497), [#552](https://github.com/Stage-11-Agentics/c11/pull/552), [#559](https://github.com/Stage-11-Agentics/c11/pull/559), [#560](https://github.com/Stage-11-Agentics/c11/pull/560))
- **The panel right-click menu's Copy item is translated** in all six locales instead of reading "Copy panel:N" in English. ([#609](https://github.com/Stage-11-Agentics/c11/pull/609))
- **`browser fill` and `browser type` no longer type their flags.** `fill <field> "" --snapshot-after` clears the field and takes the snapshot, instead of typing ` --snapshot-after`. ([#609](https://github.com/Stage-11-Agentics/c11/pull/609))

### Removed

- **Close Workspaces Above and Close Workspaces Below.** ([#479](https://github.com/Stage-11-Agentics/c11/pull/479))
- **The `c11 ssh` remote command relay.** Running `c11` inside an ssh workspace now prints that it is unavailable. SSH terminals and the browser proxy still work. ([#490](https://github.com/Stage-11-Agentics/c11/pull/490))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.67.0] - 2026-10-01

Headline: **A redesigned tab bar, and a new vocabulary: workspace, area, tab.** The tab bar scrolls, opens a full-width drawer of every tab with its agent, status and clocks, and can dock as a rail. Across the UI and CLI, a split region is now an area and a terminal, browser or markdown view is a tab. Old names keep working.

### Added

- **A redesigned tab bar.** When tabs overflow, the strip scrolls sideways with edge fades and folds into a solid count block only when under 150pt remain for tabs. The count cell sits on every bar, shows an attention dot, and opens a drawer the full width of its area. The drawer is a grid: tab number, title and description, an agent tag (`Harness · model`), a status with how long that state has held, and clocks. Columns drop by width, so a narrow area still reads cleanly. Rows drag out to other areas, reorder in place, and link to their tab on hover. Drops show a dashed ghost slot where the tab will land, and the empty gap next to the last tab now accepts drops. The title bar under the tabs shows only a live description, and takes no height when there is none. Tabs show their number in mono instead of an `N: ` prefix. The drawer slides open in about 120 ms, and skips the motion under Reduce Motion. ([#459](https://github.com/Stage-11-Agentics/c11/pull/459), [#462](https://github.com/Stage-11-Agentics/c11/pull/462), [#465](https://github.com/Stage-11-Agentics/c11/pull/465)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **A Rail layout for tabs.** A new setting, Settings > General > Tabs & Areas > Tab Layout, switches between Tabs (default) and Rail. In Rail, the count cell toggles a vertical tab list docked on the area's left edge that pushes the content over. Rows scroll, reorder and drag out to other areas. Whether each area's rail is open is remembered across relaunch. ([#465](https://github.com/Stage-11-Agentics/c11/pull/465)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **A rare tip introduces the rail.** When an area's tab bar overflows often, a small popover under the count cell explains the tab list and offers Try Rail. Try Rail switches every area to Rail and turns the popover into Undo, which puts Tabs back everywhere. Don't show again is the only dismissal, and ignoring the tip waits 30 days. ([#474](https://github.com/Stage-11-Agentics/c11/pull/474)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Agent tabs show the model they are actually using.** The tab drawer's `Harness · model` tag is now read from the harness's own session files, so a mid-session `/model` switch shows up. This covers Claude Code, Codex, pi, omp, Grok and opencode. Kimi and GitHub Copilot report that detection is unsupported rather than guessing. Reads are bounded, off the main thread, and ride the existing 10 s agent sweep. The raw id is available as `model_detected` in `c11 get-metadata` and in `sidebar-state`. ([#463](https://github.com/Stage-11-Agentics/c11/pull/463)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Per-tab clocks.** Each tab records when you last looked at it (`last_seen_at` and `being_seen` in `c11 tree --json`), and the drawer's Active clock now means "how long since something was added to this tab", per tab type. Extra clocks (`touched`, `turn`, `tools`, `tokens`) are opt in through the `c11.tabSheet.clocks` default. ([#461](https://github.com/Stage-11-Agentics/c11/pull/461), [#462](https://github.com/Stage-11-Agentics/c11/pull/462), [#463](https://github.com/Stage-11-Agentics/c11/pull/463)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **The New Workspace picker is a fast path.** A click selects and never scrolls, and a double-click creates. Pins are tiles above the list, with Cmd+1 to 9 creating from pin N and drag to reorder. Search is built in. A query starting with `~` or `/` becomes a path, with Tab completing folders. A green dot marks directories that already have a workspace open, and Option-double-click switches to it. Missing directories show struck through and refuse to create. Recents now hold 250 directories, and the cap can no longer evict a pin. A right-click menu offers New workspace here, Pin, Reveal in Finder, Copy path and Remove from recents. The picker offers the four standard layouts. ([#457](https://github.com/Stage-11-Agentics/c11/pull/457)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Recents and workspace creation from the CLI.** `c11 workspace recents list [--pinned] [--json]`, `recents pin|unpin|remove`, and `c11 workspace new --dir <path|query> [--layout] [--name] [--agent]` share the picker's model and ranking. Ties fail loudly with candidates, and creation does not steal focus. ([#457](https://github.com/Stage-11-Agentics/c11/pull/457)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Workspace root is visible and editable from the workspace.** An info button in the title bar opens a popover with the root and the focused directory, with Change, Use Focused Directory and Clear. The sidebar row menu has a matching Workspace Root submenu. `c11 get-workspace-root [--json]` pairs with `set-workspace-root`, `c11 tree` shows `root=` on workspace lines, and `new-tab --cwd` is now honored. A workspace with no root adopts the first directory its focused shell reports, once. ([#453](https://github.com/Stage-11-Agentics/c11/pull/453)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Horizontal scroll over the sidebar steps between workspaces.** A mouse's horizontal wheel, Shift+wheel or a two-finger sideways swipe moves to the next or previous workspace, with wrap-around, like the Next and Previous Workspace actions. Vertical scrolling is untouched, and a vertical scroll that drifts sideways never switches. ([#464](https://github.com/Stage-11-Agentics/c11/pull/464)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Session history.** The first time c11 is about to overwrite or remove a session file in a launch, it copies it to `session-history/` beside it, keeping the newest 10. To recover, quit c11, copy the wanted file from `~/Library/Application Support/c11/session-history/` over `session-<bundle id>.json`, and relaunch. ([#467](https://github.com/Stage-11-Agentics/c11/pull/467)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Changed

- **The vocabulary is workspace, area, tab.** The UI and CLI now say workspace → area → tab. An area is a split region, and a tab is a terminal, browser or markdown view. The sidebar entry stays a workspace. 88 English strings and their translations change, Settings > Surfaces becomes Tabs & Areas, and "Show Surface IDs in Tab Titles" becomes "Show Tab Numbers in Tab Titles". The CLI gains canonical `new-tab`, `list-areas`, `focus-area`, `close-tab`, `move-tab` and more, with `--tab`, `--area`, `--before-tab`, `--after-tab` and `--in-tab`. Socket methods are now `tab.*` and `area.*`. `C11_TAB_ID` and `C11_TAB_NUM` are the canonical environment variables. Old command names, flags, refs (`surface:` and `pane:`) and socket methods keep working as hidden aliases, and JSON keeps the old keys beside the new ones for one release. List-row ref values now print `tab:N` and `area:N`. The new CLI also works against an older app. ([#472](https://github.com/Stage-11-Agentics/c11/pull/472)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Breaking for scripts: `--tab` now names a tab.** On `set-status`, `clear-status`, `list-status`, `set-progress`, `clear-progress`, `log`, `clear-log`, `list-log` and `sidebar-state`, `--tab` means a tab. A workspace ref or workspace UUID passed as `--tab` keeps its workspace meaning. A bare integer `--tab`, formerly a workspace index, now fails as ambiguous: use `--workspace N` or `tab:N`. From a shell outside c11, `--tab tab:N` needs `--workspace`. `--surface` and `--panel` from outside c11 now error instead of silently acting on the selected workspace. ([#472](https://github.com/Stage-11-Agentics/c11/pull/472)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **A workspace root decides where every new terminal starts.** A new tab, a split, and the tab-bar agent button used to follow the focused shell's directory, so a shell that had `cd`'d elsewhere pulled new agents with it. They now start in the workspace root, or in the focused tab's directory when the root is missing or cleared. Pass `--cwd .` to follow the shell, or clear the root. A new workspace created without a directory starts in the selected workspace's root. ([#453](https://github.com/Stage-11-Agentics/c11/pull/453)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Every quit asks first.** App-menu Quit, Dock Quit, the menu bar extra and AppleScript quit now show a sheet, where only Cmd+Q did before. Cancel is the default, so Return and Escape keep c11 open. The Cmd+Q checkbox is gone, and the Warn Before Quit setting is the only opt-out. Restarts, Sparkle updates and logout do not prompt. ([#456](https://github.com/Stage-11-Agentics/c11/pull/456)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Closing a window or a real workspace asks first.** The red close button, File > Close All and Cmd+Ctrl+W show a sheet with Cancel as the default. Closing a workspace asks unless it is a single idle terminal, so Cmd+Shift+W prompts more often. Destructive confirm cards and legacy close alerts default to Cancel, and Cmd+D no longer accepts a close. Closing the last window may pause up to 5 seconds while the session snapshot is saved, as quit already did. ([#469](https://github.com/Stage-11-Agentics/c11/pull/469)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Destructive commands no longer fall back to the focused target.** Closing or acting on a surface, workspace or window with an empty or stale ref now returns `not_found` or `empty_ref` and closes nothing. An agent whose `C11_WORKSPACE_ID` points at a closed workspace gets `not_found` instead of acting on the selected workspace. The CLI refuses an explicitly empty ref. ([#469](https://github.com/Stage-11-Agentics/c11/pull/469)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **The resume picker no longer costs you the previous session.** Autosave is held while the picker is open, so Skip, a partial resume, or quitting with the picker up no longer destroys the session. Esc does nothing in the picker. Skip takes a click, and Return still resumes the selection. ([#467](https://github.com/Stage-11-Agentics/c11/pull/467)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Fixed

- **Closing the last window keeps your session.** It used to delete the session file, so nothing came back on relaunch. The window's full session is now written as it closes. If you open a new window before quitting, that replaces the kept snapshot. ([#469](https://github.com/Stage-11-Agentics/c11/pull/469)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Agent detection works for long binary paths.** A `claude` binary at a long absolute path was classified `unknown`, because `ps` clips its command column to 16 characters and the parser misread a padded tty column. Detection now uses the full argv[0] and `proc_pidpath`. ([#471](https://github.com/Stage-11-Agentics/c11/pull/471)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Picking "Grok latest" in Edit Launch Agents selects Grok Build.** That row is OpenRouter's `grok-latest` alias, which the `grok` CLI rejects as an unknown model id. The editor now selects the Grok Build harness with the newest model the CLI publishes, and router-only xAI ids stay on the routers that publish them. ([#468](https://github.com/Stage-11-Agentics/c11/pull/468)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Removed

- **Close Other Workspaces.** It is gone from the Workspace menu, the command palette and the sidebar context menu, and `workspace-action close_others` is removed from the socket. Close Workspace, Close Workspaces Above and Close Workspaces Below stay. ([#456](https://github.com/Stage-11-Agentics/c11/pull/456), [#458](https://github.com/Stage-11-Agentics/c11/pull/458), [#469](https://github.com/Stage-11-Agentics/c11/pull/469)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.66.1] - 2026-09-13

Headline: **Background agent terminals stop burning the efficiency cores.**

### Fixed

- **Hidden terminals no longer rebuild every frame.** A terminal in a workspace you were not looking at still re-shaped and re-laid-out its cells on every burst of output; only the final draw was skipped. With dozens of agents streaming in background tabs those hidden renderers, all at utility priority, pinned all four efficiency cores on an M-series Mac while the performance cores sat idle, and the load average climbed past 100 with the CPU 60% idle. The Ghostty engine now skips the frame rebuild entirely for an occluded surface and rebuilds once on the way back, so switching to that workspace still shows current output. Measured on a streaming terminal: 20 render samples per 5 s while visible, 0 while hidden. Backport of upstream Ghostty [14d9e600a](https://github.com/ghostty-org/ghostty/commit/14d9e600a). ([#444](https://github.com/Stage-11-Agentics/c11/pull/444)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **A workspace you switch away from now reliably throttles its terminals.** The active ↔ throttled flip that tells the engine a surface is hidden was fired from inside the deselected workspace's SwiftUI subtree, which macOS keeps hidden and often never re-evaluates, so the "hidden" edge was lost about three times in four: on a nine-workspace session, seven of the hidden workspaces' selected terminals still reported themselves visible and kept rendering, and the frame-rebuild fix above never engaged for them. The flip is now driven from the workspace model on every selection change, including a tab selected inside a workspace you are not looking at. ([#447](https://github.com/Stage-11-Agentics/c11/pull/447)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **The sidebar's per-terminal CPU/MEM reader no longer scans every process on the machine.** To learn which process is in the foreground of each terminal, c11 listed every pid on the system and inspected each one, once per terminal, every two seconds. With 38 terminals and 1,100 processes that was about 44,000 kernel calls per cycle, a whole core spent in `proc_pidinfo`, and contention on the kernel's process list for every command any agent launched. It now asks the kernel for just the pids on that terminal's tty in a single call. ([#445](https://github.com/Stage-11-Agentics/c11/pull/445)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.66.0] - 2026-09-13

Headline: **A browser wait no longer freezes every other c11 command.**

### Fixed

- **Browser waits run off the main thread.** Since 0.65.1 a `browser wait` or `browser eval` on a loaded page was bounded, but for its whole duration every other socket command still queued behind it: `c11 tree`, `read-screen`, `send` and focus all stalled until the wait resolved, and one agent's 20-second wait measured as a 10-second stall for everyone else. The wait, eval and download-wait family now runs on the caller's own socket thread, with each WebKit call hopping to the main thread only for the instant it takes. During the same 20-second unmet wait, `c11 tree` now answers in 0.14 s, two waits on different surfaces resolve independently, and a timeout can no longer be reached by a late result. The legacy `send` and `send_key` commands, which could wait on a terminal surface the same way, got the same treatment. ([#442](https://github.com/Stage-11-Agentics/c11/pull/442)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.65.2] - 2026-09-12

Headline: **c11 warns before a main-thread wedge lands, and its hang log can no longer eat your disk.**

### Fixed

- **The hang log is capped.** During a sustained main-thread stall the watchdog wrote a full backtrace every five seconds with no ceiling, about 23 MB a minute; one wedge left a 238 MB file behind. `~/Library/Logs/c11/hang.log` now rotates at 32 MiB, keeping two archived generations, so the whole set stays under roughly 96 MiB. Rotation waits for the end of a hang episode where it can, so a single timeline is not split across files. ([#435](https://github.com/Stage-11-Agentics/c11/pull/435)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **A run of short hangs with the same cause is reported before the long one.** The 25-minute stall fixed in 0.65.1 was preceded by seven shorter episodes sharing one stack signature, and none of them surfaced anywhere. Three same-signature episodes inside ten minutes now emit a `hang.precursor` record to the hang log, to the `c11 events` stream so a watching agent can react, and once to Sentry grouped with the wedge it predicts. Idle-main-thread episodes never count. ([#436](https://github.com/Stage-11-Agentics/c11/pull/436)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **`c11 browser download wait --path` no longer misses a file written in place.** The wait watched only the destination's parent directory, which produces no event when an existing file's contents change, so a download created empty and then filled ran to its full timeout. It now also watches the file itself as soon as it appears, and resolves as soon as it has bytes. ([#437](https://github.com/Stage-11-Agentics/c11/pull/437)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.65.1] - 2026-09-11

Headline: **A patch that stops c11 leaking memory on every terminal read, and keeps browser-driving agents from freezing the app.**

### Fixed

- **Every terminal text read leaked its buffer.** The Ghostty engine's `ghostty_surface_free_text` export took one argument while its own header promised two, so the text returned by `c11 read-screen`, selection reads and copy was never freed. A full-scrollback read retained about 500 KB each time, and a long-running c11 serving agents that read screens all day grew without bound. The fork now matches upstream's signature: the same 50-read workload that retained 26 MB before retains 0 bytes after. ([#430](https://github.com/Stage-11-Agentics/c11/pull/430))
- **A browser JS eval on a never-loaded web view no longer freezes the socket control plane.** Against a browser surface that had never been asked to load anything, every `browser eval` or `browser wait` burned its entire timeout holding the main thread, and every other `c11` command and the UI waited with it; one agent fleet lost the app for 25 minutes that way. Such calls now fail fast with a `no_document` error (0.14 s instead of 120 s in validation), `browser download.wait` resolves as soon as its download lands instead of only at timeout, and `timeout_ms` is capped at 120 s so a typo can no longer be an unbounded outage. A legitimate wait on a loaded page still holds main-thread socket commands for its (now bounded) duration; that residual is tracked as C11-217. ([#433](https://github.com/Stage-11-Agentics/c11/pull/433))
- **Socket-driven `http://` navigation says what it did.** Since 0.64.0 a plain-http navigation that could not prompt was denied silently, so an agent could not tell "the page failed" from "c11 refused to navigate". `browser navigate`, `open-split` and `url get` now report the disposition (`proceeded`, `prompted`, or an `insecure_http_blocked` error naming host, reason and remedy), and a new `--allow-insecure-http` flag on `browser open|goto` consents to one navigation to one host without adding it to the allowlist. Loopback hosts remain allowed by default. Also fixes the one-time bypass being consumed before WebKit's own policy check, which cancelled a navigation that had just been granted. ([#431](https://github.com/Stage-11-Agentics/c11/pull/431))

## [0.65.0] - 2026-09-11

Headline: **c11 stops growing by gigabytes a day when something stays connected to its socket.**

### Fixed

- **Memory no longer climbs for as long as a client holds its connection open.** Each socket connection is served on its own thread, and a thread's autorelease pool is only emptied when that thread exits — so a dashboard, deck, or status display that connects once and stays connected pinned every command's JSON buffers until it disconnected. One measured install was leaking about 3 GB/day and had reached 12.5 GB after six days of uptime. Commands now release their memory on every pass through the connection loop, as do the socket accept loop and the hang-monitor watchdog. ([#428](https://github.com/Stage-11-Agentics/c11/pull/428)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.64.0] - 2026-08-12

Headline: **The app stops wedging, and the A button actually launches an agent.** Four separate paths that could freeze c11's main thread — for minutes, and in one measured episode for nearly seven hours — are closed, while the A button goes from silently dead to a one-click launcher whose every refusal states a reason.

> Note: 0.62.x and 0.63.0 were never published. If you are coming from 0.61.0, this release carries everything since.

### Added

- **The A button is now a split agent launcher.** Click the main zone to launch the effective default, or use press-and-hold, right-click, or the new caret to open a keyboard-ready picker for your saved configurations and launch stats. The picker stays anchored to the button, scrolls long shortlists, explains unavailable harnesses inline, and keeps digit launch shortcuts aligned. ([#355](https://github.com/Stage-11-Agentics/c11/pull/355), [#357](https://github.com/Stage-11-Agentics/c11/pull/357), [#395](https://github.com/Stage-11-Agentics/c11/pull/395), [#396](https://github.com/Stage-11-Agentics/c11/pull/396), [#397](https://github.com/Stage-11-Agentics/c11/pull/397), [#412](https://github.com/Stage-11-Agentics/c11/pull/412)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Agent model prices can appear directly in the picker.** The new file-first `c11 model-costs` commands let agents maintain a provenance-stamped API-price catalog without launching the app; the cost column reads it fresh on every open and disappears completely when no prices are available. ([#396](https://github.com/Stage-11-Agentics/c11/pull/396)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Agent-state marks explain themselves.** Hover help, accessibility copy, and Surface Details now describe Working, Waiting, Idle, and Cold in plain language, including trustworthy locale-aware durations and flagged or suppressed modifiers. ([#394](https://github.com/Stage-11-Agentics/c11/pull/394)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Changed

- **Kimi launches fully autonomous.** `--yolo` auto-approves tool calls but still lets Kimi stop to ask questions; `--auto` is its fully autonomous permission mode, which is the posture c11 wants for an agent it dispatches. Launch and resume rails both moved. ([#393](https://github.com/Stage-11-Agentics/c11/pull/393)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **The sidebar footer floats cleanly over the workspace rail.** Cards fade beneath a bottom blur scrim, the Waiting Agents cluster has balanced margins, card spacing is roomier, and the little-used previous/next arrow row is gone; keyboard workspace navigation is unchanged. The sidebar also suppresses the phantom system scroll indicator without disabling scrolling. ([#391](https://github.com/Stage-11-Agentics/c11/pull/391), [#392](https://github.com/Stage-11-Agentics/c11/pull/392)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **The Markdown tab-bar button can be hidden without disabling Markdown surfaces.** A dedicated setting reclaims the toolbar slot while leaving markdown available through the CLI, socket, and command palette. ([#397](https://github.com/Stage-11-Agentics/c11/pull/397)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **The launch picker is three things, and the config editor reads Provider → Model → Effort → Harness.** The picker is a header, your saved agent rows, and one `Edit Launch Agents` footer; the RECENT section and follow-recent mode are gone, along with their on-disk schema. Recent launches keep being recorded as telemetry rather than feeding resolution. In the editor, Provider is now a real axis instead of a label derived from harness, and harness comes last, filtered to what the chosen model supports. ([#412](https://github.com/Stage-11-Agentics/c11/pull/412)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **c11 sends far less crash telemetry, and groups what it does send by the right stack.** The Sentry client now holds a client-side daily event budget with a separate sub-cap on hang reports, so one wedged install can no longer drain the allowance for everybody, and the CLI's long-dead DSN is gone. Main-thread hang reports fingerprint on the wedged stack rather than the watchdog's, which splits what had collapsed into a single issue back into the distinct hangs behind it. ([#401](https://github.com/Stage-11-Agentics/c11/pull/401), [#402](https://github.com/Stage-11-Agentics/c11/pull/402), [#404](https://github.com/Stage-11-Agentics/c11/pull/404)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **A slow heartbeat behind an unwatched window is no longer reported as a hang.** Main parked at the top of an idle run loop is an app ready to handle your next click, not a freeze — and off-screen it is App Nap and timer coalescing working as designed. That pattern was 46.5% of all captured hang episodes and none of it was a freeze anyone could see; it now reports only when a window is actually in front of you. What does get reported carries the frames that name the wedge. ([#411](https://github.com/Stage-11-Agentics/c11/pull/411), [#413](https://github.com/Stage-11-Agentics/c11/pull/413)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Fixed

- **The `c11` CLI no longer crashes when whatever was reading its output goes away.** Writing to a closed pipe raised an Objective-C exception, and because such an exception cannot unwind through Swift frames it went straight to `abort()` — so a CLI invocation whose terminal or agent had just exited died with SIGABRT and a crash report instead of finishing quietly. Every CLI write now goes through a `write(2)` path where a vanished reader is an ordinary return value. Most visible when c11 itself is shutting down, which is exactly when in-flight commands lose their pipes. ([#419](https://github.com/Stage-11-Agentics/c11/pull/419)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **The A button was dead, and now every refusal to launch says why.** A pinned default that had drifted to a custom harness with no command resolved to an empty command string, and the launch path returned silently — no surface, no error, nothing. Both halves are closed: the read side heals a drifted factory seed and refuses to pin an unlaunchable config, the write side refuses to save one, and any decline now writes its reason into the picker's notice bar instead of vanishing. A bare A-click that cannot launch *opens* the picker with the reason pre-seeded, landing you where you can fix it. ([#412](https://github.com/Stage-11-Agentics/c11/pull/412)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **A browser prompt can no longer freeze the entire app.** Four browser paths — the `http://` navigation warning, JavaScript alert/confirm/prompt, and their popup-window twins — fell back to an app-modal alert whenever no window was available to sheet onto. Since browser surfaces are routinely driven over the socket with the window backgrounded, that meant a nested run loop on the main thread holding every terminal, pane, and agent hostage behind a dialog nobody could see: measured at a median of 8.5 minutes and a maximum of 6.8 hours. Sheet hosting now searches all app windows, and when there genuinely is no window to ask on, the decision resolves with its safe default (navigation denied, nothing added to the allowlist) instead of prompting. ([#417](https://github.com/Stage-11-Agentics/c11/pull/417)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Menu-bar visibility changes no longer stall the app on LaunchServices.** Reading the app's activation policy on every `UserDefaults` change forwarded into a synchronous LaunchServices XPC round-trip from the main thread, with nothing bounding the wait — observed stalling for 23 seconds. ([#414](https://github.com/Stage-11-Agentics/c11/pull/414)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

- **A launch command from an older release no longer sticks forever.** The launch rails compose from the operator's saved per-agent command, and editing any one agent in Settings pickles every agent's then-current factory default into UserDefaults — so a factory command that later gained a flag left existing operators launching the old line, silently, on every launch. Kimi went bare → `--yolo` → `--auto` and OpenCode bare → `--auto` this way; a saved command that still exactly matches a previous release's default is now carried forward, while anything hand-edited is left untouched. ([#393](https://github.com/Stage-11-Agentics/c11/pull/393)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **A Codex sub-agent finishing no longer pulls its parent surface into Waiting.** Codex's legacy `notify` callback fires for child threads as well as the root one, and c11 had no way to tell them apart. The callback payload now rides along with the notification, and c11 delivers it only when the payload's `thread-id` matches the thread it captured for that surface; anything else is dropped. ([#399](https://github.com/Stage-11-Agentics/c11/pull/399)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Replying to a flagged surface clears its flag on the first keystroke.** Flag events also retain the raising surface's identity, and the banner dismiss control now has the same clear hover, tooltip, and accessibility treatment as a tab close button.
- **Automatic updates work again.** The GhosttyKit build workflow published its xcframework tarball as a normal release, so the newest one captured GitHub's "latest" pointer. Sparkle's feed resolves through `releases/latest/download/appcast.xml`, which then pointed at a release carrying no appcast, and every shipped c11 failed its update check with `SUDownloadError 2001`. Artifact releases are now created as prereleases with `--latest=false`, and the three existing ones were corrected. ([#406](https://github.com/Stage-11-Agentics/c11/pull/406)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **A display change can no longer wedge the app permanently.** `ghostty_surface_set_display_id` pushed `.forever` into a 64-slot renderer mailbox from the main thread, so once that mailbox filled the main thread blocked with no timeout and never recovered: force-quit was the only exit. Observed in the wild as a single process wedged for nearly fourteen hours. ([#403](https://github.com/Stage-11-Agentics/c11/pull/403)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Agent launches now keep working-directory intent and project configuration aligned.** `launch-agent` resolves explicit cwd, workspace root, then launching surface; linked worktrees proceed with a named path-bearing warning on stderr and in JSON. Project `.c11/agents.json` lookup follows that same resolved cwd instead of the GUI app process, reports its matched `config_source`, and the legacy `default-agent launch --in-surface` rail follows the target surface too. ([#407](https://github.com/Stage-11-Agentics/c11/pull/407)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.61.0] - 2026-07-29

Headline: **Agents keep their posture across a restart, and the sidebar tells you which one needs you.** Resuming a session no longer drops it into approval prompts, OMP and Grok now come back as the exact conversation you left, and a rebuilt lifecycle vocabulary plus flaggable attention make a large fleet readable at a glance.

### Added

- **Agents can be flagged for attention, and routine noise can be suppressed.** A flag is a sticky, canonical reason that puts a surface at the front of the ⌥V queue and into an on-demand Flagged Agents sidebar row; suppression keeps routine completions readable without pulling the surface into waiting. ([#387](https://github.com/Stage-11-Agentics/c11/pull/387)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **OMP and Grok sessions survive a restart by exact identity.** c11 captures each one's real session id and persisted path, then resumes that conversation rather than starting a fresh one. ([#377](https://github.com/Stage-11-Agentics/c11/pull/377)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Changed

- **One lifecycle vocabulary across workspace pulse rows and surface tabs.** Working, waiting, idle, and cold each get a fixed shape and slot on a shared 9pt hard-edged ramp, with a shared animation clock and a new Static marks setting for anyone who wants the motion off. Reduce Motion, pane collapse, and tab overflow all gate the animation automatically. ([#386](https://github.com/Stage-11-Agentics/c11/pull/386)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Fixed

- **Resuming an agent no longer drops it into permission prompts.** A restored pane now carries the same auto-approve posture its freshly launched twin had. Codex, OpenCode, Kimi, OMP, and GitHub Copilot were all affected; every launch and resume rail now composes the flag from one shared table. ([#384](https://github.com/Stage-11-Agentics/c11/pull/384)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Launching an OpenCode agent gives you a real interactive session.** `launch-agent --type opencode` invoked OpenCode's one-shot batch runner, so it either answered once and exited or, with no prompt, failed outright and left a dead shell. It now starts the interactive TUI and delivers the initial prompt correctly.

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.60.2] - 2026-07-27

Headline: **Agent activity icons stay truthful across the whole fleet.** Codex, OpenCode, Pi, and Grok now drive their live/idle state from the agent loop, keeping the top surface tabs and workspace sidebar in sync with what each agent is actually doing.

### Fixed

- **Live/idle indicators now follow the real agent loop for Codex, OpenCode, Pi, and Grok.** Agents no longer appear idle while they are working: the icon in the top surface tabs and each workspace's sidebar pulse updates when work starts and settles when the agent is ready again. — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.60.1] - 2026-07-26

Headline: **Busy workspaces stay legible, and untouched agents go Cold on a clock.** Workspace cards hold their shape at any agent count, while a live agent becomes Cold only after the configured dormancy interval.

### Fixed

- **Workspace cards stay inside the sidebar however many agents a workspace holds.** Past roughly nine agents the card ran edge to edge, lost its border, and shifted far enough left that the title and every metadata line were cut off by the window. The agent-state marks now compress to fit, falling back to a `+N` count on a very large roster, and the card's geometry is enforced structurally so no future row can break it. ([#374](https://github.com/Stage-11-Agentics/c11/pull/374)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Workspace card titles use the room they have.** Every card reserved space for accessories it was not showing, truncating titles roughly 17pt early. ([#374](https://github.com/Stage-11-Agentics/c11/pull/374)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **The sidebar does less work per frame on workspaces with many agents.** Reading one metadata value no longer converts a surface's entire source map, and the workspace roster no longer looks the same value up twice per surface. ([#374](https://github.com/Stage-11-Agentics/c11/pull/374)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Exited agents return to terminal presentation instead of becoming Cold.** When an agent process exits and leaves its shell behind, the surface is classified as a terminal again rather than lingering as a dormant agent.
- **Agent notifications no longer suppress one another across a workspace.** Grok and Codex surfaces keep their native notifications when a Claude surface is open beside them.
- **Agent launch checks stay responsive while c11 is busy.** The lightweight socket ping used by agent wrappers no longer waits behind unrelated UI work and incorrectly treats a live c11 instance as unavailable.

### Changed

- **Workspace cards count every surface, not just agents and terminals.** The card's census separates agents from everything else the workspace holds, browsers and markdown surfaces included: `9 agents, 4 other surfaces`. A workspace with no agents just reads `4 surfaces`. ([#374](https://github.com/Stage-11-Agentics/c11/pull/374)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Live agents become Cold after a configurable untouched interval, defaulting to ten minutes.** Submitting a task or receiving lifecycle activity resets the clock.
- **Settings exposes only the understandable “Agents Go Cold After” control.** Status-pill staleness and expiry still work, but their decay thresholds remain internal instead of appearing as separate operator controls.

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.60.0] - 2026-07-24

Headline: **Agent activity is legible at a glance.** Surface tabs show each agent's state and workspace cards roll their agents into a compact pulse, so active, waiting, and idle work reads without opening every pane. This release also adds a typed `c11 launch-agent` command with a saved launch-configuration library on the CLI, global terminal font controls, exact Codex conversation restore at scale, and a fix for a high-surface-count autosave stall.

### Added

- **Saved launch configurations describe the whole agent launch.** A reusable recipe can combine harness, model, effort, provider/router, a three-mode system prompt, and a launch prompt; config-first composition resolves the effective launch and records local usage stats. Manage the library through `c11 config` and the `config.*` socket family. ([#350](https://github.com/Stage-11-Agentics/c11/pull/350), [#351](https://github.com/Stage-11-Agentics/c11/pull/351), [#352](https://github.com/Stage-11-Agentics/c11/pull/352), [#353](https://github.com/Stage-11-Agentics/c11/pull/353), [#354](https://github.com/Stage-11-Agentics/c11/pull/354)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **`c11 launch-agent` is a first-class typed launch command.** Agents and scripts can launch a chosen harness through the same `agent.launch` path used by c11 instead of composing terminal input themselves. ([#346](https://github.com/Stage-11-Agentics/c11/pull/346)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Agent state is visible where you scan.** Surface tabs show each agent's state, and workspace cards roll their agents into a compact pulse so active, waiting, and idle work is legible without opening every pane. Wrapper-less agent processes are detected too. ([#360](https://github.com/Stage-11-Agentics/c11/pull/360), [#366](https://github.com/Stage-11-Agentics/c11/pull/366)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **One font-size control can tune every terminal.** Use the Pane menu, command palette, or the default ⌃⌘+ / ⌃⌘− / ⌃⌘0 shortcuts to increase, decrease, or reset terminal text globally. ([#368](https://github.com/Stage-11-Agentics/c11/pull/368)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Surface IDs appear in tab titles** so a visible tab can be addressed by voice or message without first querying the workspace tree. ([#345](https://github.com/Stage-11-Agentics/c11/pull/345)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Blueprint terminal leaves can opt into immediate submission** with `submit: true`, allowing a restored or scripted terminal to send its initial input rather than only typing it. ([#359](https://github.com/Stage-11-Agentics/c11/pull/359)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **A maintainer computer-use skill now ships with c11.** The installable `c11-computer-use` skill defines tagged-build, screenshot, focus, and human-readability validation for the real macOS UI. ([#369](https://github.com/Stage-11-Agentics/c11/pull/369)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Changed

- **Creating a workspace is faster and clearer.** The New Workspace sheet has a gold Create action, a double-click hint, and Return-to-submit; clicking the spawn button now focuses the new surface even when its pane was not focused. ([#343](https://github.com/Stage-11-Agentics/c11/pull/343), [#344](https://github.com/Stage-11-Agentics/c11/pull/344)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **c11 remains a regular Dock app, with its menu-bar item hidden by default.** It stays visible in the Dock and app switcher while avoiding a redundant menu-bar icon unless you enable it. ([#367](https://github.com/Stage-11-Agentics/c11/pull/367)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Fixed

- **Session autosave no longer stalls the main thread at high surface counts.** Large fleets can persist without the save path freezing the app as it walks terminal state. ([#358](https://github.com/Stage-11-Agentics/c11/pull/358)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Mass session restore resumes the exact Codex conversations.** Restoring many Codex surfaces no longer cross-wires or loses their conversation identity. ([#364](https://github.com/Stage-11-Agentics/c11/pull/364)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.59.0] - 2026-07-14

Headline: **`c11 send` actually submits.** Sending a message to an agent in a background workspace — the normal fleet case, where only one workspace is on screen — used to type the text and silently drop the Return, so the message sat unsent in the composer while `send` reported OK. A briefed-looking agent that never received anything was the single biggest source of friction in multi-agent runs. That path is fixed four ways, and `send` now tells you what actually happened (`submitted` / `queued` / `delivered`) instead of only "bytes accepted."

### Added

- **Fresh Claude Code sessions get oriented to c11 automatically.** A session-start claude-hook injects a short c11 orientation into new Claude sessions, so an agent launched inside a c11 surface knows it can drive panes, report status, and target other surfaces without being told. ([#328](https://github.com/Stage-11-Agentics/c11/pull/328)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Changed

- **Waiting Agent button restyled.** The sidebar's next-notification control gets a gold lit state and a cleaner gap above the workspace-nav arrows. ([#329](https://github.com/Stage-11-Agentics/c11/pull/329)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Every workspace card now carries a rule-gray hairline outline** in the sidebar, so cards read as discrete surfaces at a glance. ([#331](https://github.com/Stage-11-Agentics/c11/pull/331)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Fixed

- **`c11 send` reliably submits — including into a background workspace.** Four defects fixed together: (1) the submit Return was dropped for any pane not in an on-screen window (the fleet case — a background agent got typed at but never submitted), now injected straight into Ghostty so it lands regardless of window; (2) multi-line briefs fragmented into one turn per line or tripped the TUI's paste heuristic and submitted nothing — prose now goes out as a real bracketed paste with a single trailing Return, so a brief arrives whole; (3) `send-key space` wrote nothing (keycode-only printable keys encoded to zero bytes) and now emits its character; (4) an empty or stale `--surface` ref silently misrouted to the caller's own input box and is now a hard error, while an explicit surface ref resolves across workspaces. `send` also reports `submitted` / `queued` / `delivered` rather than a bare OK. ([#340](https://github.com/Stage-11-Agentics/c11/pull/340)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Crash-recovery resume works for working directories with underscores** (or any non-alphanumeric character). A path like `~/Projects/my_app` no longer blocks a surface's conversation from resuming after a crash or force-quit. ([#330](https://github.com/Stage-11-Agentics/c11/pull/330)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.58.0] - 2026-07-08

The Truth & Stability release. Headline: **the sidebar stops lying.** Every status an agent reports now carries its age and visibly decays when it goes stale, and c11 itself derives a live working/idle state for every terminal from what it can observe externally — so a pane whose agent never self-reports (or stopped reporting twenty minutes ago) still shows the truth. Alongside it: a subscribable **events stream** (`c11 events tail`) so agents and tools can react to workspace changes instead of polling, **crash-proof session resume** (force-quit or crash, relaunch, your agent conversations come back), and the elimination of a class of main-thread hangs and silent write-misroutes on the socket.

### Added

- **Events stream — file-first pub/sub for the whole workspace.** c11 appends structured NDJSON events (surface created/closed, workspace selected, status/title/description/progress changes with their source tier, derived working/idle transitions, waiting-agent transitions, mailbox deliveries) to an append-only per-instance log, rotated at a size cap. `c11 events tail --follow --filter type=... --since ...` subscribes from the CLI; any process can consume the file directly — the envelope schema ships in `spec/`. Orchestrators and monitoring tools can now react in under a second instead of polling. ([#318](https://github.com/Stage-11-Agentics/c11/pull/318), [#322](https://github.com/Stage-11-Agentics/c11/pull/322)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Derived liveness — the sidebar shows what c11 observes, not just what agents claim.** c11 derives a working/idle state per terminal from PTY output flow and prompt state, with zero agent cooperation required. When an agent's self-reported status goes stale past its expiry, the derived state takes over the pill, visually marked as observed-not-claimed; when the agent reports again, its status resumes. ([#320](https://github.com/Stage-11-Agentics/c11/pull/320)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Status age and decay.** Self-reported status and progress pills carry a last-updated timestamp, dim past a staleness threshold, and gray out past expiry (defaults 5m/15m, tunable in settings), so a confident green "working" from forty minutes ago no longer reads as current truth. ([#320](https://github.com/Stage-11-Agentics/c11/pull/320)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Changed

- **Waiting Agent sidebar cluster restyled.** The next-notification control becomes a two-row Waiting Agent cluster with workspace prev/next arrows, a paper-fill lit state, and two-tier adaptive sizing. ([#320](https://github.com/Stage-11-Agentics/c11/pull/320)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Surface-scoped socket writes now reject empty or absent surface refs** (set-metadata, set-status, rename-tab, and the rest of the write family) instead of silently defaulting to the operator-focused surface. If you have automation that relied on the implicit fallback, pass `--surface "$C11_SURFACE_ID"` explicitly — the c11 skill has always taught this form. ([#319](https://github.com/Stage-11-Agentics/c11/pull/319)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Model and Effort agent-launch settings are now localized** in all six translations (ja, uk, ko, zh-Hans, zh-Hant, ru), closing the gap noted in 0.57.0. ([#313](https://github.com/Stage-11-Agentics/c11/pull/313)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Fixed

- **Crash-resume: agent conversations now survive a crash or force-quit.** Relaunching after a dirty shutdown recovers each surface's conversation via per-kind scrape with a persisted per-surface activity floor for disambiguation, and Codex sessions recover their real working directory (distinct-cwd Codex panes resume instead of reading as mutually ambiguous). Where resume is genuinely ambiguous, the surface says so with a specific diagnostic instead of silently starting fresh. Validated by a repeatable multi-kind force-kill acceptance harness (12 conversations, 4 agent kinds, kill -9: 49/49 checks green). ([#321](https://github.com/Stage-11-Agentics/c11/pull/321)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Session save no longer drops workspace conversations under load.** Saving read the conversation store once per workspace with a 2-second timeout each — under heavy telemetry load some reads lost the race and those workspaces persisted empty conversation lists. One bulk read per save ends the dice-rolls and cuts save-time main-thread blocking. ([#325](https://github.com/Stage-11-Agentics/c11/pull/325)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Two more main-thread-hang paths eliminated on the socket** (`pane.confirm`, `feedback.submit`, and a nested run-loop pattern), verified by a scripted multi-agent hook flood with the hang monitor clean — the same genre as the 0.55.0 beachball fix, now with a regression test that fails if main-thread sync work is reintroduced. ([#319](https://github.com/Stage-11-Agentics/c11/pull/319)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.57.0] - 2026-07-06

Feature release. Headline: **agents launched from c11 now boot straight to a ready prompt — zero orientation turn — and can hold a pinned model and reasoning effort.** Starting an agent from c11 (the A-button, a new workspace, or the socket) no longer types an orientation prompt and waits out a first turn: the agent comes up idle and ready at 0s dead-time, and c11 itself stamps the sidebar identity (agent type, model chip, and an "Awaiting first task" placeholder title). Settings → Agents gains **Model** and **Effort** dropdowns, so a c11-launched agent runs at a chosen model family and reasoning effort regardless of your ambient default. Alongside the app changes, the installable skill library (Settings → Agent Skills) grows substantially: the **Tone** and **Chord** workflow families, plus **Sounding**, **Resonance**, **venture-partner**, and **distribution**, and a reworked **lattice-orchestrator**.

### Added

- **Pin a default model for c11-launched agents.** Settings → Agents has a **Model** dropdown; a launched agent gets `--model <family>` injected at launch so it runs at your chosen model family regardless of the ambient default. Opt-in (unset = inherit) and scoped to c11's launch paths — typing `claude` yourself is untouched. ([#307](https://github.com/Stage-11-Agentics/c11/pull/307)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Pin a reasoning-effort level for c11-launched agents.** An **Effort** dropdown (Inherit / Low / Medium / High / Extra high / Max) sits beside Model; c11 injects `--effort <level>` at launch. Together they pin the full triple an agent runs at — harness + model family + effort. Opt-in and Claude Code-scoped. ([#311](https://github.com/Stage-11-Agentics/c11/pull/311)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **A large expansion of the installable skill library** (Settings → Agent Skills). New skills that now ship with c11: the **Tone** workflow (initiation / prototype / architect — idea → validated prototype → build contract), the **Chord** family (Tone in plural — one problem carried to a portfolio of complete, instrumented solutions), **Sounding** (idea generation upstream of Tone/Chord), **Resonance** (a marketing-capability program), **venture-partner** (evidence-first idea pressure-testing), and **distribution** (audience, channels, and instrumented-funnel planning). ([#306](https://github.com/Stage-11-Agentics/c11/pull/306), [#307](https://github.com/Stage-11-Agentics/c11/pull/307)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Changed

- **Launched agents boot with no orientation prompt (0s dead-time).** A launch prompt used to be injected to make the agent c11-aware, which forced a first conversational turn (~10s at high effort before you could hand it a task). c11 now supplies that context itself — the agent-type chip comes from process inspection, and the model chip plus an "Awaiting first task" placeholder title are stamped by c11 at launch — so the agent comes up idle and ready and loads the c11 skill on demand once a task actually drives the workspace. A per-agent launch prompt is still configurable for operators who want one. ([#310](https://github.com/Stage-11-Agentics/c11/pull/310)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **`lattice-orchestrator` reworked to pure execution.** The orchestrator skill no longer plans; it takes a complete build contract (authored by the Tone workflow or by hand) and drives tickets → dispatch → audit, so the build is judged against a spec its builders did not write. ([#306](https://github.com/Stage-11-Agentics/c11/pull/306)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

_Note: the new Model and Effort dropdown labels ship English-only this release; the other six locales fall back to English until the next localization pass._

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.56.1] - 2026-07-01

Patch release. Headline: **auto-update failures are no longer a dead end.** When Sparkle can't launch its installer (error 4005 — most often a damaged `Sparkle.framework` on the installed copy, not a real location problem), the update popover used to show a misleading "c11 needs to live in Applications" message with only a Retry that re-hit the same wall. It now explains the failure plainly and offers a **Download Latest** button that opens the releases page so you can reinstall in one click. If auto-update ever errors with 4005, download the latest DMG and drag it over c11 in Applications once — auto-update resumes afterward.

### Fixed

- **Sparkle update error 4005 no longer dead-ends.** A 4005 ("couldn't launch the installer") now reads "Update Couldn't Be Installed" and offers a prominent **Download Latest** button to the releases page instead of a futile Retry and a misleading "move to Applications" message. Genuine "app isn't in Applications" cases (Sparkle 1003 disk-image / 1005 translocated) keep their move-and-relaunch guidance. ([#304](https://github.com/Stage-11-Agentics/c11/pull/304))

## [0.56.0] - 2026-06-30

Re-signing release — **no functional changes from 0.55.0.** 0.54.0 and 0.55.0 were signed under a different Apple Developer ID team, so existing installs couldn't auto-update across the team boundary (Sparkle declines a cross-team swap). This build is re-signed under the original Developer ID team, restoring seamless auto-update. Updating from 0.53.x lands all of the 0.54.0 and 0.55.0 changes (exact-session resume for Pi/oh-my-pi/opencode, the agent registry, size-aware splits, the collapsing tab bar, chrome themes, `c11 tree --report`, the Agent Skills sheet fix, and the resume/socket hardening) in one step — see those sections below.

## [0.55.0] - 2026-06-30

Tooling + hardening release. Headline: **`c11 tree --report` — a one-command, human-readable Markdown snapshot of your whole fleet** (every workspace's layout plus each surface's title, agent, live status, and description), built for "save the state before I close c11" handoffs. Alongside it: a fix for a main-thread hang that could beachball c11 under a heavy multi-agent fleet, the Agent Skills onboarding sheet stops re-popping on every launch, a workspace-navigation latch fix, socket-collision hardening so parallel c11 instances don't stomp each other's IPC socket, and a session-resume fix so Pi/oh-my-pi reconnect to the right session when a working directory holds several.

### Added

- **`c11 tree --report` — human-readable fleet snapshot.** A new flag on `tree` (alias `--markdown`) emits a Markdown report of what every agent is doing: per workspace, the pane layout and, for each surface, its title, agent type + model, live status/role, description, mailbox address, and browser URL — closed by a summary table. Unlike `workspace export-blueprint` (a layout template that drops live metadata), this is the legible status artifact for handoffs. `--out <path>` writes to a file; scope with `--window`/`--workspace`. ([#263](https://github.com/Stage-11-Agentics/c11/pull/263)) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!

### Fixed

- **c11 no longer beachballs under a heavy multi-agent fleet.** Every Claude Code hook (one `c11 claude-hook` per tool call, per agent) ran its sidebar/notification socket commands on the GUI main thread, so a fleet of agents — or a crash-restore that resumed them all at once — could saturate the main thread and freeze the UI for tens of seconds. Those status/notification commands now ack off the main thread and apply asynchronously, the redundant per-hook workspace probe is gone, and agent resumes are staggered on restore. ([#296](https://github.com/Stage-11-Agentics/c11/pull/296)) (C11-156) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **Pi and oh-my-pi resume no longer skip when a working directory holds more than one session.** Pi/omp resolve their session id by scraping the cwd's session store at restore time, but with no launch-time claim the scrape had no time floor to tell a heavily-used cwd's accumulated sessions apart — so it returned "ambiguous" and the pane came up fresh instead of resuming (the v0.55 staging "Pi did not resume" report). New PATH-scoped `pi` and `omp` wrappers mint a wrapper-claim at launch (mirroring the codex wrapper), giving the restore scrape a time floor that narrows past the stale sessions to this pane's own. ([#300](https://github.com/Stage-11-Agentics/c11/pull/300))
- **Claude Code wrapper-claim fallback now actually fires.** A `cmux` → `c11` rename left `Resources/bin/claude` testing an undefined variable (`cmux_set_agent_bin` instead of the assigned `C11_SET_AGENT_BIN`), so `conversation claim --kind claude-code` was silently skipped — the fallback meant to leave a resumable claim when the SessionStart hook is dropped never ran. One-line fix restores it. ([#300](https://github.com/Stage-11-Agentics/c11/pull/300))
- **Workspace Previous/Next navigation no longer latches on the first workspace.** A selection latch could trap navigation on the first workspace; the Prev/Next controls release correctly now. ([#269](https://github.com/Stage-11-Agentics/c11/pull/269)) — thanks [@ajroberts0417](https://github.com/ajroberts0417)!
- **Parallel c11 instances no longer stomp each other's IPC socket.** The control socket is namespaced per bundle, so a second instance binding its socket can't unlink a live peer's out from under it. (C11-155) — thanks [@BenevolentFutures](https://github.com/BenevolentFutures)!
- **The Agent Skills onboarding sheet stops re-popping on every launch.** A row could auto-open the sheet yet render the "Done" branch (whose handler persists nothing), so the sheet re-fired each launch with no way to dismiss it for good. The actionable-row check now matches the auto-show gate exactly, so a satisfied row no longer re-triggers. ([#299](https://github.com/Stage-11-Agentics/c11/pull/299))
- **Socket-control password is read from the current `c11/` dir, not the old `c11mux/`.** A `cmux` → `c11` rename casualty left the CLI reading the local socket password from a `c11mux/` directory the app no longer creates, so it returned nil and CLI auth could silently fail. It now reads the renamed location (falling back to the legacy dir only if present). ([#302](https://github.com/Stage-11-Agentics/c11/pull/302))

### Thanks to 2 contributors!

- [@ajroberts0417](https://github.com/ajroberts0417)
- [@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.54.0] - 2026-06-29

Feature release. Headline: **exact-session conversation resume arrives for Pi, oh-my-pi, and opencode — when c11 restores a workspace, these agents reconnect to the exact session they were in before the restart, not a fresh shell.** Alongside it: Pi and oh-my-pi become first-class agents via a new data-driven registry, splits get size-aware, the tab bar collapses responsively when space runs short, four new chrome themes ship, and surfaces now export the `C11_*` environment namespace the skill documents.

### Added

- **Exact-session resume for Pi, oh-my-pi (omp), and opencode.** On workspace restore, each agent reconnects to its precise prior session rather than starting cold. Per-kind scrapers resolve the real session id at restore time and the conversation store reattaches it. ([#274](https://github.com/Stage-11-Agentics/c11/pull/274), [#275](https://github.com/Stage-11-Agentics/c11/pull/275), [#276](https://github.com/Stage-11-Agentics/c11/pull/276))
- **Pi and oh-my-pi as first-class agents.** A new data-driven agent registry recognizes Pi and oh-my-pi as agent types, driving detection, the sidebar chip, restart, and canonical typing from one source. ([#271](https://github.com/Stage-11-Agentics/c11/pull/271))
- **Size-aware splits.** Splitting a pane now adapts to the space available, so new panes land at sensible sizes instead of bisecting blindly. ([#262](https://github.com/Stage-11-Agentics/c11/pull/262))
- **Responsive collapsing tab bar.** When horizontal space runs short, the tab bar collapses into a single bordered dropdown chip (three-tier responsive behavior) instead of overflowing. ([#266](https://github.com/Stage-11-Agentics/c11/pull/266))
- **Surface Details.** Right-click a tab for a Surface Details view, including one-click copy of its surface / pane / tab / workspace handles. ([#265](https://github.com/Stage-11-Agentics/c11/pull/265))
- **Four new chrome themes:** Obsidian, Command Deck, Blueprint, and Spatial. ([#270](https://github.com/Stage-11-Agentics/c11/pull/270))
- **Terminal-only mode.** New Settings toggles can disable the browser and markdown surface types — hiding their spawn buttons and rejecting those types over the CLI/socket. ([#264](https://github.com/Stage-11-Agentics/c11/pull/264))
- **`C11_*` surface environment variables.** Surfaces now export `C11_SURFACE_ID`, `C11_TAB_ID`, `C11_SHELL_INTEGRATION`, `C11_WORKSPACE_ID`, and friends alongside the legacy `CMUX_*` names, so agents can read the `C11_*` namespace the skill documents. ([#284](https://github.com/Stage-11-Agentics/c11/pull/284))
- **`C11_QA_LAUNCH` automation flag.** Launching with `C11_QA_LAUNCH=fresh|resume` suppresses the startup Agent Skills and resume-picker dialogs so automated and QA launches don't block on modals. ([#268](https://github.com/Stage-11-Agentics/c11/pull/268))
- **Skill install for Pi and oh-my-pi.** The Agent Skills installer now targets Pi (`~/.pi/agent/skills/`) and oh-my-pi (`~/.omp/agent/skills/`) alongside Claude Code, Codex, Grok, Kimi, OpenCode, and Copilot — so the agents c11 already recognizes can also receive the c11 skill.
- **Bundled opencode status + notification plugin,** auto-installed so opencode surfaces report status and notifications out of the box.

### Changed

- **The Agent Skills onboarding sheet stops over-firing.** "Later" now persists a hash-pinned dismissal so the sheet doesn't reappear on every launch, and dev/tagged builds suppress the auto-popup entirely. ([#272](https://github.com/Stage-11-Agentics/c11/pull/272))
- **The resume picker no longer blocks on local dev/tagged builds** — it only prompts where it should. ([#283](https://github.com/Stage-11-Agentics/c11/pull/283))
- **Agent orientation seed prompt reworded** to read as discovery, not command. ([#282](https://github.com/Stage-11-Agentics/c11/pull/282))

### Fixed

- **Codex sessions resume on restore again.** The codex scraper parsed the whole `rollout-<timestamp>-<uuid>.jsonl` filename as the session id, so it never matched a real codex session and a restored codex surface came back as a bare shell. It now extracts the trailing UUID, so a restored codex pane resumes its session like the other agents.
- **Conversation detection hardening:** Pi/omp auto-detect (including bun-launched sessions), omp session cwd-scoping, and crash-path resume. ([#281](https://github.com/Stage-11-Agentics/c11/pull/281))
- **Tab bar polish:** tool-button tooltips now show, the collapsed header gets a clear hover affordance, and collapse is tighter with a full-width accent line and whole-header hit area. ([#266](https://github.com/Stage-11-Agentics/c11/pull/266))
- **Correct split sizing on Retina:** `cellSize` is now converted from backing pixels to points so size-aware split math is right. ([#262](https://github.com/Stage-11-Agentics/c11/pull/262))

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.53.0] - 2026-06-16

Feature release. Headline: **the inter-agent mailbox grows up — it routes across every workspace and stops dropping messages silently.** `c11 mailbox send --to <name>` now resolves the recipient across the whole c11 instance (local-first; ambiguous names disambiguate with `--to-workspace`), an unresolved recipient is rejected with a non-zero exit instead of vanishing, surfaces gain stable `mailbox.address` / `mailbox.role` addressing decoupled from their mutable tab title, and stdin delivery is prompt-gated — buffered while a recipient is busy and flushed when it returns to its shell prompt — so a pushed message can never corrupt a running command.

### Added

- **Cross-workspace mailbox routing.** `c11 mailbox send --to <name>` resolves the recipient across every workspace in the instance, local-first: a match in your own workspace wins, otherwise the one other workspace holding that name receives it. If the name lives in more than one other workspace the send fails *ambiguous* — disambiguate with `--to-workspace <ref>`. ([#251](https://github.com/Stage-11-Agentics/c11/pull/251))
- **Stable mailbox addressing (`mailbox.address` / `mailbox.role`).** Addressing is decoupled from the surface's mutable title, so renaming a tab no longer changes who a message routes to. ([#253](https://github.com/Stage-11-Agentics/c11/pull/253))

### Changed

- **The mailbox no longer drops messages silently.** A recipient that matches no live surface anywhere is rejected with a non-zero `unresolved` exit instead of vanishing; the cross-workspace seam emits a loud socket fallback and a global trace (`c11 mailbox trace <id>` now finds a message wherever it was dispatched), and a `content_type` cap bounds envelope bodies. ([#251](https://github.com/Stage-11-Agentics/c11/pull/251), [#252](https://github.com/Stage-11-Agentics/c11/pull/252))

### Fixed

- **Prompt-gated stdin delivery (C11-144).** c11 no longer pastes a framed `<c11-msg>` block into a PTY that has a foreground command running, where it would corrupt a build, REPL, or another agent's raw-mode stdin. The push is buffered while the recipient is busy and flushed when the surface returns to its shell prompt; buffered messages are still delivered and logged (`buffered` → `flushed`), never dropped. ([#254](https://github.com/Stage-11-Agentics/c11/pull/254))

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.52.0] - 2026-06-14

Feature release. Headline: **two new coding agents and a hang catcher** — GitHub Copilot CLI and Grok Build join as first-class c11 agents with full conversation-store resume wiring, and a real-time main-thread hang monitor now suspends the stalled thread, captures its stack off-thread, and reports to a local log plus Sentry/PostHog (on by default in Release). Alongside it: a batch of resume/reliability fixes (crash-resume, browser-freeze, inspector divider hit-test), a markdown-pane live-reload and font-zoom pass, and a consistent white-outline selection signal in the sidebar.

### Added

- **GitHub Copilot CLI as a built-in agent.** Launches as a first-class c11 coding agent with conversation-store resume wiring, so a Copilot surface resumes its own session on restore; the agent name is localized in all six locales. ([265414a88](https://github.com/Stage-11-Agentics/c11/commit/265414a88), [234022829](https://github.com/Stage-11-Agentics/c11/commit/234022829))
- **Grok Build as a first-class coding agent.** Same first-class treatment — launcher entry, conversation-store resume, localized name. ([c279a085e](https://github.com/Stage-11-Agentics/c11/commit/c279a085e), [4d8e66a84](https://github.com/Stage-11-Agentics/c11/commit/4d8e66a84))
- **Real-time main-thread hang monitor.** A watchdog thread detects main-thread stalls, suspends the stuck thread, and captures its stack off-thread, writing a local log and reporting to Sentry/PostHog. On by default in Release builds. Workspace-shape breadcrumbs are attached to each report so hang triage in Sentry shows the layout state at the time of the stall. ([#244](https://github.com/Stage-11-Agentics/c11/pull/244), [#236](https://github.com/Stage-11-Agentics/c11/pull/236))
- **`c11 state save` / `state verify` / `app restart` CLI.** Operator-grade whole-app session verbs: checkpoint the full app session synchronously while c11 keeps running, dry-run the resume decision per terminal panel (exits non-zero if any conversation wouldn't resume), and perform a clean-shutdown-then-relaunch that brings layout and conversations back. Ships alongside the crash-resume fix below. ([#239](https://github.com/Stage-11-Agentics/c11/pull/239))
- **Markdown pane: font zoom.** `Cmd+=` / `Cmd+-` / `Cmd+0` zoom the rendered markdown in and out and reset it. ([#241](https://github.com/Stage-11-Agentics/c11/pull/241))

### Changed

- **Markdown pane live-reload is debounced and theme rendering is cached.** Rapid edits to an open markdown file reload smoothly instead of thrashing, and theme application no longer re-parses on every render. ([#241](https://github.com/Stage-11-Agentics/c11/pull/241))
- **The white outline is now the single, consistent selection signal in the sidebar.** Selected workspaces — including custom-colored ones — get one uniform thick white border instead of the prior mix of selection treatments. ([#234](https://github.com/Stage-11-Agentics/c11/pull/234), [a8870deeb](https://github.com/Stage-11-Agentics/c11/commit/a8870deeb))
- **Etch session capture enabled (local-only).** Session capture is on for the Etch surface under a local-only, public-repo-safe posture. ([a2cfd1106](https://github.com/Stage-11-Agentics/c11/commit/a2cfd1106))
- **c11-browser skill prefers `get text` / `get html` over `eval` for content extraction.** `eval` is rejected by strict-CSP sites (e.g. Hacker News); the skill now nudges agents toward the content-read verbs that work everywhere. ([#247](https://github.com/Stage-11-Agentics/c11/pull/247))

### Fixed

- **Crash-resume reliability (C11-131).** After an unclean exit, c11 now restores layout and verifies each conversation against its on-disk transcript before resuming, with an e2e harness covering the path. ([#239](https://github.com/Stage-11-Agentics/c11/pull/239))
- **Browser portal geometry-sync / browser-freeze (C11-132).** Hardened the browser portal's geometry sync — dirty-ID batching, settled-layout deferral, and an epsilon guard — to stop the WebContent process from freezing during split/workspace churn. ([#237](https://github.com/Stage-11-Agentics/c11/pull/237))
- **Inspector divider hit-test gated to pointer events (C11-133).** The hosted-inspector divider hit-test no longer runs on keyboard events, and divider candidates are cached — removing work from a typing-latency-sensitive path. ([#240](https://github.com/Stage-11-Agentics/c11/pull/240))
- **Hang monitor: suspend-window deadlock removed and floating-point reads validated (#245).** Fixes a deadlock in the suspend window and adds validation of the captured FP register reads. ([#245](https://github.com/Stage-11-Agentics/c11/pull/245))
- **`c11 trigger-flash` / `cancel-flash` resolve cross-workspace surface refs.** A `surface:N` ref owned by another workspace used to fail with "Surface not found" unless `--workspace` was also passed; the flash handlers now resolve the owning workspace globally (a shared `v2ResolveTargetSurface` helper), matching `get-metadata` / `set-metadata` and the title-bar verbs. ([#247](https://github.com/Stage-11-Agentics/c11/pull/247))

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.51.0] - 2026-06-04

Feature release. Headline: **session resume, rebuilt** — a TUI-agnostic conversation store replaces the per-TUI wrapper pattern, so Claude Code, Codex, Opencode, and Kimi surfaces each resume their own session instead of racing lifecycle hooks, and a per-workspace launch picker lets the operator choose exactly which workspaces come back. Alongside it: the sidebar gains a Waiting Agent + workspace nav cluster, and the CLI grows `--cwd` on `new-split`/`new-pane` and `--title` on `new-workspace`.

### Added

- **TUI-agnostic conversation store for session resume.** Each surface persists its own `Conversation` refs on the workspace snapshot, and per-kind strategies (Claude Code, Codex, Opencode, Kimi) interpret them into resume actions. Fixes two 0.44.0-era failures: multiple Codex panes in one project all restoring to the same global most-recent session, and Claude panes restoring blank when the SessionEnd hook raced shutdown snapshot capture. Explicit `/exit` no longer auto-resumes on reopen (intentional contract). Kill switch: `CMUX_DISABLE_CONVERSATION_STORE=1` falls back to the legacy path for one release window. ([#95](https://github.com/Stage-11-Agentics/c11/pull/95))
- **Per-workspace launch resume picker.** A sheet at launch lists the prior session's workspaces with checkboxes; resume all, some, or none. Policy lives at `c11.launch.resumePolicy ∈ {ask, always, never}` (default `ask`; `always` is the legacy restore-everything behavior). ([#137](https://github.com/Stage-11-Agentics/c11/pull/137))
- **Workspace nav cluster in the sidebar.** The "Next Notification" button grows into a two-row cluster: the notification row (solid gold lit fill with count badge when agents are waiting) plus ▲/▼ workspace navigation arrows with hover stroke, first/last disabling, and press-and-hold auto-repeat for fast scrubbing. ([#214](https://github.com/Stage-11-Agentics/c11/pull/214), refined [a10b024ff](https://github.com/Stage-11-Agentics/c11/commit/a10b024ff))
- **"Open in Default Browser" button in the browser toolbar.** Pops the current page out to the system default browser. ([#211](https://github.com/Stage-11-Agentics/c11/pull/211))
- **`--cwd <path>` on `c11 new-split` and `c11 new-pane`.** The spawned shell starts in the given directory (absolute, relative, or tilde-expanded) instead of inheriting the parent surface's cwd — no more `cd /path && …` prefixes on every sub-agent spawn. Bad paths return a clear socket error instead of silently spawning in `$HOME`. ([#226](https://github.com/Stage-11-Agentics/c11/pull/226))
- **`c11 new-workspace --title <text>`.** Sets the durable workspace title at creation in one call — survives snapshot/restore and wins over blueprint titles when combined with `--layout`. ([#225](https://github.com/Stage-11-Agentics/c11/pull/225))
- **Double-click a layout tile on the New Workspace dialog to launch immediately.** ([#208](https://github.com/Stage-11-Agentics/c11/pull/208), [#213](https://github.com/Stage-11-Agentics/c11/pull/213))

### Changed

- **CLI rejects empty `--workspace` / `--surface` values instead of silently falling back to the focused surface.** An empty env-var expansion (`--surface ""`) used to write to whatever surface happened to be focused — usually a peer agent's tab. It now errors. ([d6d0f76e9](https://github.com/Stage-11-Agentics/c11/commit/d6d0f76e9))
- **Resume picker strings translated in all six locales** (ja, uk, ko, zh-Hans, zh-Hant, ru). ([#224](https://github.com/Stage-11-Agentics/c11/pull/224))

### Fixed

- **The A (Agent Launcher) button no longer ignores Settings → Default Agent.** A stale pre-v0.48 `~/.c11/agents.json` (legacy array format, or any file without an explicit `defaultAgent` key) decoded into a non-nil config that short-circuited the resolver to Claude before the user's Settings pick was read. A project config now only overrides the agent when it actually states one. ([#217](https://github.com/Stage-11-Agentics/c11/pull/217))
- **Fresh `new-split` refs are immediately addressable, and `default-agent launch` resolves refs the same way `send` does.** `--in-surface` used to resolve only against the focused workspace (failing client-side on any other workspace, with no `--workspace` flag to scope it), and the server could send the launch line into an unattached PTY. The CLI now resolves across all workspaces (new `--workspace` flag honors explicit scope), and the server refreshes known refs and boots background surfaces before sending, so the returned `OK` is truthful. ([#229](https://github.com/Stage-11-Agentics/c11/pull/229))
- **`c11 restore` reliably submits the resume command.** The registry-synthesized resume line was typed via the bracketed-paste path, leaving the command stranded at the prompt; it now dispatches a real synthetic Return. ([#137](https://github.com/Stage-11-Agentics/c11/pull/137))
- **New Workspace dialog centers on the active display** instead of landing off-center on multi-monitor setups (`NSWindow.center()` fired against a pre-layout frame on `NSScreen.main`). ([#208](https://github.com/Stage-11-Agentics/c11/pull/208), [#213](https://github.com/Stage-11-Agentics/c11/pull/213))
- **Mermaid rendering shows an actionable hint when puppeteer's chrome-headless-shell is missing** (routine after `npm prune` / mmdc upgrade) — a copy-pasteable install command instead of the misleading generic mermaid-cli hint. ([#213](https://github.com/Stage-11-Agentics/c11/pull/213))
- **Close-confirm overlay focuses its tab before showing**, so the confirmation always appears over the surface it's about to close. ([#206](https://github.com/Stage-11-Agentics/c11/pull/206))

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.50.0] - 2026-05-22

Feature release. Headline: **state-aware skill install/update** — the Agent Skills onboarding sheet now keeps a per-(target, skill) dismissal store keyed against the bundled skill's content hash, so a new c11 release that updates a skill's body automatically re-surfaces the affected row instead of staying silenced forever (the v0.49.0 silence-flag bug, fixed for upgraders via a one-shot migration). Alongside it: the New Workspace dialog gets a recents-as-panel redesign with sort and pin, blueprint icons gain letter-labeled cells, the Lattice Orchestrator workflow ships as a first-class installable c11 skill, and `$C11_DEFAULT_AGENT_LAUNCH` stops smuggling the operator's seed prompt into sub-agent launches.

### Added

- **State-aware skill install/update flow.** Replaces v0.47.0's global `cmuxAgentSkillsOnboardingShown` silence flag (which short-circuited `shouldPresent` before the content-drift check could fire) with a per-(target, skill) dismissed-against-hash store. A target's row is suppressed only while every bundled skill's hash matches what was last dismissed; when a new c11 release ships revised skill content, the affected target re-surfaces automatically. A one-shot migration of the legacy flag pre-populates dismissals for skills already `.installedCurrent`, so upgraders from 0.49.0 actually get the fix. Independent "Don't ask again" key (cleared via Help → "Re-enable agent skills install prompts") is the only flag that honors a hard opt-out regardless of content drift. ([#203](https://github.com/Stage-11-Agentics/c11/pull/203))
- **"Update all" is the default primary action on the install sheet.** Flips to "Update selected" the moment the operator narrows the set. Both actions pass `force: true` so `.installedNoManifest`, `.schemaMismatch`, and local-edits drift all resolve in one click. ([#203](https://github.com/Stage-11-Agentics/c11/pull/203))
- **Celebratory all-current state when the install sheet is opened manually and nothing needs install.** Friendly header, "Done" primary button, optional "Refresh all" affordance. The Help → "Re-enable agent skills install prompts" entry only appears when the operator has actually silenced something. ([#203](https://github.com/Stage-11-Agentics/c11/pull/203))
- **Lattice Orchestrator workflow ships as an installable c11 skill.** Lives at `skills/lattice-orchestrator/`, registered in `skills/MANIFEST.json` so it appears alongside c11, c11-browser, c11-markdown, and c11-debug-windows in the Agent Skills install UI. Includes a Preflight section that verifies the substrate (`lattice` on PATH, git repo, concurrent agent surfaces reachable) before the workflow runs, catching missing deps up front instead of mid-Phase-2. ([a27953eac](https://github.com/Stage-11-Agentics/c11/commit/a27953eac))
- **New-workspace sheet redesign: recents-as-panel.** Recents are now a first-class vertical panel inside the base-directory block — project name, full path, last-opened relative time, open count, and a pin star per row. Sort toggle (Most recent / Most opened) in the footer. Click selects the row, double-click or Return opens immediately with the last-used layout. Arrow ↑/↓ navigate when focus is not in an input. Drag a folder from Finder onto the block to set the base directory. Empty state shows a dashed plus icon with an invitation to browse or drag. Underlying store migrated from the legacy `[String]` UserDefaults key to a `RecentDirectory { path, lastOpenedAt, openCount, pinned }` record; hard cap raised from 8 to 50. ([#201](https://github.com/Stage-11-Agentics/c11/pull/201))
- **Letter-labeled blueprint cells in a 2×3 grid on the New Workspace sheet.** The blueprint icons now carry single-letter labels and live in a compact 2×3 layout so the picker reads as a deliberate grid rather than a horizontal scroll. ([#201](https://github.com/Stage-11-Agentics/c11/pull/201))

### Changed

- **Lattice Orchestrator skill: three workflow modes per ticket.** The skill now formally enumerates fast-track (inline, no headless reviews — clear root cause, single-file or config-tweak work), inline-full (default for medium work — single delegator session with headless `lattice plan-review` + `lattice code-review` between phases), and sub-agent-full (escalation only — full planner/impl/fix sub-agent dance, reserved for genuinely enormous tickets). Selection criteria live in the skill so the orchestrator picks the right mode per ticket instead of defaulting to sub-agents for every piece of work. ([#204](https://github.com/Stage-11-Agentics/c11/pull/204))
- **Lattice Orchestrator skill: "build for debuggability" principle.** The Architect now propagates a structured-logs + programmatic-access + legible-failures principle into each project's CLAUDE.md (Step 1.5), so every delegator on every future run starts with that bias instead of having to be told. ([1ff6e07aa](https://github.com/Stage-11-Agentics/c11/commit/1ff6e07aa))

### Fixed

- **`$C11_DEFAULT_AGENT_LAUNCH` no longer concatenates the operator's seed prompt onto the launcher.** The exported value used to expand to `claude --dangerously-skip-permissions 'seed prompt'`, which silently broke the documented sub-agent launch pattern: `c11 send "cd /path && $C11_DEFAULT_AGENT_LAUNCH \"Read /tmp/bootstrap.md...\""` produced a claude command with two positional prompts, and claude keeps only the first — headless orchestrators were shipping the operator's seed instead of the bootstrap. The env var now exports the bare launcher; the AppKit A-button launch path continues to bake the seed in via `ResolvedAgentLaunch.command`, but the two consumers now diverge cleanly. Sibling `$C11_DEFAULT_AGENT_SEED_PROMPT` carries the seed for callers that want to opt-in. ([#202](https://github.com/Stage-11-Agentics/c11/pull/202))

### Thanks to 1 contributor!

- [@BenevolentFutures](https://github.com/BenevolentFutures)

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.49.3] - 2026-05-22

Single-fix patch release: offscreen helper surfaces created via `c11 new-surface --no-focus` now actually start a PTY, instead of silently producing a zombie surface that swallows every `c11 send` byte.

### Fixed

- **`c11 new-surface --no-focus` no longer produces a zombie surface that swallows `c11 send` bytes.** `surface.create` was missing from `focusIntentV2Methods`, so `v2FocusAllowed` clamped `focus` to `false` regardless of the `--no-focus` flag's intent. The tab landed without selection, SwiftUI never mounted the cell, AppKit never moved the view into a window, and `attachToView`'s `view.window != nil` guard kept `ghostty_surface_t` nil — every subsequent `c11 send` queued bytes that never reached a shell. The fix is a minimal port of upstream cmux PR #4233 (`5cb4715a8`): install the view in a borderless, alpha-zero, mouse-ignoring helper window long enough for `ghostty_surface_new` to succeed, then swap to the real portal window when AppKit eventually mounts the view. Unblocks every lattice-orchestrator pattern and every socket-driven script that creates offscreen surfaces. ([#199](https://github.com/Stage-11-Agentics/c11/pull/199))

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.49.2] - 2026-05-21

Single-fix patch release for a Japanese / Chinese IME regression reported against 0.49.x. Korean IME behaviour is unchanged.

### Fixed

- **Japanese / Chinese IME Enter no longer leaks into the underlying TUI.** Confirming a Japanese (Hiragana) or Chinese (Pinyin) IME conversion with Return was forwarding a second Return into the terminal surface, so TUIs like Claude Code interpreted the conversion-confirm as a submit. Root cause: `shouldSendCommittedIMEConfirmKey` was returning `true` for any post-composition Return; it now matches upstream cmux by gating the extra Return on a Korean-only input-source check (Korean two-set IMEs commit+execute in a single Enter; Japanese / Chinese require a second Enter). ([#197](https://github.com/Stage-11-Agentics/c11/pull/197) — thanks [@hummer98](https://github.com/hummer98) for the report and the upstream diff bisection!)

### Thanks to 2 contributors!

- [@BenevolentFutures](https://github.com/BenevolentFutures)
- [@hummer98](https://github.com/hummer98)

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.49.1] - 2026-05-19

Patch release. Two correctness follow-ups to v0.49.0: a SwiftUI render-thread crash from a `Text + Text` concat path in the workspace chrome, and a restored-session execution bug where `c11 restore` typed the resume command into the recipient surface's prompt but never submitted it.

### Fixed

- **`Text + Text` recursion no longer blows the render-thread stack.** A concat path in the workspace chrome (sidebar + pane interaction card) recursed through SwiftUI's `Text + Text` operator deeply enough to overflow the render thread on some configurations, taking the window down. Switched the construction to a flattened form. ([#195](https://github.com/Stage-11-Agentics/c11/pull/195))
- **`c11 restore` now actually executes the resume command on restored surfaces.** `TerminalSurface.sendText` wraps every write in bracketed-paste markers (`ESC[200~ … ESC[201~`), so any embedded `\n` or `\r` is treated as data by zsh ZLE / bash readline / TUI raw-mode handlers and never submits. Session restore was typing the `claude --resume <id>` command into the prompt and then leaving it stranded — every restored Claude Code surface came up showing the resume line waiting for the operator to press Enter. The restart-registry executor now dispatches a real Return outside the bracketed-paste sequence so the command actually runs. ([7cb87a5e6](https://github.com/Stage-11-Agentics/c11/commit/7cb87a5e6))

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.49.0] - 2026-05-19

Stability + ergonomics release. Headline: **worktree and branch chips on every workspace's sidebar row** make git context visible at a glance — the operator running parallel worktrees never has to read `cwd` to know which workspace is on which branch. Underneath, the long-running C11-105 mystery is closed out: the c11 CLI socket no longer goes unreachable while the app is alive. State-directory migration from c11mux gets a per-entry merge so mixed-state homes survive. `c11 send` learns to submit by default — agents that drop the `send-key enter` follow-up no longer leave messages stranded in the recipient's input box. Workspace snapshots now persist browser surface URLs across restore. Terminal links pick up an Opt+click escape hatch to the system browser. Update pill opens its popover on the first click. And the close-workspace confirm overlay actually shows up when the target workspace is off-screen.

### Added

- **Worktree and branch sidebar chips on every workspace.** The sidebar surfaces each workspace's current git branch alongside a worktree indicator, color-hinted so worktrees are visually distinct from the main checkout. The operator running parallel worktrees no longer has to read `cwd` to know which workspace is on which branch. ([#181](https://github.com/Stage-11-Agentics/c11/pull/181))
- **Opt+click on a terminal link forces the system default browser.** Adds an Option/Alt modifier override at the `GHOSTTY_ACTION_OPEN_URL` routing site so a single click can bypass `BrowserLinkOpenSettings` (cmuxBrowser default, host whitelist, regex patterns) and open externally. `Cmd+click` behavior is unchanged. ([e45489764](https://github.com/Stage-11-Agentics/c11/commit/e45489764))

### Changed

- **`c11 send` now submits by default.** The previous behavior typed text into the recipient's PTY but never appended Return — every sender had to follow up with `c11 send-key enter`, and agents missed the second call repeatedly in practice. The text would land in the recipient's input box and sit unsubmitted, blocking the workflow. `send` now types AND submits in one call. Pass `--no-submit` when you genuinely want to type without executing (partial-line construction, staging text before manual Enter). The matching skill examples collapse from two calls to one. ([#185](https://github.com/Stage-11-Agentics/c11/pull/185))
- **State-directory migration is now per-entry, not blanket-copy.** Users with both a legacy `~/.c11mux/` state dir and a partial `~/.c11/` from earlier sessions used to get one or the other; the migration now merges entry-by-entry so neither side overwrites the other. ([#179](https://github.com/Stage-11-Agentics/c11/pull/179))
- **Default agent prompt now orients new sub-agents before the c11 skill loads.** Sub-agents launched into a c11 surface get a brief orientation pass (workspace/surface refs, role context) up front so the first turn isn't spent rediscovering the environment. ([#178](https://github.com/Stage-11-Agentics/c11/pull/178))
- **Update pill opens its popover on the first click for background-detected updates.** Previously a background-detected update required two clicks: one to "wake" the pill, one to actually open. Now opens directly on first click. ([ff2711b6d](https://github.com/Stage-11-Agentics/c11/commit/ff2711b6d))

### Fixed

- **CLI socket no longer goes unreachable while the app is still alive (C11-105).** Root cause: `TerminalControllerSocketSecurityTests.swift` was a member of the `c11LogicTests` target despite living in `c11Tests/` on disk. Its `setUp` calls `TerminalController.shared.stop()`, and `TerminalController.socketPath` was default-initialized to the stable production socket path — so any local `xcodebuild -scheme c11-logic test` run would `unlink()` the prod c11's bind dentry while its FD stayed live in-kernel. Symptom: every `c11 <cmd>` errored with `Socket not found at ~/Library/Application Support/c11/c11.sock` even though the app process was running and the UI / panes / agents were fully interactive. The fix moves the test back into `c11Tests`, empties the field's default, and gates `stop()`'s unlink on a non-empty path. A kqueue diagnostic remains in `tools/socket-watcher/` as a canary for any future unlink source. ([#180](https://github.com/Stage-11-Agentics/c11/pull/180))
- **Workspace snapshots now persist browser surface URLs across restore.** `SurfaceSpec.url` was dropped in `WorkspacePlanCapture` so any browser pane restored from a snapshot landed on a blank new-tab. The capture now round-trips the URL alongside the rest of the surface spec and the previously-disabled `testCaptureAndRestoreBrowserFirstLayout` is re-enabled in CI. ([#184](https://github.com/Stage-11-Agentics/c11/pull/184))
- **Close-workspace confirm overlay actually shows up when the target workspace is off-screen.** Off-screen workspaces are `isHidden=true` (the perf #127 visibility gate); their `AnchorView` does not report a window-coord frame, so the overlay controller bailed silently and the operator saw "I clicked Close, nothing happened." The host-vs-target split now anchors the overlay on the currently-displayed workspace; the dialog message already names the workspace being closed, so the anchor change doesn't lose context.
- **Sidebar first workspace row no longer has its highlight clipped by the top scrim.** The blur-gradient scrim that sits over the traffic-light strip is still ~40% opaque where the first row's rounded-corner highlight used to land, so the corners read as cut off. The first row now begins past the scrim's significant-opacity band; the scrim itself is unchanged.
- **Custom titlebar text now sits symmetrically inside its bar.** The previous frame + asymmetric top padding made "Workspace 1" read bottom-heavy against the 1pt bottom border. The text now centers within `titlebarPadding` so the breathing room above and below is equal.
- **Bonsplit drag-and-drop UTTypes are now declared in `Info.plist`.** Resolves the runtime warning "Type was expected to be declared and exported in the Info.plist" emitted on every Bonsplit `UTType(exportedAs:)` construction. Cheap on Apple Silicon, expensive on shared-tenant CI runners — fix also unblocks a slow test that the warning storm was paging over its timeout. ([#182](https://github.com/Stage-11-Agentics/c11/pull/182))

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.48.0] - 2026-05-18

Feature release. Headline: **default terminal agent** — a workspace-scoped + user-scoped resolver so the A-button on every new terminal opens the right tool for the job (claude, codex, gemini, kimi, raw shell) without the operator picking each time. Alongside it, a second menu-bar pass: the File menu now leads with New Workspace (the real entry point for new work), Open Folder retires, New Window moves to View where it sits with the rest of the chrome toggles, Close Other Tabs lands in Pane where the verb actually applies, and the Browse panel inside New Workspace now offers the New Folder affordance so starting a workspace can include creating its directory. Plus: About c11 inside Help, Full Disk Access auto-detect, faster workspace switching, tab close X moved to the left.

### Added

- **Default terminal agent: workspace-scoped + user-scoped resolver.** Every new terminal launches the right agent without the operator picking each time. User default lives in Settings → Agents; per-project override is discovered from `.c11/default-agent` (or `.cmux/default-agent`) when present, so a repo can declare "use codex here." The resolver threads through the CLI, the Workspace model, the New Surface menu, and the Settings UI. The Agents sidebar page is the single canonical home; the old per-action launcher knobs are gone. ([#168](https://github.com/Stage-11-Agentics/c11/pull/168), [#173](https://github.com/Stage-11-Agentics/c11/pull/173))
- **`C11_DEFAULT_AGENT_LAUNCH` exported in every new shell.** Resolved per-shell at spawn time so the c11 skill can teach a single sub-agent launch pattern (`exec $C11_DEFAULT_AGENT_LAUNCH`) regardless of which agent the operator picked. Preference changes only affect newly-spawned shells. ([#173](https://github.com/Stage-11-Agentics/c11/pull/173))
- **New Workspace in File menu.** The canonical entry point for starting a new work item now sits where users instinctively reach for it. Duplicates the Workspace menu entry so discovery is doubled, shortcut binding unchanged. ([#168](https://github.com/Stage-11-Agentics/c11/pull/168))
- **New Folder affordance inside the Browse panel of New Workspace.** Starting a workspace can now include creating its directory in the same flow — the NSOpenPanel's New Folder button shows up where previously the panel was browse-only. ([#168](https://github.com/Stage-11-Agentics/c11/pull/168))
- **About c11 lives inside the Help menu, in addition to the c11 app menu.** macOS auto-injects a Help menu (with its search field) whenever the slot is empty and SwiftUI can't reliably suppress it; populating the slot with a real action makes the menu earn its space. About c11 still lives in the c11 app menu too. ([#170](https://github.com/Stage-11-Agentics/c11/pull/170))
- **Tab close X has a right-click menu with Close Tab + Close Pane.** Right-click the X to disambiguate "close this tab" from "close this whole pane" without remembering modifier keys. The X itself anchors on the left of the tab to match macOS convention. ([#165](https://github.com/Stage-11-Agentics/c11/pull/165))
- **Full Disk Access grant is now runtime-detected, auto-continuing the TCC primer.** The primer no longer requires the operator to click Continue after granting FDA in System Settings — c11 detects the grant and advances the primer on its own. ([#138](https://github.com/Stage-11-Agentics/c11/pull/138))

### Changed

- **New Window moves from File to View.** Window-level toggles cluster with chrome controls (Toggle Sidebar, Appearance, Titlebar Controls); File is now reserved for new-work verbs. Shortcut binding unchanged. ([#168](https://github.com/Stage-11-Agentics/c11/pull/168))
- **Close Other Tabs in Pane moves from File to Pane.** The verb's "in Pane" now actually lives in the Pane menu, ⌥⌘T preserved. ([#168](https://github.com/Stage-11-Agentics/c11/pull/168))
- **Open Folder retires from the File menu.** New Workspace covers the same flow with the blueprint picker and agent-launch toggle; the Command Palette entry and Keyboard Shortcut Settings row remain intact for muscle-memory carryover. ([#168](https://github.com/Stage-11-Agentics/c11/pull/168))
- **Workspace switching is faster after Phase 4a perf work.** Empty deferred portal-sync passes are now short-circuited so swapping between workspaces feels snappier, especially when the destination workspace's surfaces are already settled. ([#135](https://github.com/Stage-11-Agentics/c11/pull/135))
- **Sidebar "Next Notification" button is taller (2× vertical) for prominence.** Easier to spot, easier to hit when triaging an unread queue.
- **`c11mux` is gone from active code paths.** State directory migration, theme rename, and test fixes complete the c11mux → c11 transition begun in 0.38.0. Anyone still on a c11mux state dir is silently migrated. ([#164](https://github.com/Stage-11-Agentics/c11/pull/164))

### Fixed

- **Close Pane confirmation no longer shows literal "%lld" instead of the pane count.** The body string had an unsubstituted printf token that surfaced when the dialog actually rendered (e.g., "This will close 7 panes" showed up as "%lld panes"). Now formats correctly. ([b03f12592](https://github.com/Stage-11-Agentics/c11/commit/b03f12592))
- **App Hang triggers around the Sparkle probe and persistent flash are now instrumented.** Internal observability lift so hang patterns we'd been chasing in support reports get attributed to the right culprit. ([#169](https://github.com/Stage-11-Agentics/c11/pull/169))

## [0.47.1] - 2026-05-15

Hotfix release. Triggered by a New Workspace dialog regression observed in the 0.47.0 prod build (the dialog opened tiny on first show — only snapped to its intended size after focus moved away and back). The fix went out alongside a batch of operator-facing polish that had stacked up on `main` over the same day: a second-pass on the New Workspace dialog, a macOS menu-bar reorganization, and a few smaller correctness fixes.

### Added

- **Workspace name field on the New Workspace dialog.** The dialog now collects a workspace name alongside the working directory. Empty input falls back to the directory's basename; the placeholder previews the fallback so the operator can see what they'd get without committing. Threads through `WorkspaceSpec.title → Workspace.setCustomTitle` — the existing custom-title plumbing, no new persistence surface. ([#160](https://github.com/Stage-11-Agentics/c11/pull/160))

- **Top-level Workspace, Pane, and Browser menus on the macOS menu bar.** Workspace-scoped actions (New Workspace, Rename, Pin, Move, Hibernate, Mark Read/Unread, Workspace 1–9) live under their own Workspace menu instead of being sprinkled across File / View / Window. Pane-scoped actions (splits, focus moves, zoom, new surface, surface navigation, Rename Tab) move out of Window and into a dedicated Pane menu. Browser actions (Back / Forward / Reload / Zoom / Reopen Closed Browser Pane / DevTools / Import Browser Data) get their own Browser menu. The top bar now reads: 🍎 c11 File Edit View Workspace Pane Browser Notifications Window. ([#161](https://github.com/Stage-11-Agentics/c11/pull/161))

### Changed

- **New Workspace dialog UX pass.** "Layout selection" / "Saved blueprints" headers renamed to **Default layouts** / **Custom blueprints** to clarify the split between starters c11 ships and what the operator (or repo) has saved. The Recent-directories control is now an always-visible bordered menu button labelled `Recent` with a clock icon (was a flat glyph that vanished entirely on fresh installs when the recents list was empty); the empty state shows a single disabled "No recent directories yet" item so the affordance stays discoverable. Browse… upgraded to a bordered button with folder icon at `.controlSize(.large)` so it reads as a primary action next to Recent rather than as inline text. Hint copy under the name field tightened to the c11 register. ([#160](https://github.com/Stage-11-Agentics/c11/pull/160))

- **`agent-room` built-in blueprint reshuffled.** Browser moves to **top-right** and a server-terminal surface moves to **bottom-right** (was: log-tail top-right, browser bottom-right) — the browser is the higher-glance-rate surface and earns the eye-line slot. Browser defaults to the Stage 11 home page instead of a blank new-tab so the workspace has a recognisable orient point on first run. Surface titles renamed to onboarding-friendly placeholders (`example main terminal` / `example browser` / `example server terminal`) — operators rename them once each pane has a purpose; the placeholder names tell newcomers what the layout is *for* without making them read the description. ([#160](https://github.com/Stage-11-Agentics/c11/pull/160))

- **Close-workspace confirm dialog now names the workspace and defaults to Cancel.** The destructive confirm card previously read "This will close the workspace and all of its panes." with the workspace identity supplied only by the surrounding scrim; it now reads "This will close the workspace "Foo" and all of its panes." and the keyboard default is **Cancel** rather than Close — destructive actions stop being a Return-press away.

- **Promoted Appearance Mode picker, Titlebar Controls Style picker, and Always Show Shortcut Hints toggle from the DEBUG-only Debug menu into View.** These are production-relevant — they shouldn't have lived behind a debug-build gate. ([#161](https://github.com/Stage-11-Agentics/c11/pull/161))

### Fixed

- **New Workspace dialog opens at full size on first show. Prod-build-only regression.** The dialog rendered tiny on first show (~200pt tall — only the middle slice of layout rows visible) and only snapped to its intended ~600pt size after focus moved off and back. Two compounding causes: (1) `presentCreateWorkspaceSheet` assigned an `NSHostingView` to `window.contentView`, which pins the window at its initial 600×480 content rect and never propagates SwiftUI's intrinsic size back to the `NSWindow`; (2) `CreateWorkspaceSheet` seeded `@State entries` to `[]` and loaded them in `.onAppear`, so the first SwiftUI layout pass measured an empty layout-options list. Fix switches to `NSHostingController` with `sizingOptions = [.preferredContentSize]` (window content size now tracks SwiftUI's intrinsic size reactively) and seeds entries + recents synchronously in `init` via a new static `computeEntries(forDirectory:)`. The bug only surfaced in the 0.47.0 prod build — dev and staging builds masked it via release-mode timing differences in the hosting-view layout handshake. ([#159](https://github.com/Stage-11-Agentics/c11/pull/159))

- **Mailbox `stdin` delivery actually submits to the recipient.** The `stdin` mailbox handler was writing the framed `<c11-msg>` block via `terminalPanel.sendText`, which Ghostty wraps in bracketed-paste markers — by design suppressing embedded `\n`/`\r` so TUI raw-mode handlers and shell line discipline don't auto-execute pasted content. Result: the block landed in the recipient's input box but was never submitted until a human pressed Return, defeating the point of stdin delivery. The production writer in `startMailboxDispatcher` now uses `TextBoxSubmit.send`, the same helper `scheduleAgentRestart` uses for exactly this reason: it bracketed-pastes the content, waits 200ms (the documented minimum for Claude CLI's paste-processing), then dispatches a synthetic Return. The `skills/c11/SKILL.md` "Opting in to stdin delivery" snippet documents the canonical `mailbox.delivery=stdin` form (comma-separated string, not JSON array — `["stdin"]` silently registers zero handlers). ([#158](https://github.com/Stage-11-Agentics/c11/pull/158))

- **Tab Bar chrome modes (shrunk / hidden) removed; canonical state is Full.** `TabBarChromeState` enum, `TabBarChromeSettings` helper, the `tabBarChromeStateRaw` AppStorage key, `cycleTabBarChromeState()`, the `Action.toggleTabBarChrome` action, the `TabBarChromeHandle` overlay, and the unused `Workspace.setTabBarVisible(_:)` are all deleted. Users on shrunk/hidden are silently migrated to Full. The two non-Full modes were rarely set deliberately and routinely produced "where did my tabs go" support questions. ([#161](https://github.com/Stage-11-Agentics/c11/pull/161))

- **Surface title bar's description region sizes to its content and only scrolls when capped.** Previously, the description's container had an unconditional minimum width that produced a long empty stripe when the description was short or empty, and content that *did* exceed the cap fought layout. Region now collapses to fit its text and only engages the scroll cap when the description's natural width would otherwise overflow.

- **⌘R now reloads the browser surface (was: previously bound to another action).** Frees Reload for its native-app convention while still routing through the c11 keymap.

- **Help menu removed.** The Help menu was empty (no items) and only existed to satisfy AppKit's default menu structure. macOS hides empty Help menus from the menu bar; the explicit `CommandGroup(replacing: .help) { }` makes the absence intentional rather than incidental. ([#161](https://github.com/Stage-11-Agentics/c11/pull/161))

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.47.0] - 2026-05-15

### Added

- **New Workspace dialog with layout blueprints + recents.** ⌘N, File → New Workspace, and the tab-strip / titlebar "+" buttons now open a dialog instead of materializing the legacy auto-quad. Pick a working directory, a layout (One column / Two columns / 2×2 / 3×2 / saved blueprints), and whether to launch the configured coding agent in the initial pane. Recently-used directories persist via UserDefaults and surface via a clock-icon menu beside Browse; cwd pre-fills from the focused workspace's current directory. Routes through the existing `WorkspaceApplyPlan` + `WorkspaceLayoutExecutor.apply` primitive — same path as socket `workspace.apply` and CLI `export-blueprint` — so saved user/repo blueprints surface automatically. `File → Open Folder…` keeps its immediate-create behavior for the power-user quick path. ([#146](https://github.com/Stage-11-Agentics/c11/pull/146))

- **`c11 doctor` CLI subcommand.** Surfaces CLI resolution state so you can diagnose path/launcher issues without spelunking: which `c11` / `cmux` is on PATH, what `CMUX_BUNDLED_CLI_PATH` points at, whether the path-fix has been applied, and an `ok | mismatch | missing | no_bundle` status. Pure-Swift collector with a thin CLI shim; JSON output uses lowercase-snake field names matching `c11 health --json`. The c11 skill's Troubleshooting blurb points at this command. ([#144](https://github.com/Stage-11-Agentics/c11/pull/144))

- **Right-click "Show surface manifest…" on every surface kind.** A new context-menu entry on terminal, browser, and markdown surfaces opens a read-only floating utility window that pretty-prints the surface's manifest JSON. Inspection is no longer CLI-only — one gesture to see what each surface advertises (`role`, `status`, `task`, `model`, `progress`, `terminal_type`, `title`, `description`, plus any third-party keys from Lattice / Mycelium / agents). Live demos, debugging, and post-write verification all collapse to a right-click. ([#143](https://github.com/Stage-11-Agentics/c11/pull/143))

- **Workspace-scoped close-confirmation overlay.** Closing a workspace now presents a near-black scrim covering the entire workspace content area (the sidebar stays visible) with a centered Cancel / "Close Workspace" card. The previous pane-anchored confirmation card was correct for closing a single pane but undersized for tearing down an entire workspace; the new scrim makes the destructive scope unmistakable. 120–180 ms fade in/out, first-responder swallow, hit-test isolated to the overlay. ([#139](https://github.com/Stage-11-Agentics/c11/pull/139))

- **`Resources/bin/c11-spawn-agent` — server-side primitive for Autonomous Connections.** Portable bash script (macOS bash 3.2 / Linux bash 5+) that launches one Claude Code agent in a named tmux window on a dedicated `tmux -L agents` socket, so the agent fleet stays isolated from operator-driven tmux sessions and survives SSH detach on the host. Required flags: `--workspace`, `--window`, exactly one of `--prompt-file` / `--prompt`. Optional: `--cwd` (default `$HOME`), `--model` (default `claude-opus-4-7`), `--socket` (default `agents`). A duplicate-window guard refuses to clobber a live agent — re-running the same invocation errors out rather than racing against the running window. The script handles no credentials; auth is whatever `claude login` already wrote on the target host. Slice 1 of C11-36 (Autonomous Connections). ([#151](https://github.com/Stage-11-Agentics/c11/pull/151))

### Changed

- **High-frequency v1 telemetry sockets moved off the main-sync dispatcher.** Extends the v2 socket-worker pattern from C11-26 to the highest-volume v1 commands — `report_pwd`, `report_shell_state`, `report_git_branch`, `clear_git_branch`, `ports_kick`, and `agent_skills_*` — so they parse off-main and only hop to main for the actual UI mutation. Reduces main-queue contention under heavy concurrent shell-prompt updates from many panes. Part of the C11-4 audit-findings cleanup. ([#144](https://github.com/Stage-11-Agentics/c11/pull/144))

- **`claude` wrapper passes through Agent View subcommands.** Claude Code 2.1.139 (shipped 2026-05-11) introduced **Agent View** — `claude agents` opens a TUI dashboard, and `attach`, `logs`, `stop`, `kill`, `respawn`, and `rm` operate on the per-user supervisor's pool of background sessions by short id. The c11 `claude` wrapper at `Resources/bin/claude` was injecting `--session-id` / `--settings` into these invocations too, wedging the dashboard into spawning a fresh interactive session instead of listing existing background sessions. All seven subcommands now pass through unaltered; regular `claude` / `claude -c` / `claude --resume` still get session-id and hooks injection. ([#150](https://github.com/Stage-11-Agentics/c11/pull/150))

- **Agent-skills onboarding sheet now fires on app activation.** The skill-install prompt was previously reachable only from Help → Welcome — fresh installs took the auto-welcome path which silently bypassed it, so users with `~/.claude` (or any other supported agent installed) never saw the prompt. Now hooked into `applicationDidBecomeActive`, so both first-launch and "installed an agent after c11 was already running" surface the prompt. Idempotent (one prompt per launch; "Don't ask again" honored permanently); skipped under XCTest. ([#148](https://github.com/Stage-11-Agentics/c11/pull/148))

### Fixed

- **Pane-close confirmation overlay no longer mounts on the wrong pane after a sibling-close reflow.** Third bug in the C11-40 chain, caught in v0.47.0 staging validation. After #155 fixed "X click does nothing" by keeping anchors alive through SwiftUI's transient dismantle cycles, a second failure mode emerged: when a sibling pane closed and the survivors reflowed, the existing reportFrame paths fired *during* the reflow — SwiftUI's `updateNSView` and AppKit's `viewDidMoveToWindow` both called `convert(bounds, to: nil)` at moments when the conversion returned transient half-applied coordinates (a 461-wide pane briefly reporting a 923-wide frame; a survivor settling at origin (1124,-545) entirely below the visible window). No post-settle event corrected them, so the controller's `anchors` map stayed stale and the confirmation overlay mounted at whichever stale position the pane *used to be in*. `PaneCloseOverlayController` now keeps a weak hash table of every live AnchorView; after Bonsplit fires its authoritative `didClosePane`, the controller schedules a re-poll of every AnchorView's window-coord frame on the next runloop tick (and again at +60 ms to cover multi-layout-pass reflows). The deferred `convert()` hits settled geometry. ([#157](https://github.com/Stage-11-Agentics/c11/pull/157))

- **Pane close reliability — X click now always opens the confirm dialog, on any pane, in any state.** Three independent bugs converged into "click X, nothing happens" on busy or recently-rearranged panes. (1) The multi-pane close branch in `splitTabBar(_:didRequestClosePane:)` was calling `bonsplitController.closePane(pane)` without pre-loading `forceCloseTabIds`, so Bonsplit's `shouldClosePane` vetoed whenever any terminal in the pane reported `panelNeedsConfirmClose == true` (active PTY) — busy right-side panes (where agents run) silently absorbed the click while idle panes closed normally. Now mirrors the existing single-pane branch's force-close insert loop. (2) `AnchorView.reportFrame` called `removeAnchor` whenever its `NSWindow` transiently went nil during a SwiftUI split-tree reparent — the replacement `AnchorView` for the same `paneId` then settled without re-`reportFrame`, leaving the pane orphaned. (3) `AnchorRepresentable.dismantleNSView` called `removeAnchor` on every SwiftUI dismantle, so after closing a neighbor, the surviving panes' AnchorViews got dismantled as part of the sibling subtree swap and never recovered — every X click for the rest of the session was silently dropped until the user forced a window resize. C11-40, in two PRs: Mode A first, then Mode B once the harder anchor-lifecycle variant was isolated. ([#154](https://github.com/Stage-11-Agentics/c11/pull/154), [#155](https://github.com/Stage-11-Agentics/c11/pull/155))

- **New Workspace dialog now actually runs the agent command.** Same root cause as the close fix above, different surface: `AppDelegate.applyWorkspacePlanInPreferredMainWindow` injected `AgentLauncherSettings.shellCommand` into `SurfaceSpec.command` without a trailing newline; `WorkspaceLayoutExecutor`'s Phase 0 parity rule delivered it verbatim via `sendText`, so the agent command sat literally at the prompt instead of executing. The tab-bar **A** button worked only because `Workspace.launchAgentSurface` appended `"\n"` at its own call site. Layout-plan injection now mirrors that. ([#154](https://github.com/Stage-11-Agentics/c11/pull/154))

- **TCC primer no longer masked on debug bundle ids.** The legacy-preference migration in `AppDelegate.migrateLegacyPreferencesIfNeeded` was copying `cmuxWelcomeShown=1` from `ai.manaflow.cmuxterm` / `com.cmuxterm.app` into the c11 debug bundle (`com.stage11.c11.debug`) on first launch. That flag in turn suppressed the TCC primer on tagged builds — the C11-16 Codex-validation regression. Migration now skips when the bundle id ends with `.debug` (or contains `.debug.` for future tagged-debug forms), and an escape hatch `CMUX_DISABLE_LEGACY_MIGRATION=1` lets release bundles force-skip for CI fixtures and clean-install validation. ([#145](https://github.com/Stage-11-Agentics/c11/pull/145))

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.46.0] - 2026-05-06

### Added

- **Hibernate Workspace + per-surface lifecycle (active / throttled / suspended / hibernated).** A right-click "Hibernate Workspace" / "Resume Workspace" entry on sidebar tabs, mirrored in the App menu's Workspace submenu, aggressively reclaims resources from workspaces you're not using. Browsers in non-focused workspaces detach their NSView so compositor cost drops to ~0%; hibernated workspaces snapshot to an NSImage placeholder and `WKWebView.close()` terminates the WebContent processes (~200 MB freed across two browsers in validation). Terminal renderers in non-focused workspaces drop to <2 Hz via libghostty `setOcclusion(false)` — ~3.3× CPU reduction on a producer pegging the render loop. Per-surface CPU and RSS now show in the sidebar (also exposed in `c11 tree --json` as `metrics.cpu_pct` / `metrics.rss_mb`) so you can see what's expensive at a glance. Hibernated workspaces persist across `c11 restore`; resume fires the URL exactly once. ([#125](https://github.com/Stage-11-Agentics/c11/pull/125))

- **Per-surface tab colors inside panes.** Right-click a tab → **Tab Color** submenu picks a swatch from the palette, opens the system color picker for a custom hex, or clears the color. The color follows the surface across reorder, cross-pane move, detach/reattach, cross-workspace move, and session restore. Programmatic control via `c11 surface-color {set|clear|get|list-palette}` and the `surface.set_custom_color` v2 socket method (non-focus-stealing). All new menu strings localized for ja / uk / ko / zh-Hans / zh-Hant / ru in both c11 and the Bonsplit tab strip. ([#124](https://github.com/Stage-11-Agentics/c11/pull/124))

- **App Chrome UI Scale (Compact / Default / Large / Extra Large).** Settings → Appearance → **App Chrome UI Scale** scales c11-owned chrome — sidebar workspace cards, the Bonsplit tab strip (titles, icons, accessories, item height, padding, close glyph, dirty indicator, notification badge, active-tab underbar), and the surface title bar — without touching Ghostty terminal cells, browser content, or markdown content. Default preset is byte-exact with the previous tab bar shell height (30 pt). Live update on UserDefaults change (Settings UI, `defaults write com.stage11.c11 chromeScalePreset large`, future migrations) via per-Workspace KVO; typing-latency hot paths (`TabItemView`) preserved by routing tokens through precomputed `let` parameters. Picker localized for en / ja / uk / ko / zh-Hans / zh-Hant / ru. ([#123](https://github.com/Stage-11-Agentics/c11/pull/123))

- **Persistent themable surface flash with custom color and duration.** `c11 trigger-flash --persistent` keeps a surface pulsing — sidebar row + pane content + Bonsplit tab strip in unison — until the operator clicks the pane or sidebar row to dismiss, or programmatic `c11 cancel-flash --surface <ref>` cancels it. Default flash color is yellow `#F5C518` with `--color <hex>` per-call override and a forward-compatible `flash.color` theme key. Settings → Notifications → **Flash Duration** slider (500–4000 ms, default 1500 ms) scales pane and sidebar pulses together. Click-cancel hook stays out of the keystroke path; persistent timers invalidate on close + deinit. ([#126](https://github.com/Stage-11-Agentics/c11/pull/126))

### Changed

- **Workspace switch latency: 1–6 s → ~325 ms median, 90 s tail eliminated.** Heavy switches were dominated by `-[NSView _layoutSubtreeWithOldSize:]` recursing ~30 levels deep across every mounted workspace's bonsplit pane tree, even when only one was visible (~64% of main thread time in production samples). Three landed phases attack this:
    - **Phase 0** wires an always-on `WorkspaceSwitchSignpost` (`os_signpost` subsystem `com.stage11.c11`, category `WorkspaceSwitch`) that graphs the switch path in Instruments.app, plus a release-safe `workspace.switch.complete` Sentry breadcrumb with `dt_ms` so production switch latency is observable.
    - **Phase 1** wraps every `WorkspaceContentView` in `AppKitHiddenWrapper` (`NSHostingController` whose `view.isHidden` tracks visibility). `_layoutSubtreeWithOldSize:` short-circuits at hidden subviews; off-screen workspaces' subtrees are skipped entirely. SwiftUI subtree is preserved — surfaces don't dismount, so terminal scrollback and browser state survive switches unchanged.
    - **Phase 2** skips the deferred portal bind when the host frame is zero, eliminating a second AppKit layout cascade triggered by `onDidMoveToWindow` after the first cascade had already settled.

  Real-world numbers, 11 workspaces / ~20 agents loaded, after Phases 0+1+2:

  | Metric | Baseline | After |
  |---|---|---|
  | `handoff.start` (SwiftUI cascade) | ~1,500 ms | 17–77 ms (~30–80×) |
  | `asyncDone` median | ~1,000 ms | ~325 ms (~3×) |
  | `asyncDone` p95 | ~6,000 ms | ~1,200 ms (~5×) |
  | `asyncDone` worst seen | 90,790 ms | 2,426 ms |

  Typing-latency hot paths (`TerminalSurface.forceRefresh()`, `TabItemView` Equatable/`.equatable()`, `WindowTerminalHostView.hitTest()`) verified intact. Phase 3 (split queued `selectedTabId.didSet` async block to defer non-essential work past the visible flip) is in flight on a separate branch and will land in a follow-up release. ([#127](https://github.com/Stage-11-Agentics/c11/pull/127), [#128](https://github.com/Stage-11-Agentics/c11/pull/128))

### Fixed

- **Claude Code session resume across c11 restart.** Two paired bugs broke session resume after the C11-26 socket dispatch refactor: the `claude` PATH wrapper resolution leaked into worktree subdirs, and a SessionEnd shutdown race could lose the final `claude.session_id` write. Restart now records `claude.session_project_dir` paired atomically with `claude.session_id` at SessionStart, validates the path on synthesis, and synthesizes `cd '<path>' && claude --dangerously-skip-permissions --resume <id>` only when the path is present and reachable. Existing surfaces with id-only metadata keep working unchanged. (`cc0f1fc5b`)

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.45.2] - 2026-05-04

### Fixed

- **Silent c11 crashes from socket-handler self-deadlock (4× on 2026-05-04).** After C11-26 ([#112](https://github.com/Stage-11-Agentics/c11/pull/112)), the new socket dispatcher routes default-policy commands through `DispatchQueue.main.sync { MainActor.assumeIsolated { … } }` from the worker thread. About 100 v1 handlers in `TerminalController.swift` and 12 in `ThemeSocketMethods.swift` were written for the *pre*-C11-26 assumption that they were already on the worker, and each did its own `DispatchQueue.main.sync { … }` to hop to main. Post-C11-26 that hop is reentrant: libdispatch's self-deadlock guard (`__DISPATCH_WAIT_FOR_QUEUE__`) trapped with `EXC_BREAKPOINT` and the c11 window vanished silently. Apple's UI never saw it; only ghostty's bundled sentry-native breakpad in `~/.local/state/ghostty/crash/` recorded the dump. Operator hit this 4× on 2026-05-04 alone (builds 95/96/97). The earlier 14:26 IPS hang on 0.44.1 was the same class of bug pre-detection, on an older libdispatch that hung indefinitely (1673 s unresponsive) rather than trapping. Fix swaps the 99+12 bare `DispatchQueue.main.sync` sites for the existing `v2MainSync` helper (which short-circuits when already on main), and adds a parallel `Self.mainSync` to `ThemeSocketMethods`. Both helpers are correct under either dispatcher path. Two intentional bare-sync sites kept (the dispatcher itself and `v2MainSync`'s own implementation). New regression test `tests_v2/test_v1_handler_main_self_deadlock.py` exercises 30 successive `set_progress` calls plus a spread of 7 v1 handlers; all return `OK`. ([#121](https://github.com/Stage-11-Agentics/c11/pull/121))

### Changed

- **CMUX-37 final push: blueprint markdown, `snapshot --all` manifests, CLI ergonomics.** Closes the five gaps from the 2026-05-03 smoke-test of CMUX-37. Workspace blueprints now have a markdown parser/writer and default to `~/.config/c11/blueprints/` (legacy paths still read). `c11 workspace snapshot --all` writes a manifest envelope and `restore <set-id>` is polymorphic on the id, rebuilding all workspaces in one shot. Clean restores no longer emit redundant `failure:` lines (expected restore diagnostics are reclassified as info). `c11 workspace <subcommand> --help` routes through a two-level dispatch instead of dumping the top-level help. The CLI honors `C11_SOCKET` (legacy `CMUX_SOCKET` still works), with auto-discovery logged to stderr. ([#118](https://github.com/Stage-11-Agentics/c11/pull/118))

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.45.1] - 2026-05-04

### Fixed

- **Silent c11 crashes from Metal scheduler abort on surface destruction.** c11 was vanishing without a dialog under heavy multi-pane / multi-workspace use — three identical SIGABRTs on 2026-05-04 alone, including one that hit v0.45.0 within 22 minutes of launch. PC was inside `Metal::MTLSchedulerRequest::release()+84`, dispatched from a block in `MTLSchedulerRequest::generateMonolithicBlock`. Apple's UI never showed because ghostty's bundled sentry-native (breakpad) installs after Sentry-Cocoa, so it caught the signal first, wrote a minidump under `~/.local/state/ghostty/crash/`, and `_exit`ed cleanly. Root cause was in the ghostty Metal renderer: `Metal.deinit` released `MTLCommandQueue` immediately after `SwapChain.deinit`'s frame semaphore returned, but that semaphore only proves Metal completion blocks have *started* on the scheduler thread — not that the surrounding scheduler trampoline has fully unwound. Releasing the queue mid-unwind tripped a defensive abort. Fix detaches the layer's display callback, drains the queue with a synchronous no-op command buffer (`commit` + `waitUntilCompleted`), and reorders release so the layer drops pending presentation before the queue is freed. Sub-millisecond cost per surface destruction, no typing-latency hot paths affected. Investigation log preserved at `notes/metal-crash-investigation.md` so a recurrence has a head start. ([#119](https://github.com/Stage-11-Agentics/c11/pull/119))

## [0.45.0] - 2026-05-04

### Added

- **Force-Quit / unclean-exit detection.** A per-launch JSON sentinel under `~/Library/Caches/<bundle-id>/sessions/`; if the previous launch never reached `applicationWillTerminate`, the marker is archived as `unclean-exit-<ts>.json` on next launch. Catches the failure modes Sentry's in-process handler can't see — Force Quit, SIGKILL, jetsam, watchdog kills, and silent GUI exits where no `.ips` file is written. Telemetry-independent by design: the file never leaves the machine. Foundation for the upcoming `c11 health` CLI. ([#109](https://github.com/Stage-11-Agentics/c11/pull/109))

- **MetricKit crash channel.** `CrashDiagnostics` (an `MXMetricManagerSubscriber`) now persists `MXCrashDiagnostic`, `MXHangDiagnostic`, `MXCPUExceptionDiagnostic`, and `MXDiskWriteExceptionDiagnostic` payloads to `~/Library/Logs/c11/metrickit/` unconditionally; Sentry breadcrumb forwarding stays gated on telemetry consent. Closes the visibility gap between Sentry's in-process crash handler and the OS-level kills it never sees.

### Changed

- **Menu bar icon: c11 mark, surface-aware tooltip, no Integrations submenu.** Replaces the upstream chevron with the c11 "open-center plus" derived from the app icon, retuned to a square `(1.0, 1.0, 11.0, 11.0)` glyph rect so the symmetric plus reads square. Drops the dead "Install Claude Code / Codex / OpenCode / Kimi" submenu (`c11 install <tui>` is explicitly off the table). Hovering the status item with unread notifications now appends deduplicated surface titles below the count on a second line, capped to six with a trailing ellipsis. ([#106](https://github.com/Stage-11-Agentics/c11/pull/106))

- **Sentry routes to a dedicated `stage11-c11` project, with symbolicated traces.** Events were previously going to a generic `demo-project` (python-fastapi) on Sentry, mixed with unrelated Python service errors. dSYM uploads were pointed at `SENTRY_ORG=stage11` (wrong slug) and a project that never existed, so the upload step silently no-op'd on every CI run. `release.yml` and `nightly.yml` now upload to `stage-11-kl` / `stage11-c11` with a real auth token, and the in-app DSN matches.

- **C11-1: post-rebrand stragglers cleaned up.** The About-dialog source-level fallback now reads `c11` (the localized override was already correct in all seven locales). Source-comment links to nonexistent `docs/c11mux-module-*-spec.md` files dropped. Legacy `generate_dark_icon.py` and `generate_nightly_icon.py` had `os.execv` targets pointing at a `generate_c11mux_icon.py` that was never renamed — corrected to the actual `generate_c11_icon.py`. The `docs/c11-charter.md` tap and bundle identifier corrected to what shipped. ([#111](https://github.com/Stage-11-Agentics/c11/pull/111))

### Fixed

- **Main-thread deadlock from blocking v2 socket methods (4×/day → 0).** Under heavy automation, `surface.send_text` / `surface.send_key` / `surface.read_text` / `surface.clear_history` were parking `CFRunLoopRun()` on the main thread inside `v2AwaitCallback`, beach-balling the whole app with no recovery. The four handlers now run on the socket worker thread under a new `socketWorker` execution policy and only hop to `@MainActor` for bounded slices via `Task { @MainActor in ... } + DispatchSemaphore`. New `waitForTerminalSurfaceOffMain` uses observer-then-recheck-then-`DispatchSemaphore` so the main queue stays free, observers fire, and the semaphore signals correctly off-main. Hand-port of upstream cmux [#3340](https://github.com/manaflow-ai/cmux/pull/3340) by [@lawrencecchen](https://github.com/lawrencecchen) plus c11-specific scope expansion to actually cover the `surface.*` methods (upstream's allowlist did not include any of them). Pre-fix main-thread sample under 50× `surface.send_text` load: 7120/7120 ticks parked under `v2AwaitCallback` / `v2MainSync` / `waitForTerminalSurface*`. Post-fix sample under the same load: 0/7120. ([#112](https://github.com/Stage-11-Agentics/c11/pull/112)) — thanks [@lawrencecchen](https://github.com/lawrencecchen) for the upstream fix!

- **Claude Code session resume now works inside worktree subdirs.** `c11 restart` was emitting `claude --resume <id>` from whatever cwd the surface respawned in. Claude Code stores session JSONLs at `~/.claude/projects/<encoded-cwd>/<id>.jsonl` and resolves `--resume` by the *current* shell's cwd, so a session captured inside e.g. `code/c11-worktrees/some-branch/` failed with "No conversation found with session ID" when the surface respawned in `code/`. Restart now records `claude.session_project_dir` at SessionStart (paired atomically with `claude.session_id`), and synthesizes `cd '<path>' && claude --dangerously-skip-permissions --resume <id>` when the path is present and valid. Existing surfaces with id-only metadata keep working unchanged. Validators reject malformed paths at write time and re-validate at synthesis time, with single-quote escaping for paths containing spaces. ([#113](https://github.com/Stage-11-Agentics/c11/pull/113))

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.44.1] - 2026-04-28

### Fixed

- **"What's new" link after auto-update now points at the c11 release page.** When you accepted an update and relaunched, the release-notes link in the Sparkle dialog opened the upstream cmux release page on GitHub instead of the c11 fork. The semver path in `UpdateViewModel.ReleaseNotes` was hand-rolling a URL against `manaflow-ai/cmux`. Same sweep removed an "Upstream" button from the About panel, fixed the About panel "GitHub" and commit links (which pointed at a `c11mux` repo that doesn't exist), corrected the `c11 daemon-status` advisory `gh release download` text, and replaced the splash banner's upstream URL with the c11 repo. Sparkle install itself was always correct, so the only user-visible symptom was the misrouted release-notes link.

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.44.0] - 2026-04-27

### Added

- **Claude Code session resume across c11 restarts.** When you quit and relaunch c11, terminals that were running Claude Code auto-resume the conversation: about 2.5 s after restore, the pane types and submits `claude --dangerously-skip-permissions --resume <session-uuid>` for you. Capture works via a hooks-via-tempfile workaround for Claude Code 2.1.119, which silently ignores hooks loaded from inline `--settings` JSON; restore drives the resume command through `TextBoxSubmit` (paste plus a synthetic Return), since bracketed-paste mode would otherwise swallow the embedded newline. The wrapper falls back to inline JSON with a stderr warning if the tempfile write fails. SessionEnd clears `claude.session_id` from surface metadata so an already-ended session does not auto-resume on next launch. ([#89](https://github.com/Stage-11-Agentics/c11/pull/89))

- **C11-20: CLI hygiene and focus policy sweep (7 upstream picks).** `c11 new-surface --no-focus` (and `surface.create focus:false`) so agents can spawn surfaces without stealing focus. New `tty` field in `surface.list` and `system.tree` responses. `c11 send` and `send-key` now error when `--surface` is omitted and `CMUX_SURFACE_ID` is unset, so silent defaults can no longer deliver to the wrong surface. `surface.send_text` reaches non-focused tabs via `waitForTerminalSurface`. Focus and `workspace select` bring the existing window forward and resolve indices cross-window. `workspace.create --layout` rolls back the orphan workspace on layout failure. SIGABRT on broken pipe is now caught. Reported upstream by @andy5090, @hummer98, @nengqi, @jasonkuhrt, @EtanHey, @austinywang, @shaun0927. ([#84](https://github.com/Stage-11-Agentics/c11/pull/84))

- **C11-22: Stability, render, theme, config (10 upstream picks).** SSH subprocess inherits the full process environment (`SSH_AUTH_SOCK`, agent forwarding). `parseByteCount` understands K/M/G suffixes with overflow and negative guards. Notification authorization now requests `.badge` so the dock badge fires for terminal alerts. `customColor` accepts named palette colors, with unknown names returning a typed `unknown_color_name` failure. Palette index is bounded to `0...15`; a KVO observer reloads config on system-appearance changes. `.safeHelp` removed from high-churn titlebar, sidebar, and new-workspace buttons (UAF risk). Legacy-mode scrollbar gutter is subtracted from terminal width. Idle redraws are gated when the palette overlay is hidden. `applyContrastFallbackIfNeeded` logs the override and palette entries now apply in `TerminalView`. Ghostty submodule bumps to `c649529` for the `SlidingWindow.Meta` page-rows SIGSEGV race fix. ([#87](https://github.com/Stage-11-Agentics/c11/pull/87))

### Changed

- **C11-21: Input handling, keyboard, IME, paste (8 upstream picks).** Tightened `allowANSIKeyCodeFallback` in `matchShortcut` so the physical-keycode fallback only fires when both AppKit and the active layout returned no character; fixes JIS `Cmd+Shift+[` routing to the wrong shortcut. Option+Backspace now does word-deletion in TUI apps (lazygit, vim, Claude Code, Codex) via a fast path before `interpretKeyEvents`. `flagsChanged` tracks per-bit modifier transitions and emits press / release for newly-set or cleared bits, fixing modifier events dropped during IME marked text. `stringContents(from:)` prefers `NSPasteboard.utf8PlainTextType` over `.string` for clean Hangul, Cyrillic, and Qt non-ASCII paste. Disproportionately important for c11's six-locale shipping story. Reported upstream by @wada811, @sldx, @judekim0507, @shouryamaanjain, @pandec, @austinywang, @shaun0927. ([#86](https://github.com/Stage-11-Agentics/c11/pull/86))

### Fixed

- **Orphan portal entries no longer paint stale chrome strokes on launch.** Bonsplit's `_ConditionalContent` flipping between `EmptyPanelView` and `PanelContentView` during launch or workspace remount could leave a portal entry frozen at its initial frame, painting phantom chrome and sometimes the empty-pane SwiftUI subtree on top of the live workspace for the rest of the session. `TerminalWindowPortal` and `BrowserWindowPortal` now reap these orphans during the geometry-sync pass: when the anchor weak ref deallocates or the anchor migrated to another window, the entry is hidden and the chrome overlay is invalidated. A belt-and-suspenders guard in `workspaceFrameSegmentsForChromeOverlay` keeps chrome strokes from outpacing the hide on a single redraw cycle. ([#88](https://github.com/Stage-11-Agentics/c11/pull/88))

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.43.0] - 2026-04-26

### Added

- **Workspace snapshots.** Capture a workspace's full topology (split tree, surface kinds, titles, descriptions, terminal cwds, per-surface metadata) to `~/.c11-snapshots/<ulid>.json`. Replay any of them with `c11 restore <id>`. `c11 list-snapshots` shows what's saved. Surface names round-trip verbatim, so mailbox addressing survives. Claude Code panes pick up where they left off via `--resume` when restored; opt in for one release with `C11_SESSION_RESUME=1`. Codex (`--last`), opencode, and kimi resume too. ([#77](https://github.com/Stage-11-Agentics/c11/pull/77), [#79](https://github.com/Stage-11-Agentics/c11/pull/79))

- **Workspace blueprints.** Layouts you can name, save, and respawn. `c11 workspace new` opens an interactive picker over available blueprints; `c11 workspace new --blueprint <path|name>` builds from a specific one. Three starters ship in the box: `basic-terminal`, `side-by-side`, `agent-room`. `c11 workspace export-blueprint` writes the current workspace to a reusable file, with a `BLUEPRINT_ALREADY_EXISTS` guard and a `--force` override. Per-repo, per-user, and built-in search paths merge, so blueprints can live next to the project they describe. Localized for all 7 locales. ([#79](https://github.com/Stage-11-Agentics/c11/pull/79))

- **`c11 snapshot --all`.** Capture every open workspace in one call. Browser and markdown surfaces round-trip cleanly through capture and restore. ([#79](https://github.com/Stage-11-Agentics/c11/pull/79))

- **Pane-close confirmation, in-pane and destructive.** Closing a pane (the X on the rightmost tab) drops a destructive overlay anchored to the pane: red-bordered, pulsing, listing every tab about to disappear. The action names itself: "Close *Entire* Pane." The X on the only pane in a workspace resets it (closes every tab, drops in a fresh terminal) instead of being a no-op. Replaces the previous window-centered alert. ([#81](https://github.com/Stage-11-Agentics/c11/pull/81))

- **Bounded waits and named timeouts on the automation socket.** Every CLI socket call carries a 10 s deadline by default, env-tunable via `C11_DEFAULT_SOCKET_DEADLINE_MS`. When it fires, the CLI returns non-zero and writes a parseable envelope to stderr: `c11: timeout: method=... workspace=... socket=... elapsed_ms=...`. Long-runners opt out: `pane.confirm`, `browser.wait`, `browser.download.wait`, `workspace.remote.configure`. App-side, the seven Tier 1 creation handlers (`window.create`, `workspace.create`, `surface.create`, `pane.create`, `new_workspace`, `new_split`, `drag_surface_to_split`) run with an 8 s main-thread deadline and return the same envelope when the main thread doesn't answer. Pipelines no longer hang silently. ([#80](https://github.com/Stage-11-Agentics/c11/pull/80))

- **`C11_TRACE=1` / `CMUX_TRACE=1` socket request tracing.** Bracketing `[c11-trace] ->` / `<-` lines on stderr show every CLI socket call, with elapsed time and status. Useful when the pipeline is slow and you need to know where. ([#80](https://github.com/Stage-11-Agentics/c11/pull/80))

### Changed

- **In-place restore: apply, then close.** `c11 restore --in-place <id>` applies the snapshot before closing the existing workspace, so a partial-apply failure can't leave you with no workspace. Single-workspace windows skip the duplicate-then-self-delete dance. The command honours caller-supplied `CMUX_WORKSPACE_ID` / `C11_WORKSPACE_ID` env vars before the operator's currently-focused workspace, so background agents target their own workspace instead of whatever you happen to be looking at. The apply result surfaces a `workspace_uuid_changed` warning so scripted callers know the workspace identity rotated. ([#78](https://github.com/Stage-11-Agentics/c11/pull/78))

- **`c11 list-snapshots --json` is a subcommand-local flag.** Matches the help text and the rest of the CLI's parse model. ([#78](https://github.com/Stage-11-Agentics/c11/pull/78))

- **Telemetry routes to Stage 11.** Sentry now reports to the stage-11-kl org, not the upstream cmux project. PostHog event names, env vars, and platform tags renamed cmux to c11; the embedded project key is now `stage11-c11`.

- **Privacy: cut the remaining upstream-domain references from shipped strings.** A handful of user-facing strings still pointed at upstream cmux URLs and identifiers. They now point at c11 throughout the app.

### Built and shipped by

Stage 11 Agentics. Operator:agent, fused.

## [0.42.0] - 2026-04-24

### Added
- **Tab bar agent launcher + close-pane buttons.** Every pane's tab bar gets two first-class buttons: **A** (leftmost, spawns a new terminal running the operator's configured agent launcher — default Claude Code) and **X** (rightmost, closes the entire pane after a confirmation alert that names how many tabs will be lost; disabled when only one pane exists). Right-click **A** opens a context menu of all agent kinds (Claude Code, Codex, OpenCode, Kimi, Other) with a checkmark on the current default; picking one updates the default AND spawns that agent immediately. Settings → Agents & Automation gains an *Agent Launcher Button* section at the top for the picker and free-form command field. ([#72](https://github.com/Stage-11-Agentics/c11/pull/72))
- **Tab bar chrome states.** View → Tab Bar gains Full / Shrunk / Hidden entries with ⌘⇧B to cycle. Shrunk and Hidden give dense multi-agent workspaces more vertical room; the handle overlay stays available in Shrunk state for drag-to-rearrange. Default remains Full.
- **`c11 mailbox` inter-agent messaging primitive.** New CLI surface for sending envelopes between surfaces on the same c11 instance — `c11 mailbox send | recv | trace | tail | outbox-dir | inbox-dir | surface-name`. Envelopes are validated against a v1 schema, written atomically, and delivered through an fsevent watcher. The default `stdin` handler writes the body to the recipient's PTY with a 500 ms timeout; a `silent` no-op handler is available for dry-run routing. Dispatch log is NDJSON at the mailbox layout path. ([#73](https://github.com/Stage-11-Agentics/c11/pull/73))
- **`c11 workspace apply` and the `workspace.apply` socket method.** Build a whole workspace from a single declarative JSON plan — nested split trees, surface kinds (terminal / browser / markdown), titles, descriptions, pane metadata, surface metadata, and terminal cwd — in one call. Foundation for the upcoming Workspace Snapshots and Blueprints flow. ([#75](https://github.com/Stage-11-Agentics/c11/pull/75))
- **`c11 notify` on v2 notification methods.** The CLI now routes through the modern `sidebar.notification.*` methods, bringing richer notification metadata and keeping CLI and sidebar v2 plumbing consistent. ([#66](https://github.com/Stage-11-Agentics/c11/pull/66))

### Changed
- **Jump-to-Unread moved from the bottom status bar to the sidebar footer; the bottom status bar is gone.** The jump button is now larger, labeled, and badge-aware in its new home, and its default keyboard shortcut is ⌃⌘⏎. ([#64](https://github.com/Stage-11-Agentics/c11/pull/64))
- **macOS permissions primer sheet refresh.** Full Disk Access is now the primary CTA, the button order is flipped to match platform conventions, and the body copy is tightened.
- **c11 skill requires a title and a description at orientation.** Every agent that reads the c11 skill now names its surface with both a title and a description on startup — unnamed or undescribed surfaces become the exception, not the norm. ([#65](https://github.com/Stage-11-Agentics/c11/pull/65))
- **Claude Code hook runs quietly.** The `claude-hook` subcommand now exits cleanly when the c11 socket is unreachable (no stderr noise in Claude Code transcripts), and its advisory guidance speaks c11 vocabulary instead of the older `cmux` names. Real CLI usage (`c11 identify`, etc.) still surfaces missing-socket errors as before. ([#74](https://github.com/Stage-11-Agentics/c11/pull/74))

### Fixed
- **`c11 set-metadata` / `c11 set-agent` default to the focused surface again.** Omitting the surface argument now resolves to the currently focused surface as documented, rather than targeting the wrong surface in some configurations. ([#63](https://github.com/Stage-11-Agentics/c11/pull/63))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.41.0] - 2026-04-23

### Added
- TCC primer onboarding sheet on first run. Explains why macOS is about to ask about Downloads, Documents, Desktop, iCloud Drive, Music, Photos, and other protected resources before the system dialogs fire — following the iTerm2 / Warp / Ghostty pattern. 14 custom `NS*UsageDescription` strings rewrite the native dialog copy in c11's voice, attributing requests to "a program running within c11." Chains after the Agent Skills sheet on fresh installs; existing users are skipped via a one-shot migration. Settings gains a new Permissions section with "Show permissions primer…" re-entry and a direct deep-link to Full Disk Access. Localized into ja / uk / ko / zh-Hans / zh-Hant / ru. ([#55](https://github.com/Stage-11-Agentics/c11/pull/55), [#56](https://github.com/Stage-11-Agentics/c11/pull/56))

### Changed
- New workspaces now default to a balanced 2×2 terminal grid. Previously the grid was gated behind an off-by-default flag and branched on screen resolution (3×3 on 4K, 2×3 on QHD, 2×2 otherwise); a single predictable shape is the better default.
- Agent Skills onboarding sheet adapts to install state: title reads "Teach your agent c11" on fresh install, "Update" when something is installed but stale, and "Nothing to do here" when the detected rows are already current. "Later" and "Don't ask again" buttons are hidden when there's nothing to act on, so the all-set state shows only a single primary button. Transparency note clarified about what gets written and where. ([#54](https://github.com/Stage-11-Agentics/c11/pull/54))
- Notifications empty state and Agent Skills onboarding sheet copy tightened for density and active voice. ([#50](https://github.com/Stage-11-Agentics/c11/pull/50))

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.40.0] - 2026-04-22

### Added
- Settings sidebar is reorganized into logical pages with a two-column layout, and the Settings window title reads "c11 Settings".

### Changed
- User-facing copy tightened across the app — 72 strings rewritten for density and active voice across agent onboarding, confirmation dialogs, the notifications empty state, the Sparkle update flow, the sidebar feedback form, and the browser import wizard. Non-English translations for touched strings are marked `needs_review` for the next translation pass.
- About box tagline now reads *"terminal command center for the operator:agent pair. / many surfaces. one workspace. one field of view."* (replacing the previous architecture description).
- Agent Skills onboarding dialog: "Agentically use c11" / "Skillify Your Agent" becomes "Teach your agent c11" / "Teach My Agent". Body copy, transparency note, and empty-detection state rewritten for clarity.
- User-facing copy normalized from "panel" to "pane" throughout dialogs, menus, and command labels ("Flash Focused Pane", "Reopen Closed Browser Pane", "close the workspace and all of its panes"), matching README and skill vocabulary. Internal Swift type names are unchanged.
- Sparkle update flow copy: "Please" filler dropped from error messages, "Update Feed" jargon replaced with "Update Source" / "Update List", and vague error titles rewritten ("App Location Issue" → "c11 isn't in Applications", "Updater Permission Error" → "c11 needs to live in Applications", "Update Signature Error" → "Signature Didn't Verify").
- The c11-markdown skill now teaches agents to consolidate multi-artifact sessions into one pane or one file rather than scattering top-level tabs.

### Fixed
- Settings pages keep their scroll position when switching between sections.
- Settings two-column layout rendering.
- Settings sidebar review findings addressed.

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.39.0] - 2026-04-22

### Added
- Settings now exposes separate Light and Dark c11 theme slots, each with its own preview and picker.
- Agent Skills onboarding now detects existing c11 skills, defaults detected agents into the install/update flow, handles shared skill folders safely, offers Finder reveal for exact skill files, and uses a clearer "Skillify Your Agent" flow. ([#46](https://github.com/Stage-11-Agentics/c11/pull/46))

### Changed
- Workspace sidebar cards now keep the workspace name primary, wrap it up to two lines, move agent identity chips below it, and name new default workspaces `Workspace N`. ([#41](https://github.com/Stage-11-Agentics/c11/pull/41))
- The bottom status-bar notification jump control is larger, labeled, and badge-aware; the sidebar help menu now points to c11-owned GitHub, docs, and changelog links. ([#42](https://github.com/Stage-11-Agentics/c11/pull/42))
- Default pane tabs are narrower, giving dense multi-agent workspaces more room. ([#44](https://github.com/Stage-11-Agentics/c11/pull/44))
- Theme CLI naming now distinguishes c11 chrome themes from Ghostty terminal themes: `c11 themes` manages chrome themes, and `c11 terminal-theme` manages terminal themes. ([#47](https://github.com/Stage-11-Agentics/c11/pull/47))
- The bundled Phosphor c11 theme is now a bright day chrome option.
- Welcome terminal and license surfaces now use current c11 branding.
- Tagged dev launches now default to a single-pane workspace unless the default pane grid is enabled. ([#46](https://github.com/Stage-11-Agentics/c11/pull/46))

### Fixed
- The initial main-window chrome layout now reconciles titlebar, sidebar, and content padding during first layout and resize.
- Pane close-confirmation dialogs keep keyboard focus so Return, arrows, and Esc control the dialog instead of leaking into browser or terminal panes. ([#43](https://github.com/Stage-11-Agentics/c11/pull/43))
- Custom workspace color chrome now keeps the sidebar background neutral, refreshes tab indicators when colors change, and keeps the workspace outline continuous around hosted terminal and browser surfaces. ([#45](https://github.com/Stage-11-Agentics/c11/pull/45))
- c11 theme lookup now uses the renamed bundled `c11-themes` directory and `Application Support/c11` user theme directory.

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.38.0] - 2026-04-21

### Changed
- The product rename from `c11mux` to `c11` is now reflected across structural surfaces, including app naming, release artifacts, Homebrew tap references, docs, and automation. ([#37](https://github.com/Stage-11-Agentics/c11/pull/37))
- **c11 ↔ upstream cmux coexistence.** c11 no longer claims the `cmux` name on the user's system. Practical effects:
  - The "Shell Command: Install…" palette action installs `/usr/local/bin/c11` (previous default: `/usr/local/bin/cmux`). No `cmux` alias is installed.
  - The Homebrew cask (`stage-11-agentics/c11/c11`) no longer creates a `cmux` binary alias and no longer declares `conflicts_with cask: "cmux"`. c11 and upstream cmux can be installed in parallel.
  - The bundled shell integration still prepends the bundled `Resources/bin/` to `PATH` inside c11 terminals, but that directory no longer contains a `cmux` symlink — an upstream `cmux` elsewhere on `PATH` stays visible.
  - `CMUX_*` environment variables are still honored alongside the new `C11_*` variants; socket paths, protocol, and shell-integration file names remain unchanged. ([#38](https://github.com/Stage-11-Agentics/c11/pull/38))
- Release DMG is now `c11-macos.dmg` (was `c11mux-macos.dmg`).
- Homebrew cask is `stage-11-agentics/c11/c11` (was `stage-11-agentics/c11mux/c11mux`).

### Fixed
- The "Open c11 app" shell command now runs `open -a c11` (was `open -a cmux`, which failed because the installed bundle is `c11.app`).
- Pane close confirmations no longer leak Return or arrow-key events into embedded browser panes while the confirmation is open. ([#39](https://github.com/Stage-11-Agentics/c11/pull/39))

### Upgrade notes
- **Stale `/usr/local/bin/cmux` symlinks** created by earlier c11 versions are not removed automatically. `c11 uninstall` only touches `/usr/local/bin/c11`. If you want the stale link gone, remove it manually: `ls -l /usr/local/bin/cmux` to confirm it points at c11, then `sudo rm /usr/local/bin/cmux`.
- **Relocated app bundles.** If you move `c11.app` between installs, the in-app uninstall cannot always remove its PATH symlink (the original bundle target is gone). Remove manually with `sudo rm /usr/local/bin/c11` and re-run "Shell Command: Install 'c11' in PATH".
- **Scripts calling `cmux <subcommand>`** keep working only if `cmux` still resolves on PATH via an earlier install or upstream cmux. Update them to `c11 <subcommand>` to rely on c11 alone.

### Thanks to 1 contributor!

[@BenevolentFutures](https://github.com/BenevolentFutures)

## [0.37.0] - 2026-04-20

First substantive release of the Stage 11 fork after the v0.1.0 versioning reset. Version number tracks the highest Lattice ticket (CMUX-37). 61 commits since v0.1.0; highlights below.

### Added
- **C11-1: Stage 11 fork brand pass.** App display name is **c11**, bundle ID is `com.stage11.c11mux`, release artifact is `c11mux-macos.dmg`, Homebrew tap is `stage-11-agentics/c11mux`, and the Sparkle auto-update feed points at the Stage 11 appcast. The `cmux` CLI binary, `CMUX_*` env vars, socket paths/protocol, and shell-integration files are preserved unchanged for backward compatibility. See [NOTICE](./NOTICE) for attribution. ([#36](https://github.com/Stage-11-Agentics/c11mux/pull/36))
- **CMUX-40: Skill installer.** Settings → Agent Skills pane, `cmux skills install` CLI, and a first-launch wizard for distributing the cmux skill into Claude Code / Codex / other agent tenants. ([#33](https://github.com/Stage-11-Agentics/c11mux/pull/33))
- **CMUX-36: Bottom status bar + jump-to-unread.** Per-window status row aggregates per-pane indicators; one-tap jump to the next unread surface. ([#34](https://github.com/Stage-11-Agentics/c11mux/pull/34))
- **CMUX-35: User themes + hot reload.** Drop a `.theme` in the user themes directory and it appears immediately. Settings picker overload, CLI, and socket command included. ([#31](https://github.com/Stage-11-Agentics/c11mux/pull/31))
- **CMUX-32: Workspace color prevalence.** Selected workspace tints frame, dividers, and sidebar — clear visual cue for which workspace owns the foreground. ([#30](https://github.com/Stage-11-Agentics/c11mux/pull/30))
- **CMUX-9 M1: Theme engine foundation.** New theme engine with surface adoption (M1a + M1b), groundwork for the M2+ theming roadmap. ([#28](https://github.com/Stage-11-Agentics/c11mux/pull/28))
- **CMUX-15: Auto-spawn default pane grid.** New workspaces open with a default pane grid sized to the monitor class. ([#24](https://github.com/Stage-11-Agentics/c11mux/pull/24); follow-ups for retina, remote, delay, and diagnostics in [#26](https://github.com/Stage-11-Agentics/c11mux/pull/26))
- **CMUX-11: Pane metadata RPCs + persistence.** Per-pane title and metadata persist across restarts; `cmux pane` CLI for set/get; `--title` flag seeds a launching pane. Phases 1–4. ([#22](https://github.com/Stage-11-Agentics/c11mux/pull/22), [#25](https://github.com/Stage-11-Agentics/c11mux/pull/25), [#27](https://github.com/Stage-11-Agentics/c11mux/pull/27))
- **CMUX-3 (Tier 1 persistence Phase 3): persist `statusEntries`.** Sidebar status entries survive restart. ([#23](https://github.com/Stage-11-Agentics/c11mux/pull/23))
- **Tier 1 persistence Phase 2: SurfaceMetadataStore.** ([#13](https://github.com/Stage-11-Agentics/c11mux/pull/13))
- **M10: Pane-scoped close confirmations + `pane.confirm` socket/CLI.** Tab- and workspace-close confirmations render as a card anchored inside the specific panel instead of a window-centered NSAlert; other splits, tabs, and windows remain interactive. Enter / Cmd+D accept, Esc cancels, Tab cycles. Local agents can request panel-anchored confirmations via `cmux pane-confirm` / the `pane.confirm` socket command (exit 0=ok, 2=cancel, 3=dismissed, 1=error). ([#17](https://github.com/Stage-11-Agentics/c11mux/pull/17))
- **M9: TextBox Input port** from the alumican/cmux-tb fork. ([#14](https://github.com/Stage-11-Agentics/c11mux/pull/14))
- **M8: `cmux tree` overhaul.** New flags `--window`, `--workspace <id>`, `--all`, `--layout`, `--no-layout`, `--canvas-cols <N>`. Pane lines carry `size=W%×H%`, `px=W×H`, and `split=…` badges. JSON output gains a `layout` sub-object on each pane (`percent`, `pixels`, `split_path`) and a `content_area` on each workspace. Single-workspace text output renders an ASCII floor plan above the hierarchical tree by default.
- **Pane toolbar:** Markdown + NewTab buttons with hover highlight (Bonsplit fork). ([#16](https://github.com/Stage-11-Agentics/c11mux/pull/16))
- **Radical theme** (bundled).
- **`scripts/prune-tags.sh`** to clean stale `reload.sh --tag` artifacts in DerivedData and `/tmp` (each tag leaves ~3.5 G behind that nothing auto-cleans).

### Changed
- **App menu reordered.** c11mux Settings sits in the top group; Ghostty Settings moves below Services.
- **Theme picker simplified** + dark appearance forced. ([#35](https://github.com/Stage-11-Agentics/c11mux/pull/35))
- **`cmux tree` defaults to the current workspace.** Use `--window` for the pre-M8 behavior (current window, all workspaces) and `--all` for every window.
- **First-launch defaults:** app fills the screen on first launch; default notification sound is Bottle.
- **Sidebar:** keep custom workspace color when selected. ([#19](https://github.com/Stage-11-Agentics/c11mux/pull/19))
- **README** rewritten in the Stage 11 voice; lineage credits Ghostty and Bonsplit.

### Fixed
- **Pane rename dialog:** button copy is now "Set Tab Title"; arrow / tab / return keyboard nav and contrast in confirm cards.
- **`CMUX_TAB_ID` env var** propagation in c11mux.

## [0.62.2] - 2026-03-14

### Added
- Configurable sidebar tint color with separate light/dark mode support via Settings and config file (`sidebar-background`, `sidebar-tint-opacity`) ([#1465](https://github.com/manaflow-ai/cmux/pull/1465))
- Cmd+P all-surfaces search option ([#1382](https://github.com/manaflow-ai/cmux/pull/1382))
- `cmux themes` command with bundled Ghostty themes ([#1334](https://github.com/manaflow-ai/cmux/pull/1334), [#1314](https://github.com/manaflow-ai/cmux/pull/1314))
- Sidebar can now shrink to smaller widths ([#1420](https://github.com/manaflow-ai/cmux/pull/1420))
- Menu bar visibility setting ([#1330](https://github.com/manaflow-ai/cmux/pull/1330))

### Changed
- CLI Sentry events are now tagged with the app release ([#1408](https://github.com/manaflow-ai/cmux/pull/1408))
- Stable socket listener now falls back to a user-scoped path, and repeated startup failures are throttled ([#1351](https://github.com/manaflow-ai/cmux/pull/1351), [#1415](https://github.com/manaflow-ai/cmux/pull/1415))

### Fixed
- Command palette command-mode shortcut, navigation, and omnibar backspace or arrow-key regressions ([#1417](https://github.com/manaflow-ai/cmux/pull/1417), [#1413](https://github.com/manaflow-ai/cmux/pull/1413))
- Stale Claude sidebar status from missing hooks, OSC suppression, and PID cleanup ([#1306](https://github.com/manaflow-ai/cmux/pull/1306))
- Split cwd inheritance when the shell cwd is stale ([#1403](https://github.com/manaflow-ai/cmux/pull/1403))
- Crashes when creating a new workspace and when inserting a workspace into an orphaned window context ([#1391](https://github.com/manaflow-ai/cmux/pull/1391), [#1380](https://github.com/manaflow-ai/cmux/pull/1380))
- Cmd+W close behavior and close-confirmation shell-state regressions ([#1395](https://github.com/manaflow-ai/cmux/pull/1395), [#1386](https://github.com/manaflow-ai/cmux/pull/1386))
- macOS dictation NSTextInputClient conformance and terminal image-paste fallbacks ([#1410](https://github.com/manaflow-ai/cmux/pull/1410), [#1305](https://github.com/manaflow-ai/cmux/pull/1305), [#1361](https://github.com/manaflow-ai/cmux/pull/1361), [#1358](https://github.com/manaflow-ai/cmux/pull/1358))
- VS Code command palette target resolution, Ghostty Pure prompt redraws, and internal drag regressions ([#1389](https://github.com/manaflow-ai/cmux/pull/1389), [#1363](https://github.com/manaflow-ai/cmux/pull/1363), [#1316](https://github.com/manaflow-ai/cmux/pull/1316), [#1379](https://github.com/manaflow-ai/cmux/pull/1379))

## [0.62.1] - 2026-03-13

### Added
- Cmd+T (New tab) shortcut on the welcome screen ([#1258](https://github.com/manaflow-ai/cmux/pull/1258))

### Fixed
- Cmd+backtick window cycling skipping windows
- Titlebar shortcut hint clipping ([#1259](https://github.com/manaflow-ai/cmux/pull/1259))
- Terminal portals desyncing after sidebar changes ([#1253](https://github.com/manaflow-ai/cmux/pull/1253))
- Background terminal focus retries reordering windows
- Pure-style multiline prompt redraws in Ghostty
- Return key not working on Cmd+Ctrl+W close confirmation ([#1279](https://github.com/manaflow-ai/cmux/pull/1279))
- Concurrent remote daemon RPC calls timing out ([#1281](https://github.com/manaflow-ai/cmux/pull/1281))

### Removed
- SSH remote port proxying (reverted, will return in a future release)

## [0.62.0] - 2026-03-12

### Added
- Markdown viewer panel with live file watching ([#883](https://github.com/manaflow-ai/cmux/pull/883))
- Find-in-page (Cmd+F) for browser panels ([#837](https://github.com/manaflow-ai/cmux/issues/837), [#875](https://github.com/manaflow-ai/cmux/pull/875))
- Keyboard copy mode for terminal scrollback with vi-style navigation ([#792](https://github.com/manaflow-ai/cmux/pull/792))
- Custom notification sounds with file picker support ([#839](https://github.com/manaflow-ai/cmux/pull/839), [#869](https://github.com/manaflow-ai/cmux/pull/869))
- Browser camera and microphone permission support ([#760](https://github.com/manaflow-ai/cmux/issues/760), [#913](https://github.com/manaflow-ai/cmux/pull/913))
- Language setting for per-app locale override ([#886](https://github.com/manaflow-ai/cmux/pull/886))
- Japanese localization ([#819](https://github.com/manaflow-ai/cmux/pull/819))
- 16 new languages added to localization ([#895](https://github.com/manaflow-ai/cmux/pull/895))
- Kagi as a search provider option ([#561](https://github.com/manaflow-ai/cmux/pull/561))
- Open Folder command (Cmd+O) ([#656](https://github.com/manaflow-ai/cmux/pull/656))
- Dark mode app icon for macOS Sequoia ([#702](https://github.com/manaflow-ai/cmux/pull/702))
- Close other pane tabs with confirmation ([#475](https://github.com/manaflow-ai/cmux/pull/475))
- Flash Focused Panel command palette action ([#638](https://github.com/manaflow-ai/cmux/pull/638))
- Zoom/maximize focused pane in splits ([#634](https://github.com/manaflow-ai/cmux/pull/634))
- `cmux tree` command for full CLI hierarchy view ([#592](https://github.com/manaflow-ai/cmux/pull/592))
- Install or uninstall the `cmux` CLI from the command palette ([#626](https://github.com/manaflow-ai/cmux/pull/626))
- Clipboard image paste in terminal with Cmd+V ([#562](https://github.com/manaflow-ai/cmux/pull/562), [#853](https://github.com/manaflow-ai/cmux/pull/853))
- Middle-click X11-style selection paste in terminal ([#369](https://github.com/manaflow-ai/cmux/pull/369))
- Honor Ghostty `background-opacity` across all cmux chrome ([#667](https://github.com/manaflow-ai/cmux/pull/667))
- Setting to hide Cmd-hold shortcut hints ([#765](https://github.com/manaflow-ai/cmux/pull/765))
- Focus-follows-mouse on terminal hover ([#519](https://github.com/manaflow-ai/cmux/pull/519))
- Sidebar help menu in the footer ([#958](https://github.com/manaflow-ai/cmux/pull/958))
- External URL bypass rules for the embedded browser ([#768](https://github.com/manaflow-ai/cmux/pull/768))
- Telemetry opt-out setting ([#610](https://github.com/manaflow-ai/cmux/pull/610))
- Browser automation docs page ([#622](https://github.com/manaflow-ai/cmux/pull/622))
- Vim mode indicator badge on terminal panes ([#1092](https://github.com/manaflow-ai/cmux/pull/1092))
- Sidebar workspace color in CLI sidebar_state output ([#1101](https://github.com/manaflow-ai/cmux/pull/1101))
- Prompt before closing window with Cmd+Ctrl+W ([#1219](https://github.com/manaflow-ai/cmux/pull/1219))
- Jump to Latest button in notifications popover ([#1167](https://github.com/manaflow-ai/cmux/pull/1167))
- Khmer localization ([#1198](https://github.com/manaflow-ai/cmux/pull/1198))
- cmux claude-teams launcher ([#1179](https://github.com/manaflow-ai/cmux/pull/1179))

### Changed
- Command palette search is now async and decoupled from typing for reduced lag
- Fuzzy matching improved with single-edit and omitted-character word matches
- Replaced keychain password storage with file-based storage ([#576](https://github.com/manaflow-ai/cmux/pull/576))
- Fullscreen shortcut changed to Cmd+Ctrl+F, and Cmd+Enter also toggles fullscreen ([#530](https://github.com/manaflow-ai/cmux/pull/530))
- Workspace rename shortcut Cmd+Shift+R now uses the command palette flow
- Renamed tab color to workspace color in user-facing strings ([#637](https://github.com/manaflow-ai/cmux/pull/637))
- Feedback recipient changed ([#1007](https://github.com/manaflow-ai/cmux/pull/1007))
- Regenerated app icons from Icon Composer ([#1005](https://github.com/manaflow-ai/cmux/pull/1005))
- Moved update logs into the Debug menu ([#1008](https://github.com/manaflow-ai/cmux/pull/1008))
- Updated Ghostty to v1.3.0 ([#1142](https://github.com/manaflow-ai/cmux/pull/1142))
- Welcome screen colors adapted for light mode ([#1214](https://github.com/manaflow-ai/cmux/pull/1214))
- Notification sound picker width constrained ([#1168](https://github.com/manaflow-ai/cmux/pull/1168))

### Fixed
- Frozen blank launch from session restore race condition ([#399](https://github.com/manaflow-ai/cmux/issues/399), [#565](https://github.com/manaflow-ai/cmux/pull/565))
- Crash on launch from an exclusive access violation in drag-handle hit testing ([#490](https://github.com/manaflow-ai/cmux/issues/490))
- Use-after-free in `ghostty_surface_refresh` after sleep/wake ([#432](https://github.com/manaflow-ai/cmux/issues/432), [#619](https://github.com/manaflow-ai/cmux/pull/619))
- Startup SIGSEGV by pre-warming locale before `SentrySDK.start` ([#927](https://github.com/manaflow-ai/cmux/pull/927))
- IME issues: Shift+Space toggle inserting a space ([#641](https://github.com/manaflow-ai/cmux/issues/641), [#670](https://github.com/manaflow-ai/cmux/pull/670)), Ctrl fast path blocking IME events, browser address bar Japanese IME ([#789](https://github.com/manaflow-ai/cmux/issues/789), [#867](https://github.com/manaflow-ai/cmux/pull/867)), and Cmd shortcuts during IME composition
- CLI socket autodiscovery for tagged sockets ([#832](https://github.com/manaflow-ai/cmux/pull/832))
- Flaky CLI socket listener recovery ([#952](https://github.com/manaflow-ai/cmux/issues/952), [#954](https://github.com/manaflow-ai/cmux/pull/954))
- Side-docked dev tools resize ([#712](https://github.com/manaflow-ai/cmux/pull/712))
- Dvorak Cmd+C colliding with the notifications shortcut ([#762](https://github.com/manaflow-ai/cmux/pull/762))
- Terminal drag hover overlay flicker
- Titlebar controls clipped at the bottom edge ([#1016](https://github.com/manaflow-ai/cmux/pull/1016))
- Sidebar git branch recovery after sleep/wake and agent checkout ([#494](https://github.com/manaflow-ai/cmux/issues/494), [#671](https://github.com/manaflow-ai/cmux/pull/671), [#905](https://github.com/manaflow-ai/cmux/pull/905))
- Browser portal routing, uploads, and click focus regressions ([#908](https://github.com/manaflow-ai/cmux/pull/908), [#961](https://github.com/manaflow-ai/cmux/pull/961))
- Notification unread persistence on workspace focus
- Escape propagation when the command palette is visible ([#847](https://github.com/manaflow-ai/cmux/pull/847))
- Cmd+Shift+Enter pane zoom regression in browser focus ([#826](https://github.com/manaflow-ai/cmux/pull/826))
- Cross-window theme background after jump-to-unread ([#861](https://github.com/manaflow-ai/cmux/pull/861))
- `window.open()` and `target=_blank` not opening in a new tab ([#693](https://github.com/manaflow-ai/cmux/pull/693))
- Terminal wrap width for the overlay scrollbar ([#522](https://github.com/manaflow-ai/cmux/pull/522))
- Orphaned child processes when closing workspace tabs ([#889](https://github.com/manaflow-ai/cmux/pull/889))
- Cmd+F Escape passthrough into terminal ([#918](https://github.com/manaflow-ai/cmux/pull/918))
- Terminal link opens staying in the source workspace ([#912](https://github.com/manaflow-ai/cmux/pull/912))
- Ghost terminal surface rebind after close ([#808](https://github.com/manaflow-ai/cmux/pull/808))
- Cmd+plus zoom handling on non-US keyboard layouts ([#680](https://github.com/manaflow-ai/cmux/pull/680))
- Menubar icon invisible in light mode ([#741](https://github.com/manaflow-ai/cmux/pull/741))
- Various drag-handle crash fixes and reentrancy guards
- Background workspace git metadata refresh after external checkout
- Markdown panel text click focus ([#991](https://github.com/manaflow-ai/cmux/pull/991))
- Browser Cmd+F overlay clipping in portal mode ([#916](https://github.com/manaflow-ai/cmux/pull/916))
- Voice dictation text insertion ([#857](https://github.com/manaflow-ai/cmux/pull/857))
- Browser panel lifecycle after WebContent process termination ([#892](https://github.com/manaflow-ai/cmux/pull/892))
- Typing lag reduction by hiding invisible views from the accessibility tree ([#862](https://github.com/manaflow-ai/cmux/pull/862))
- CJK font fallback preventing decorative font rendering for CJK characters ([#1017](https://github.com/manaflow-ai/cmux/pull/1017))
- Inline VS Code serve-web token exposure via argv ([#1033](https://github.com/manaflow-ai/cmux/pull/1033))
- Browser pane portal anchor sizing ([#1094](https://github.com/manaflow-ai/cmux/pull/1094))
- Pinned workspace notification reordering ([#1116](https://github.com/manaflow-ai/cmux/pull/1116))
- cmux --version memory blowup ([#1121](https://github.com/manaflow-ai/cmux/pull/1121))
- Notification ring dismissal on direct terminal clicks ([#1126](https://github.com/manaflow-ai/cmux/pull/1126))
- Browser portal visibility when terminal tab is active ([#1130](https://github.com/manaflow-ai/cmux/pull/1130))
- Browser panes reloading when switching workspaces ([#1136](https://github.com/manaflow-ai/cmux/pull/1136))
- Sidebar PR badge detection ([#1139](https://github.com/manaflow-ai/cmux/pull/1139))
- Browser address bar disappearing during pane zoom ([#1145](https://github.com/manaflow-ai/cmux/pull/1145))
- Ghost terminal surface focus after split close ([#1148](https://github.com/manaflow-ai/cmux/pull/1148))
- Browser DevTools resize loop and layout stability ([#1170](https://github.com/manaflow-ai/cmux/pull/1170), [#1173](https://github.com/manaflow-ai/cmux/pull/1173), [#1189](https://github.com/manaflow-ai/cmux/pull/1189))
- Typing lag from sidebar re-evaluation and hitTest overhead ([#1204](https://github.com/manaflow-ai/cmux/issues/1204))
- Browser pane stale content after drag splits ([#1215](https://github.com/manaflow-ai/cmux/pull/1215))
- Terminal drop overlay misplacement during drag hover ([#1213](https://github.com/manaflow-ai/cmux/pull/1213))
- Hidden browser slot inspector focus crash ([#1211](https://github.com/manaflow-ai/cmux/pull/1211))
- Browser devtools hide fallback ([#1220](https://github.com/manaflow-ai/cmux/pull/1220))
- Browser portal refresh on geometry churn ([#1224](https://github.com/manaflow-ai/cmux/pull/1224))
- Browser tab switch triggering unnecessary reload ([#1228](https://github.com/manaflow-ai/cmux/pull/1228))
- Devtools side dock guard for attached devtools ([#1230](https://github.com/manaflow-ai/cmux/pull/1230))

### Thanks to 24 contributors!
- [@0xble](https://github.com/0xble)
- [@afxjzs](https://github.com/afxjzs)
- [@AI-per](https://github.com/AI-per)
- [@atani](https://github.com/atani)
- [@atmigtnca](https://github.com/atmigtnca)
- [@austinywang](https://github.com/austinywang)
- [@cheulyop](https://github.com/cheulyop)
- [@ConnorCallison](https://github.com/ConnorCallison)
- [@gonzaloserrano](https://github.com/gonzaloserrano)
- [@harukitosa](https://github.com/harukitosa)
- [@homanp](https://github.com/homanp)
- [@JLeeChan](https://github.com/JLeeChan)
- [@josemasri](https://github.com/josemasri)
- [@lawrencecchen](https://github.com/lawrencecchen)
- [@novarii](https://github.com/novarii)
- [@orkhanrz](https://github.com/orkhanrz)
- [@qianwan](https://github.com/qianwan)
- [@rjwittams](https://github.com/rjwittams)
- [@sminamot](https://github.com/sminamot)
- [@tmcarr](https://github.com/tmcarr)
- [@trydis](https://github.com/trydis)
- [@ukoasis](https://github.com/ukoasis)
- [@y-agatsuma](https://github.com/y-agatsuma)
- [@yasunogithub](https://github.com/yasunogithub)

## [0.61.0] - 2026-02-25

### Added
- Command palette (Cmd+Shift+P) with update actions and all-window switcher results ([#358](https://github.com/manaflow-ai/cmux/pull/358), [#361](https://github.com/manaflow-ai/cmux/pull/361))
- Split actions and shortcut hints in terminal context menus
- Cross-window tab and workspace move UI with improved destination focus behavior
- Sidebar pull request metadata rows and workspace PR open actions
- Workspace color schemes and left-rail workspace indicator settings ([#324](https://github.com/manaflow-ai/cmux/pull/324), [#329](https://github.com/manaflow-ai/cmux/pull/329), [#332](https://github.com/manaflow-ai/cmux/pull/332))
- URL open-wrapper routing into the embedded browser ([#332](https://github.com/manaflow-ai/cmux/pull/332))
- Cmd+Q quit warning with suppression toggle ([#295](https://github.com/manaflow-ai/cmux/pull/295))
- `cmux --version` output now includes commit metadata

### Changed
- Added light mode and unified theme refresh across app surfaces ([#258](https://github.com/manaflow-ai/cmux/pull/258)) — thanks @ijpatricio for the report!
- Browser link middle-click handling now uses native WebKit behavior ([#416](https://github.com/manaflow-ai/cmux/pull/416))
- Settings-window actions now route through a single command-palette/settings flow
- Sentry upgraded with tracing, breadcrumbs, and dSYM upload support ([#366](https://github.com/manaflow-ai/cmux/pull/366))
- Session restore scope clarification: cmux restores layout, working directory, scrollback, and browser history, but does not resume live terminal process state yet

### Fixed
- Startup split hang when pressing Cmd+D then Ctrl+D early after launch ([#364](https://github.com/manaflow-ai/cmux/pull/364))
- Browser focus handoff and click-to-focus regressions in mixed terminal/browser workspaces ([#381](https://github.com/manaflow-ai/cmux/pull/381), [#355](https://github.com/manaflow-ai/cmux/pull/355))
- Caps Lock handling in browser omnibar keyboard paths ([#382](https://github.com/manaflow-ai/cmux/pull/382))
- Embedded browser deeplink URL scheme handling ([#392](https://github.com/manaflow-ai/cmux/pull/392))
- Sidebar resize cap regression ([#393](https://github.com/manaflow-ai/cmux/pull/393))
- Terminal zoom inheritance for new splits, surfaces, and workspaces ([#384](https://github.com/manaflow-ai/cmux/pull/384))
- Terminal find overlay layering across split and portal-hosted layouts
- Titlebar drag and double-click zoom handling on browser-side panes
- Stale browser favicon and window-title updates after navigation

### Thanks to 7 contributors!
- [@austinywang](https://github.com/austinywang)
- [@avisser](https://github.com/avisser)
- [@gnguralnick](https://github.com/gnguralnick)
- [@ijpatricio](https://github.com/ijpatricio)
- [@jperkin](https://github.com/jperkin)
- [@jungcome7](https://github.com/jungcome7)
- [@lawrencecchen](https://github.com/lawrencecchen)

## [0.60.0] - 2026-02-21

### Added
- Tab context menu with rename, close, unread, and workspace actions ([#225](https://github.com/manaflow-ai/cmux/pull/225))
- Cmd+Shift+T reopens closed browser panels ([#253](https://github.com/manaflow-ai/cmux/pull/253))
- Vertical sidebar branch layout setting showing git branch and directory per pane
- JavaScript alert/confirm/prompt dialogs in browser panel ([#237](https://github.com/manaflow-ai/cmux/pull/237))
- File drag-and-drop and file input in browser panel ([#214](https://github.com/manaflow-ai/cmux/pull/214))
- tmux-compatible command set with matrix tests ([#221](https://github.com/manaflow-ai/cmux/pull/221))
- Pane resize divider control via CLI ([#223](https://github.com/manaflow-ai/cmux/pull/223))
- Production read-screen capture APIs ([#219](https://github.com/manaflow-ai/cmux/pull/219))
- Notification rings on terminal panes ([#132](https://github.com/manaflow-ai/cmux/pull/132))
- Claude Code integration enabled by default ([#247](https://github.com/manaflow-ai/cmux/pull/247))
- HTTP host allowlist for embedded browser with save and proceed flow ([#206](https://github.com/manaflow-ai/cmux/pull/206), [#203](https://github.com/manaflow-ai/cmux/pull/203))
- Setting to disable workspace auto-reorder on notification ([#215](https://github.com/manaflow-ai/cmux/issues/205))
- Browser panel mouse back/forward buttons and middle-click close ([#139](https://github.com/manaflow-ai/cmux/pull/139))
- Browser DevTools shortcut wiring and persistence ([#117](https://github.com/manaflow-ai/cmux/pull/117))
- CJK IME input support for Korean, Chinese, and Japanese ([#125](https://github.com/manaflow-ai/cmux/pull/125))
- `--help` flag on CLI subcommands ([#128](https://github.com/manaflow-ai/cmux/pull/128))
- `--command` flag for `new-workspace` CLI command ([#121](https://github.com/manaflow-ai/cmux/pull/121))
- `rename-tab` socket command ([#260](https://github.com/manaflow-ai/cmux/pull/260))
- Remap-aware bonsplit tooltips and browser split shortcuts ([#200](https://github.com/manaflow-ai/cmux/pull/200))

### Fixed
- IME preedit anchor sizing ([#266](https://github.com/manaflow-ai/cmux/pull/266))
- Cmd+Shift+T focus against deferred stale callbacks ([#267](https://github.com/manaflow-ai/cmux/pull/267))
- Unknown Bonsplit tab context actions causing crash ([#264](https://github.com/manaflow-ai/cmux/pull/264))
- Socket CLI commands stealing macOS app focus ([#260](https://github.com/manaflow-ai/cmux/pull/260))
- CLI unix socket lag from main-thread blocking ([#259](https://github.com/manaflow-ai/cmux/pull/259))
- Main-thread notification cascade causing hangs ([#232](https://github.com/manaflow-ai/cmux/pull/232))
- Favicon out-of-sync during back/forward navigation ([#233](https://github.com/manaflow-ai/cmux/pull/233))
- Stale sidebar git branch after closing a split
- Browser download UX and crash path ([#235](https://github.com/manaflow-ai/cmux/pull/235))
- Browser reopen focus across workspace switches ([#257](https://github.com/manaflow-ai/cmux/pull/257))
- Mark Tab as Unread no-op on focused tab ([#249](https://github.com/manaflow-ai/cmux/pull/249))
- Split dividers disappearing in tiny panes ([#250](https://github.com/manaflow-ai/cmux/pull/250))
- Flaky browser download activity accounting ([#246](https://github.com/manaflow-ai/cmux/pull/246))
- Drag overlay routing and terminal overlay regressions ([#218](https://github.com/manaflow-ai/cmux/pull/218))
- Initial bonsplit split animation flicker
- Window top inset on new window creation ([#224](https://github.com/manaflow-ai/cmux/pull/224))
- Cmd+Enter being routed as browser reload ([#213](https://github.com/manaflow-ai/cmux/pull/213))
- Child-exit close for last-terminal workspaces ([#254](https://github.com/manaflow-ai/cmux/pull/254))
- Sidebar resizer hitbox and cursor across portals ([#255](https://github.com/manaflow-ai/cmux/pull/255))
- Workspace-scoped tab action resolution
- IDN host allowlist normalization
- `setup.sh` cache rebuild and stale lock timeout ([#217](https://github.com/manaflow-ai/cmux/pull/217))
- Inconsistent Tab/Workspace terminology in settings and menus ([#187](https://github.com/manaflow-ai/cmux/pull/187))

### Changed
- CLI workspace commands now run off the main thread for better responsiveness ([#270](https://github.com/manaflow-ai/cmux/pull/270))
- Remove border below titlebar ([#242](https://github.com/manaflow-ai/cmux/pull/242))
- Slimmer browser omnibar with button hover/press states ([#271](https://github.com/manaflow-ai/cmux/pull/271))
- Browser under-page background refreshes on theme updates ([#272](https://github.com/manaflow-ai/cmux/pull/272))
- Command shortcut hints scoped to active window ([#226](https://github.com/manaflow-ai/cmux/pull/226))
- Nightly and release assets are now immutable (no accidental overwrite) ([#268](https://github.com/manaflow-ai/cmux/pull/268), [#269](https://github.com/manaflow-ai/cmux/pull/269))

## [0.59.0] - 2026-02-19

### Fixed
- Fix panel resize hitbox being too narrow and stale portal frame after panel resize

## [0.58.0] - 2026-02-19

### Fixed
- Fix split blackout race condition and focus handoff when creating or closing splits

## [0.57.0] - 2026-02-19

### Added
- Terminal panes now show an animated drop overlay when dragging tabs

### Fixed
- Fix blue hover not showing when dragging tabs onto terminal panes
- Fix stale drag overlay blocking clicks after tab drag ends

## [0.56.0] - 2026-02-19

_No user-facing changes._

## [0.55.0] - 2026-02-19

### Changed
- Move port scanning from shell to app-side with batching for faster startup

### Fixed
- Fix visual stretch when closing split panes
- Fix omnibar Cmd+L focus races

## [0.54.0] - 2026-02-18

### Fixed
- Fix browser omnibar Cmd+L causing 100% CPU from infinite focus loop

## [0.53.0] - 2026-02-18

### Changed
- CLI commands are now workspace-relative: commands use `CMUX_WORKSPACE_ID` environment variable so background agents target their own workspace instead of the user's focused workspace
- Remove all index-based CLI APIs in favor of short ID refs (`surface:1`, `pane:2`, `workspace:3`)
- CLI `send` and `send-key` support `--workspace` and `--surface` flags for explicit targeting
- CLI escape sequences (`\n`, `\r`, `\t`) in `send` payloads are now handled correctly
- `--id-format` flag is respected in text output for all list commands

### Fixed
- Fix background agents sending input to the wrong workspace
- Fix `close-surface` rejecting cross-workspace surface refs
- Fix malformed surface/pane/workspace/window handles passing through without error
- Fix `--window` flag being overridden by `CMUX_WORKSPACE_ID` environment variable

## [0.52.0] - 2026-02-18

### Changed
- Faster workspace switching with reduced rendering churn

### Fixed
- Fix Finder file drop not reaching portal-hosted terminals
- Fix unfocused pane dimming not showing for portal-hosted terminals
- Fix terminal hit-testing and visual glitches during workspace teardown

## [0.51.0] - 2026-02-18

### Fixed
- Fix menubar and right-click lag on M1 Macs in release builds
- Fix browser panel opening new tabs on link click

## [0.50.0] - 2026-02-18

### Fixed
- Fix crashes and fatal error when dropping files from Finder
- Fix zsh git branch display not refreshing after changing directories
- Fix menubar and right-click lag on M1 Macs

## [0.49.0] - 2026-02-18

### Fixed
- Fix crash (stack overflow) when clicking after a Finder file drag
- Fix titlebar folder icon briefly enlarging on workspace switch

## [0.48.0] - 2026-02-18

### Fixed
- Fix right-click context menu lag in notarized builds by adding missing hardened runtime entitlements
- Fix claude shim conflicting with `--resume`, `--continue`, and `--session-id` flags

## [0.47.0] - 2026-02-18

### Fixed
- Fix sidebar tab drag-and-drop reordering not working

## [0.46.0] - 2026-02-18

### Fixed
- Fix broken mouse click forwarding in terminal views

## [0.45.0] - 2026-02-18

### Changed
- Rebuild with Xcode 26.2 and macOS 26.2 SDK

## [0.44.0] - 2026-02-18

### Fixed
- Crash caused by infinite recursion when clicking in terminal (FileDropOverlayView mouse event forwarding)

## [0.38.1] - 2026-02-18

### Fixed
- Right-click and menubar lag in production builds (rebuilt with macOS 26.2 SDK)

## [0.38.0] - 2026-02-18

### Added
- Double-clicking the sidebar title-bar area now zooms/maximizes the window

### Fixed
- Browser omnibar `Cmd+L` now reliably refreshes/selects-all and supports immediate typing without stale inline text
- Omnibar inline completion no longer replaces typed prefixes with mismatched suggestion text

## [0.37.0] - 2026-02-17

### Added
- "+" button on the tab bar for quickly creating new terminal or browser tabs

## [0.36.0] - 2026-02-17

### Fixed
- App hang when omnibar safety timeout failed to fire (blocked main thread)
- Tab drag/drop not working when multiple workspaces exist
- Clicking in browser WebView not focusing the browser tab

## [0.35.0] - 2026-02-17

### Fixed
- App hang when clicking browser omnibar (NSTextView tracking loop spinning forever)
- White flash when creating new browser panels
- Tab drag/drop broken when dragging over WebView panes
- Stale drag timeout cancelling new drags of the same tab
- 88% idle CPU from infinite makeFirstResponder loop
- Terminal keys (arrows, Ctrl+N/P) swallowed after opening browser
- Cmd+N swallowed by browser omnibar navigation
- Split focus stolen by re-entrant becomeFirstResponder during reparenting

## [0.34.0] - 2026-02-16

### Fixed
- Browser not loading localhost URLs correctly

## [0.33.0] - 2026-02-16

### Fixed
- Menubar and general UI lag in production builds
- Sidebar tabs getting extra left padding when update pill is visible
- Memory leak when middle-clicking to close tabs

## [0.32.0] - 2026-02-16

### Added
- Sidebar metadata: git branch, listening ports, log entries, progress bars, and status pills

### Fixed
- localhost and 127.0.0.1 URLs not resolving correctly in the browser panel

### Changed
- `browser open` now targets the caller's workspace by default via CMUX_WORKSPACE_ID

## [0.31.0] - 2026-02-15

### Added
- Arrow key navigation in browser omnibar suggestions
- Browser zoom shortcuts (Cmd+/-, Cmd+0 to reset)
- "Install Update and Relaunch" menu item when an update is available

### Changed
- Open browser shortcut remapped from Cmd+Shift+B to Cmd+Shift+L
- Flash focused panel shortcut remapped from Cmd+Shift+L to Cmd+Shift+H
- Update pill now shows only in the sidebar footer

### Fixed
- Omnibar inline completion showing partial domain (e.g. "news." instead of "news.ycombinator.com")

## [0.30.0] - 2026-02-15

### Fixed
- Update pill not appearing when sidebar is visible in Release builds

## [0.29.0] - 2026-02-15

### Added
- Cmd+click on links in the browser opens them in a new tab
- Right-click context menu shows "Open Link in New Tab" instead of "Open in New Window"
- Third-party licenses bundled in app with Licenses button in About window
- Update availability pill now visible in Release builds

### Changed
- Cmd+[/] now triggers browser back/forward when a browser panel is focused (no-op on terminal)
- Reload configuration shortcut changed to Cmd+Shift+,
- Improved browser omnibar suggestions and focus behavior

## [0.28.2] - 2026-02-14

### Fixed
- Sparkle updates from `0.27.0` could fail to detect newer releases because release build numbers were behind the latest published appcast build number
- Release GitHub Action failed on repeat runs when `SUPublicEDKey` / `SUFeedURL` already existed in `Info.plist`

## [0.28.1] - 2026-02-14

### Fixed
- Release build failure caused by debug-only helper symbols referenced in non-debug code paths

## [0.28.0] - 2026-02-14

### Added
- Optional nightly update channel in Settings (`Receive Nightly Builds`)
- Automated nightly build and publish workflow for `main` when new commits are available

### Changed
- Settings and About windows now use the updated transparent titlebar styling and aligned controls
- Repository license changed to GNU AGPLv3

### Fixed
- Terminal panes freezing after repeated split churn
- Finder service directory resolution now normalizes paths consistently

## [0.27.0] - 2026-02-11

### Fixed
- Muted traffic lights and toolbar items on macOS 14 (Sonoma) caused by `clipsToBounds` default change
- Toolbar buttons (sidebar, notifications, new tab) disappearing after toggling sidebar with Cmd+B
- Update check pill not appearing in titlebar on macOS 14 (Sonoma)

## [0.26.0] - 2026-02-11

### Fixed
- Muted traffic lights and toolbar items in focused window caused by background blur in themeFrame
- Sidebar showing two different textures near the titlebar on older macOS versions

## [0.25.0] - 2026-02-11

### Fixed
- Blank terminal on macOS 26 (Tahoe) — two additional code paths were still clearing the window background, bypassing the initial fix
- Blank terminal on macOS 15 caused by background blur view covering terminal content

## [0.24.0] - 2026-02-09

### Changed
- Update bundle identifier to `com.cmuxterm.app` for consistency

## [0.23.0] - 2026-02-09

### Changed
- Rename app to cmux — new app name, socket paths, Homebrew tap, and CLI binary name (bundle ID remains `com.cmuxterm.app` for Sparkle update continuity)
- Sidebar now shows tab status as text instead of colored dots, with instant git HEAD change detection

### Fixed
- CLI `set-status` command not properly quoting values or routing `--tab` flag

## [0.22.0] - 2026-02-09

### Fixed
- Xcode and system environment variables (e.g. DYLD, LANGUAGE) leaking into terminal sessions

## [0.21.0] - 2026-02-09

### Fixed
- Zsh autosuggestions not working with shared history across terminal panes

## [0.17.3] - 2025-02-05

### Fixed
- Auto-update not working (Sparkle EdDSA signing was silently failing due to SUPublicEDKey missing from Info.plist)

## [0.17.1] - 2025-02-05

### Fixed
- Auto-update not working (Sparkle public key was missing from release builds)

## [0.17.0] - 2025-02-05

### Fixed
- Traffic lights (close/minimize/zoom) not showing on macOS 13-15
- Titlebar content overlapping traffic lights and toolbar buttons when sidebar is hidden

## [0.16.0] - 2025-02-04

### Added
- Sidebar blur effect with withinWindow blending for a polished look
- `--panel` flag for `new-split` command to control split pane placement

## [0.15.0] - 2025-01-30

### Fixed
- Typing lag caused by redundant render loop

## [0.14.0] - 2025-01-30

### Added
- Setup script for initializing submodules and building dependencies
- Contributing guide for new contributors

### Fixed
- Terminal focus when scrolling with mouse/trackpad

### Changed
- Reload scripts are more robust with better error handling

## [0.13.0] - 2025-01-29

### Added
- Customizable keyboard shortcuts via Settings

### Fixed
- Find panel focus and search alignment with Ghostty behavior

### Changed
- Sentry environment now distinguishes between production and dev builds

## [0.12.0] - 2025-01-29

### Fixed
- Handle display scale changes when moving between monitors

### Changed
- Fix SwiftPM cache handling for release builds

## [0.11.0] - 2025-01-29

### Added
- Notifications documentation for AI agent integrations

### Changed
- App and tooling updates

## [0.10.0] - 2025-01-29

### Added
- Sentry SDK for crash reporting
- Documentation site with Fumadocs
- Homebrew installation support (`brew install --cask cmux`)
- Auto-update Homebrew cask on release

### Fixed
- High CPU usage from notification system
- Release workflow SwiftPM cache issues

### Changed
- New tabs now insert after current tab and inherit working directory

## [0.9.0] - 2025-01-29

### Changed
- Normalized window controls appearance
- Added confirmation panel when closing windows with active processes

## [0.8.0] - 2025-01-29

### Fixed
- Socket key input handling
- OSC 777 notification sequence support

### Changed
- Customized About window
- Restricted titlebar accessories for cleaner appearance

## [0.7.0] - 2025-01-29

### Fixed
- Environment variable and terminfo packaging issues
- XDG defaults handling

## [0.6.0] - 2025-01-28

### Fixed
- Terminfo packaging for proper terminal compatibility

## [0.5.0] - 2025-01-28

### Added
- Sparkle updater cache handling
- Ghostty fork documentation

## [0.4.0] - 2025-01-28

### Added
- cmux CLI with socket control modes
- NSPopover-based notifications

### Fixed
- Notarization and codesigning for embedded CLI
- Release workflow reliability

### Changed
- Refined titlebar controls and variants
- Clear notifications on window close

## [0.3.0] - 2025-01-28

### Added
- Debug scrollback tab with smooth scroll wheel
- Mock update feed UI tests
- Dev build branding and reload scripts

### Fixed
- Notification focus handling and indicators
- Tab focus for key input
- Update UI error details and pill visibility

### Changed
- Renamed app to cmux
- Improved CI UI test stability

## [0.1.0] - 2025-01-28

### Added
- Sparkle auto-update flow
- Titlebar update UI indicator

## [0.0.x] - 2025-01-28

Initial releases with core terminal functionality:
- GPU-accelerated terminal rendering via Ghostty
- Tab management with native macOS UI
- Split pane support
- Keyboard shortcuts
- Socket API for automation
