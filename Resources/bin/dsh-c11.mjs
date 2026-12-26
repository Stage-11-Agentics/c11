// c11's plugin for DeepSeek Harness (dsh), loaded into one `dsh web` process by Resources/bin/dsh.
//
// `dsh web` is a server: it prints a sign-in address and reads nothing from its terminal. This plugin
//  1. binds one session to the panel: a new one, or the one C11_DSH_SESSION names;
//  2. gives the terminal a line prompt for that session (the console);
//  3. reports the session's turns, waits, model, conversation id and prompt cache counts to c11;
//  4. takes c11's mail doorbell as a queued prompt while the session is idle (nativeMail);
//  5. opens the session's web page in a c11 panel only the operator can use: on `/web`, and once at the
//     start when dsh would have opened its page itself (C11_DSH_OPEN_WEB=1, set by the wrapper).
//
// On another machine (C11_DSH_RELAY=1, set by the wrapper) c11 is reached through its relay, which
// carries (1), (2) and the turns and waits of (3). The session's state then also goes to the terminal
// itself, as OSC 7501, which is how c11 knows that an agent there is at its prompt.
//
// It answers no approval and no question, stores nothing, and writes no dsh setting. While the
// console is up, the sign-in token never reaches the screen: c11 gets it on the standard input of
// `c11 browser open`. So does the handle that lets only this plugin re-point or close the page: the
// agent's own commands come from this terminal too. The one exception is a page c11 will not show at
// the start: its address goes to macOS's `open`, as dsh would have sent it. dsh treats an uncaught
// error anywhere in the process as fatal, so every callback here is guarded: a failure costs a c11
// feature, never dsh.
// It imports nothing from dsh and declares no dsh version, because a mismatch would disable it.
//
// The shapes drawn here are read back by c11 (PromptInputClassifier.swift, WaitingCheckJudge.swift).
// Both sides are tested against tests/fixtures/dsh-console-screens.json.

import { spawn, spawnSync } from 'node:child_process'
import { randomBytes, randomUUID } from 'node:crypto'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { StringDecoder } from 'node:string_decoder'

export const name = 'c11'
export const inject = ['sessionController']

const DISPLAY_NAME = 'DeepSeek Harness'
const PASTE_START = '\x1b[200~'
const PASTE_END = '\x1b[201~'
const APPROVAL_GRACE_MS = 400
const MAIL_CLAIM_MS = 1500 // c11 gives up on a doorbell after 2 s

// ---- text ----

// Terminal columns of one code point. Over-counting is safe (the draft clips a little early);
// under-counting is not, so anything outside the plain scripts counts as wide.
function charWidth(char) {
  const code = char.codePointAt(0)
  if (code < 0x20 || (code >= 0x7f && code < 0xa0)) return 0
  if (code >= 0x300 && code <= 0x36f) return 0
  if (code >= 0x1100 && code <= 0x115f) return 2
  if ((code >= 0x231a && code <= 0x231b) || (code >= 0x23e9 && code <= 0x23f3)) return 2
  if (code >= 0x2600 && code <= 0x27bf) return 2
  if (code >= 0x2b00 && code <= 0x2bff) return 2
  if (code >= 0x2e80) return 2
  return 1
}
const textWidth = text => [...text].reduce((sum, char) => sum + charWidth(char), 0)

// The prompt row for a draft. It never reaches the last column, so the terminal never wraps it.
// A draft that does not fit shows how many characters are hidden, then its tail: `› …24…recv --ack`.
function promptRow(draft, cols) {
  const room = cols - 3
  const chars = [...draft.replace(/\n/g, '⏎').replace(/\t/g, '⇥')]
  const widths = chars.map(charWidth)
  let width = widths.reduce((a, b) => a + b, 0)
  if (width <= room) return '› ' + chars.join('')
  for (let hidden = 1; hidden <= chars.length; hidden++) {
    width -= widths[hidden - 1]
    const mark = `…${hidden}…`
    if (textWidth(mark) + width <= room) return '› ' + mark + chars.slice(hidden).join('')
  }
  return '› …'
}

// Text c11 prints for someone else (a reply, an echo) may not steer the terminal.
const plain = text => String(text ?? '')
  .replace(/\r\n?/g, '\n')
  .replace(/\x1b(?:\[[0-9;?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)?|.)?/g, '')
  .replace(/[\x00-\x08\x0b-\x1f\x7f-\x9f]/g, '')
const oneLine = (text, max) => {
  const chars = [...plain(text).replace(/\s+/g, ' ').trim()]
  return chars.length > max ? chars.slice(0, max - 1).join('') + '…' : chars.join('')
}
const block = (mark, text) => {
  const [first, ...rest] = plain(text).trim().split('\n')
  return [mark + first, ...rest.map(line => line.trim() ? '  ' + line : '')].join('\n') + '\n'
}
const echoBlock = text => {
  const lines = plain(text).trim().split('\n')
  const shown = lines.length > 6 ? [...lines.slice(0, 6), `… ${lines.length - 6} more lines`] : lines
  return '\n' + block('> ', shown.join('\n'))
}
const replyBlock = text => '\n' + block('• ', text)

const messageText = message => (Array.isArray(message?.content) ? message.content : [])
  .filter(part => part?.type === 'text' && typeof part.text === 'string')
  .map(part => part.text).join('\n')

function toolLine(data) {
  let args = {}
  try { args = JSON.parse(data?.arguments ?? '{}') ?? {} } catch { /* shown by name alone */ }
  const detail = [args.command, args.file_path, args.path, args.pattern, args.query, args.url, args.description]
    .find(value => typeof value === 'string' && value.trim())
  const tool = oneLine(data?.name ?? 'tool', 40)
  return oneLine(detail ? `◦ ${tool}: ${detail}` : `◦ ${tool}`, 160) + '\n'
}

export const internals = { promptRow, textWidth, echoBlock, replyBlock, toolLine, plain }

// ---- one process, one state ----
// dsh may stop and start the plugin while the process lives; the session, the draft and the
// one-shot launch values carry over.
const state = (globalThis[Symbol.for('com.stage11.c11.dsh')] ??= {
  launch: null, stdoutWrite: null, stderrWrite: null, sessionId: null, draft: '', pasting: false,
  waiting: [], waits: new Map(), turn: null, signInUrl: null, announced: false, terminalWatched: false,
  web: { handle: randomBytes(32).toString('base64url'), mayBeOpen: false, shown: null, call: null, tail: Promise.resolve() }, hungUp: false, disposed: false,
})

const SESSION_ID = /^session-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i

function readLaunch() {
  if (state.launch) return state.launch
  const env = process.env
  const session = env.C11_DSH_SESSION || null
  const valid = session === null || SESSION_ID.test(session)
  state.launch = {
    session: valid ? session : null, notASession: valid ? null : session, newSession: env.C11_DSH_NEW_SESSION || null, model: env.C11_DSH_MODEL || null, prompt: env.C11_AGENT_PROMPT || null,
    openWeb: env.C11_DSH_OPEN_WEB === '1',
  }
  // Read once, then removed: a dsh the agent starts from its own shell must not inherit them.
  delete env.C11_DSH_SESSION
  delete env.C11_DSH_NEW_SESSION
  delete env.C11_DSH_MODEL
  delete env.C11_DSH_OPEN_WEB
  delete env.C11_AGENT_PROMPT
  return state.launch
}

// ---- reports to c11: in order, bounded, best effort ----
function makeReporter(sessionID) {
  const env = process.env
  const cli = env.C11_AGENT_HOOK_CLI
  const socket = env.C11_SOCKET_PATH || env.CMUX_SOCKET_PATH
  const panel = env.C11_PANEL_ID || env.C11_TAB_ID || env.CMUX_SURFACE_ID
  const workspace = env.C11_WORKSPACE_ID || env.CMUX_WORKSPACE_ID
  const relay = env.C11_DSH_RELAY === '1'
  const on = Boolean(cli && panel && (relay || socket))
  // c11 accepts lifecycle reports from the process that owns the terminal.
  const childEnv = { ...env, C11_AGENT_INTERACTIVE_PID: String(process.pid) }
  if (!relay) childEnv.CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC = '1.5' // the relay keeps its own time
  let tail = Promise.resolve()
  let queued = 0
  const run = (args, stdin) => {
    if (!on || queued >= 200) return
    queued++
    tail = tail.then(() => new Promise(resolve => {
      const child = spawn(cli, relay ? args : ['--socket', socket, ...args], {
        env: childEnv, stdio: [stdin === undefined ? 'ignore' : 'pipe', 'ignore', 'ignore'],
      })
      const done = () => { clearTimeout(timer); resolve() }
      const timer = setTimeout(() => { child.kill(); done() }, relay ? 10000 : 3000)
      timer.unref()
      child.on('error', done)
      child.on('close', done)
      if (stdin !== undefined) { child.stdin.on('error', () => {}); child.stdin.end(stdin) }
    })).catch(() => {}).then(() => { queued-- })
  }
  // Through the relay the event has no session id: c11 knows that panel's agent by its terminal, and
  // an event that names another owner is dropped.
  // The turn's id lets c11 see a turn that began and ended between two of its looks.
  // Not through the relay: there c11 numbers the turns itself, from the terminal's own status, and
  // drops a question that names any other turn.
  const event = (kind, nativeEvent, extra) => JSON.stringify({
    schema_version: 1, event_id: randomUUID(), kind, emitted_at_ms: Date.now(),
    tab_id: panel && workspace ? panel : null, workspace_id: panel && workspace ? workspace : null,
    session_id: relay ? null : sessionID(), agent_kind: 'dsh', source: 'plugin', adapter: 'dsh_plugin',
    native_event: nativeEvent, ...(state.turn && !relay && !kind.startsWith('agent.session') ? { turn_id: state.turn } : {}), ...extra,
  })
  // One call whose answer matters. The sign-in address goes in on stdin, so no argument list has it.
  const call = (args, stdin, started) => new Promise(resolve => {
    if (!on) { resolve({ error: 'c11 is not reachable from this panel' }); return }
    const child = spawn(cli, ['--socket', socket, ...args], {
      env: { ...env, CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC: '12' }, stdio: ['pipe', 'pipe', 'pipe'],
    })
    started(child)
    let out = '', err = ''
    const timer = setTimeout(() => child.kill(), 15000)
    timer.unref()
    child.stdout.on('data', data => { out += data })
    child.stderr.on('data', data => { err += data })
    child.on('error', error => { clearTimeout(timer); resolve({ error: error.message }) })
    child.on('close', code => {
      clearTimeout(timer)
      let reply = null
      try { reply = JSON.parse(out) } catch { /* not an answer */ }
      resolve(code === 0 && reply ? { reply } : { error: err.trim() || 'c11 did not answer' })
    })
    child.stdin.on('error', () => {})
    child.stdin.end(stdin ?? '')
  })
  // For the process's last moment. It waits for c11: a command whose parent is gone is no longer
  // known to come from this panel, and c11 refuses it.
  const leave = (args, stdin) => {
    if (on) spawnSync(cli, ['--socket', socket, ...args], { env: childEnv, input: stdin, stdio: ['pipe', 'ignore', 'ignore'], timeout: 2000 })
  }
  return {
    run, call, leave, event, panel, relay, on,
    journal: (kind, nativeEvent, extra = {}) => run(['agent-event', 'append', '--stdin'], event(kind, nativeEvent, extra)),
    // The relay refuses these three; there the terminal's own status says when a turn ends.
    activity: value => { if (!relay) run(['agent-hook', value]) },
    conversation: args => { if (!relay) run(['conversation', 'push', ...args]) },
    notify: (flag, body) => run(['notify', flag, '--title', DISPLAY_NAME, '--body', body]),
    promptCache: payload => { if (!relay) run(['rpc', 'agent.prompt_cache.report', JSON.stringify({ panel_id: panel, ...payload })]) },
  }
}

// ---- the console: output above, one prompt row below ----
function makeConsole({ onSubmit, onInterrupt, guard }) {
  const { stdin, stdout, stderr } = process
  state.stdoutWrite ??= stdout.write
  state.stderrWrite ??= stderr.write
  const raw = state.stdoutWrite.bind(stdout)
  let queue = '', scheduled = false, closed = false

  // One write per paint. The row is marked as a prompt (OSC 133), which makes c11's terminal clear
  // it before it rewraps the screen on a resize; the next paint puts it back. Autowrap is off while
  // the row is drawn, so a row drawn for the old width is cut instead of wrapped. The cursor never
  // moves up: after a resize nobody can say which row is above, and guessing erases output.
  const paintNow = () => {
    scheduled = false
    if (closed) return
    const lines = queue
    queue = ''
    raw(`\r\x1b[J\x1b]133;C\x07${lines}\x1b]133;P;k=i\x07\x1b[?7l${promptRow(state.draft, stdout.columns || 80)}\x1b[?7h`)
  }
  const paint = () => {
    if (scheduled || closed) return
    scheduled = true
    setImmediate(guard(paintNow))
  }

  const withhold = text => {
    let clean = text.replace(/([?&]token=)[^\s&"'<>]+/g, '$1[withheld]')
    for (const secret of [signInToken(), state.web.handle]) if (secret) clean = clean.replaceAll(secret, '[withheld]')
    return clean
  }
  const say = text => { queue += withhold(text); paint() }

  // One per stream, so half a line on one never joins the other. A line that stays unfinished is
  // shown after a moment, except half an address: it waits until the rest can be recognised.
  const streams = []
  const hook = () => {
    const decoder = new StringDecoder('utf8')
    const stream = { partial: '', timer: null }
    streams.push(stream)
    const flush = guard(() => {
      if (!stream.partial || /https?:\/\/\S*$/.test(stream.partial)) return
      const text = stream.partial + '\n'
      stream.partial = ''
      say(text)
    })
    return function write(chunk, encoding, callback) {
      const done = [encoding, callback].find(value => typeof value === 'function')
      try {
        const all = stream.partial + (typeof chunk === 'string' ? chunk : decoder.write(Buffer.from(chunk)))
        const cut = all.lastIndexOf('\n') + 1
        stream.partial = all.slice(cut)
        clearTimeout(stream.timer)
        if (stream.partial) stream.timer = setTimeout(flush, 150).unref()
        if (cut) say(all.slice(0, cut))
      } catch { /* dropping a log line beats ending dsh */ }
      if (done) process.nextTick(done)
      return true
    }
  }

  // ---- keys ----
  const decoder = new StringDecoder('utf8')
  let carry = '', carryTimer = null, lastInput = 0
  const typed = text => {
    state.draft += text.replace(/\r\n?/g, '\n').replace(/[\x00-\x08\x0b-\x1f\x7f-\x9f]/g, '')
  }
  const key = char => {
    if (char === '\r') {
      const line = state.draft
      state.draft = ''
      if (line.trim()) onSubmit(line)
    } else if (char === '\n' || char === '\t') state.draft += char
    else if (char === '\x7f' || char === '\b') state.draft = [...state.draft].slice(0, -1).join('')
    else if (char === '\x15') state.draft = ''
    else if (char === '\x17') state.draft = state.draft.replace(/\S*\s*$/, '')
    else if (char === '\x03') { if (state.draft) state.draft = ''; else onInterrupt() }
    else if (char >= ' ' && !(char >= '\x7f' && char <= '\x9f')) state.draft += char
  }
  const feed = text => {
    // A paste whose end never came would swallow every key; Ctrl-C after a pause ends it.
    if (state.pasting && text === '\x03' && Date.now() - lastInput > 1000) { state.pasting = false; carry = '' }
    lastInput = Date.now()
    let rest = carry + text
    carry = ''
    if (carryTimer) { clearTimeout(carryTimer); carryTimer = null }
    while (rest) {
      if (state.pasting) {
        const end = rest.indexOf(PASTE_END)
        if (end >= 0) { typed(rest.slice(0, end)); rest = rest.slice(end + PASTE_END.length); state.pasting = false; continue }
        // The end marker, or a CR LF, may be split across two reads.
        let keep = rest.endsWith('\r') ? 1 : 0
        for (let n = 1; n < PASTE_END.length; n++) if (rest.endsWith(PASTE_END.slice(0, n))) keep = n
        typed(rest.slice(0, rest.length - keep))
        carry = rest.slice(rest.length - keep)
        break
      }
      if (rest[0] === '\x1b') {
        if (rest.startsWith(PASTE_START)) { state.pasting = true; rest = rest.slice(PASTE_START.length); continue }
        if (/^\x1b(?:\[[0-9;?]*|O)?$/.test(rest)) {
          // An unfinished sequence waits for its end. A lone Escape is dropped after a moment; the
          // start of a paste is not, or its text would arrive as keys.
          carry = rest
          if (rest.length === 1) carryTimer = setTimeout(guard(() => { carry = '' }), 60).unref()
          break
        }
        rest = rest.slice(/^\x1b(?:\[[0-9;?]*[ -/]*[@-~]|O.|\][^\x07\x1b]*(?:\x07|\x1b\\)?|[^])?/.exec(rest)[0].length)
        continue
      }
      const char = String.fromCodePoint(rest.codePointAt(0))
      rest = rest.slice(char.length)
      key(char)
    }
    paint()
  }
  const onData = guard(data => feed(decoder.write(data)))
  const onResize = guard(paint)
  const restore = () => {
    if (closed) return
    closed = true
    clearTimeout(carryTimer)
    for (const { partial, timer } of streams) {
      clearTimeout(timer)
      if (partial) queue += withhold(partial) + '\n'
    }
    try { raw(`\r\x1b[J\x1b]133;C\x07${queue}\x1b[?2004l\x1b[?7h`) } catch { /* the terminal is gone */ }
    queue = ''
    try { stdin.setRawMode(false) } catch { /* the terminal is gone */ }
    mark(true)
  }

  mark(false)
  stdin.setRawMode(true)
  stdout.write = hook()
  // Taken although the wrapper sends the descriptor to a file: dsh's own errors still reach the
  // screen, and only a child that inherited the descriptor writes to the file.
  stderr.write = hook()
  stdin.on('data', onData)
  stdin.resume()
  stdout.on('resize', onResize)
  process.on('exit', restore)
  raw('\x1b[?2004h')
  paint()
  return {
    say,
    close() {
      restore()
      stdin.off('data', onData)
      stdin.pause()
      stdout.off('resize', onResize)
      process.off('exit', restore)
      stdout.write = state.stdoutWrite
      stderr.write = state.stderrWrite
    },
  }
}

// ---- mail at idle ----
// c11 sends its doorbell line over a stream (mailbox-native.mjs) and the line goes in as a queued
// prompt, so a draft in the console stays as it is. The answer to c11 is yes only once the session has
// claimed that prompt. A prompt it does not claim in time is taken back before c11 hears no, so the
// typed doorbell that follows is the only one. The mail itself never comes this way; the agent reads
// it with `c11 mailbox recv --ack`. When it is unclear what happened the answer is no: a second
// invitation finds an empty inbox, while one too few would leave mail unread.
function nativeMail({ ctx, guard, panel, sessionID, idle, open, prompt, reconnected }) {
  const env = process.env
  const socketPath = env.C11_SOCKET_PATH || env.CMUX_SOCKET_PATH
  let current = null, unsubscribe = null, stopped = false
  const queued = agent => [...agent.inbox.nextTurn, ...agent.inbox.nextStep]
  const withdraw = ({ agent, requestId }) => {
    const message = agent && queued(agent).find(({ source }) => source?.rpcId === requestId)
    if (message) agent.inbox.remove(message.id)
  }
  const deliver = async (text, _attempt, sentAt) => {
    if (current) throw new Error('busy')
    // Counted from c11's own send: dsh may have been too busy to read this until c11 had given up.
    const until = Math.min(Date.now(), Number.isFinite(sentAt) ? sentAt : Infinity) + MAIL_CLAIM_MS
    const mine = current = { agent: null, requestId: randomUUID(), claimed: false, settle: () => {} }
    let timer
    try {
      const agent = await open()
      if (stopped || !idle() || agent.status !== 'idle' || queued(agent).length) throw new Error('busy')
      if (Date.now() >= until) throw new Error('late')
      mine.agent = agent
      const settled = new Promise(resolve => { mine.settle = resolve; timer = setTimeout(resolve, until - Date.now()) })
      const admitted = prompt(mine.requestId, text)
      await Promise.race([settled, admitted.then(() => settled)])
      if (mine.claimed) return
      withdraw(mine)
      // One that dsh admits only now is taken back then.
      admitted.then(guard(() => { if (!mine.claimed) withdraw(mine) }), () => {})
      throw new Error('not claimed')
    } finally {
      clearTimeout(timer)
      if (current === mine) current = null
    }
  }
  ctx.on('agent/inbox/claimed', guard(({ message }) => {
    if (!current || message?.source?.rpcId !== current.requestId) return
    current.claimed = true
    current.settle()
  }), { global: true })
  return {
    // Only for the process c11 can see in this terminal, and only when a prompt can be taken back.
    async start(agent) {
      if (env.C11_DSH_NATIVE_MAIL_DISABLED === '1' || !socketPath || !panel || typeof agent.inbox?.remove !== 'function') return
      if (Number(env.C11_AGENT_INTERACTIVE_PID) !== process.pid) return
      const { subscribeNativeMailbox } = await import('./mailbox-native.mjs').catch(() => ({}))
      if (stopped || unsubscribe || !subscribeNativeMailbox) return
      let connected = false
      unsubscribe = subscribeNativeMailbox({
        onRegistered: () => { if (connected) reconnected(); connected = true },
        socketPath, panelID: panel, agentPID: process.pid, sessionID: sessionID(), route: 'dsh_plugin', canQueue: false, deliver,
      })
    },
    stop() {
      stopped = true
      unsubscribe?.()
      if (current && !current.claimed) { withdraw(current); current.settle() }
    },
  }
}

// Tells the wrapper that this end was orderly; without the mark it prints dsh's error file.
const mark = closed => {
  const file = new URL('./console-closed', import.meta.url)
  try { closed ? fs.writeFileSync(file, '') : fs.rmSync(file, { force: true }) } catch { /* only a hint */ }
}

const signInToken = () => {
  try { return new URL(state.signInUrl).searchParams.get('token') } catch { return null }
}

// ---- the web page in a panel of its own ----
// c11 owns that panel: one per agent panel, closed with it, and no agent can read or drive it.
// Here it is opened on request or once at the start, given each new server's address, and closed when dsh stops.
// Every call carries the handle. While this process lives, c11 refuses these calls to everyone else in
// this terminal. It is told the handle when the plugin starts; the agent's first prompt waits for that,
// for 2 s at most.
const DEFAULT_BROWSER = process.env.C11_OPEN_WRAPPER_SYSTEM_OPEN || '/usr/bin/open'
const SELECTED_SESSION = 'dsh.sessions.current' // where dsh's page keeps the session it shows
function makeWebPanel({ c11, say, guard, launch }) {
  const web = state.web
  web.held ??= new Promise(resolve => { web.take = resolve })
  // A plugin that has stopped asks c11 for nothing more.
  const later = (fn, ms) => setTimeout(() => { if (!state.disposed) fn() }, ms).unref()
  // Hands c11 the handle, page or no page, until c11 has it: while nobody holds this panel's page, a
  // command the agent runs could take it, and this plugin would be refused for as long as dsh lives.
  const hold = guard((attempt = 0) => {
    if (c11.relay || !c11.on) { web.take(); return }
    clearTimeout(web.retry)
    web.tail = web.tail.then(async () => {
      if (state.disposed) return
      const { error } = await c11.call(['--json', 'browser', 'open', '--operator-only', '--hold', '--handle-stdin'], web.handle, () => {})
      if (!error) web.take()
      else web.retry = later(() => hold(attempt + 1), Math.min(60000, 1000 * 2 ** attempt))
    }).catch(() => {})
  })
  // `onlyIfOpen`: this server's address for a panel that is already there; it never opens one.
  const show = guard((onlyIfOpen = false, attempt = 0) => {
    if (c11.relay) { // c11 forwards no port from another machine
      if (!onlyIfOpen) say('c11: this dsh runs on another machine, and its web page can be opened only there\n')
      return
    }
    if (!state.signInUrl || !state.sessionId) {
      if (!onlyIfOpen) say(`c11: ${state.signInUrl ? 'the session is not ready' : 'the web page has no address'} yet; try /web again in a moment\n`)
      return
    }
    web.tail = web.tail.then(async () => {
      if (state.disposed) return
      const url = state.signInUrl
      // The first look that has the address and the session opens the page a typed `dsh web` asks for.
      const atStart = onlyIfOpen && launch.openWeb
      if (atStart) launch.openWeb = onlyIfOpen = false
      if (onlyIfOpen && web.shown === url) return // the operator's page is on this server already
      const { reply, error } = await c11.call([
        '--json', '--id-format', 'uuids', 'browser', 'open', '--operator-only', '--url-stdin', '--handle-stdin',
        '--local-storage', `${SELECTED_SESSION}=${JSON.stringify({ sessionId: state.sessionId })}`,
        ...(onlyIfOpen ? ['--if-open'] : []),
      ], `${url}\n${web.handle}\n`, child => { web.call = child; web.mayBeOpen = true })
      web.call = null
      if (error) {
        // dsh was told not to open its page, so it is opened here, but never in a panel agents can drive.
        if (atStart) {
          spawn(DEFAULT_BROWSER, [url], { stdio: 'ignore' }).on('error', () => {}).unref()
          say(`c11: the web page is open in your default browser, because c11 could not show it: ${oneLine(error, 200)}\n`)
          return
        }
        // c11 may still be starting; a panel left on the old address would only show an error.
        if (onlyIfOpen && attempt < 5) later(() => show(true, attempt + 1), 2000)
        else if (!onlyIfOpen) say(`✗ c11: the web page could not be opened: ${oneLine(error, 200)}\n`)
        return
      }
      web.shown = url
      web.mayBeOpen = reply.opened !== 'none'
      if (!web.mayBeOpen) return
      const where = reply.opened !== 'new' ? 'shows this session'
        : reply.placement_strategy === 'panel_in_area' ? 'is open behind this panel, in the same area' : 'is open beside this panel'
      say(`c11: the web page ${where}, signed in; only the operator can use it\n`)
    }).catch(() => {})
  })
  // An orderly end closes the panel. A crash leaves it, so the resumed server can take it over; and
  // when the terminal itself is gone, c11 has closed it already or is quitting and will restore it.
  if (!web.watched) process.on('exit', () => {
    if (!state.disposed || state.hungUp || !web.mayBeOpen) return
    try {
      web.call?.kill()
      c11.leave(['browser', 'open', '--operator-only', '--close', '--handle-stdin'], web.handle)
    } catch { /* the agent panel's close still takes it */ }
  })
  web.watched = true
  const held = () => Promise.race([web.held, new Promise(resolve => { setTimeout(resolve, 2000).unref() })])
  return { show, hold, held }
}

export function apply(ctx) {
  // Anything thrown while starting leaves dsh as it was.
  try { start(ctx) } catch (error) {
    try { process.stderr.write(`c11: the dsh plugin could not start: ${oneLine(error?.message, 200)}\n`) } catch { /* nothing left to say it on */ }
  }
}

function start(ctx) {
  const launch = readLaunch()
  const controller = ctx.sessionController
  const cleanup = []
  let stopped = false
  let screen = null
  let failures = 0
  const say = text => screen?.say(text)
  const guard = fn => function (...args) {
    try {
      const result = fn.apply(this, args)
      if (typeof result?.catch === 'function') result.catch(report)
      return result
    } catch (error) { report(error) }
  }
  const report = error => {
    if (++failures <= 3) try { say(`c11: ${oneLine(error?.message ?? error, 200)}\n`) } catch { /* no screen */ }
  }
  state.disposed = false
  ctx.effect(() => () => {
    stopped = state.disposed = true
    for (const undo of cleanup.reverse()) try { undo() } catch { /* keep undoing */ }
  }, 'c11')

  const c11 = makeReporter(() => state.sessionId)
  const web = makeWebPanel({ c11, say, guard, launch })
  web.hold()
  let running = false, lastInterrupt = 0, cancelledAt = 0
  let model = null, pushed = false, interrupted = false
  const ownRequests = new Set()

  // ---- a closed panel hangs up; dsh stops only on SIGTERM and SIGINT, and a second one forces it ----
  // c11 hangs up more than once, and writing to the closed terminal fails later. Both would cut
  // dsh's own shutdown short, so these stay for the life of the process, plugin or not.
  if (!state.terminalWatched) {
    state.terminalWatched = true
    let forwarded = false
    process.on('SIGHUP', () => {
      if (forwarded) return
      forwarded = state.hungUp = true
      process.kill(process.pid, 'SIGTERM')
    })
    for (const stream of [process.stdin, process.stdout]) stream.on('error', () => {})
    // Without a listener this signal opens Node's debugger to every program on this machine, and with it
    // the sign-in token and the page's handle.
    if (!process.listenerCount('SIGUSR1')) process.on('SIGUSR1', () => {})
  }

  // ---- submitting ----
  const prompt = async (requestId, text) => controller.prompt({
    requestId, sessionId: state.sessionId, mode: 'queue', content: [{ type: 'text', text }],
  }, new AbortController().signal)
  const submit = async text => {
    const requestId = randomUUID()
    ownRequests.add(requestId)
    try {
      await prompt(requestId, text)
    } catch (error) {
      ownRequests.delete(requestId)
      say(`✗ dsh: ${oneLine(error?.message, 300)}\n`)
    }
  }
  // Everything goes through one queue, so what was typed before the session was ready keeps its order.
  let ready = false, sending = false, bindFailed = false
  const pump = async () => {
    if (!ready || sending) return
    sending = true
    try { while (state.waiting.length && !stopped) await submit(state.waiting.shift()) } finally { sending = false }
  }
  const cancel = () => {
    if (!running || !state.sessionId) { say('c11: no turn is running\n'); return }
    cancelledAt ||= Date.now()
    controller.cancel({ sessionId: state.sessionId })
  }
  const commands = {
    '/cancel': cancel,
    '/web': () => web.show(),
    // The address alone. The sign-in token is a key to every session on this server, and a line in
    // a terminal is read by any agent that looks.
    '/url': () => say(state.signInUrl
      ? `c11: ${new URL('/', state.signInUrl).href} needs a sign-in; ${c11.relay ? 'it is on this machine only, and c11 cannot open it from yours' : '/web opens it signed in'}\n`
      : 'c11: the web page has no address yet\n'),
  }
  const onSubmit = guard(text => {
    const command = commands[text.trim()]
    if (command) { command(); return }
    say(echoBlock(text))
    state.waiting.push(text)
    if (bindFailed) { bindFailed = false; return begin() }
    return pump()
  })
  const onInterrupt = guard(() => {
    // A turn that ignores the cancel must not keep dsh from being stopped.
    if (running && !(cancelledAt && Date.now() - cancelledAt > 2000)) { cancel(); return }
    if (Date.now() - lastInterrupt < 2000) { process.kill(process.pid, 'SIGTERM'); return }
    lastInterrupt = Date.now()
    say('c11: press Ctrl-C again to stop dsh\n')
  })

  // A profile whose own terminal UI already reads the keyboard keeps it.
  const free = process.stdin.isTTY && process.stdout.isTTY && !process.stdin.isRaw
    && process.stdin.listenerCount('data') === 0 && process.stdin.listenerCount('readable') === 0
  const drawn = free && process.env.C11_DSH_CONSOLE_DISABLED !== '1'
  // `c11 send` types into a dsh whose prompt it cannot see only when it knows there is none.
  c11.run(['set-metadata', '--panel', c11.panel, '--key', 'dsh_console', '--value', drawn ? 'on' : 'off', '--type', 'string'])
  if (drawn) {
    screen = makeConsole({ onSubmit, onInterrupt, guard })
    cleanup.push(() => screen.close())
  }

  // ---- the web page's address ----
  ctx.inject(['webServer', 'webApp'], guard(inner => {
    const ask = guard(() => {
      if (stopped) return
      const entries = []
      inner.emit(inner.webServer, 'webserver/entry-url', inner.webApp.getAdvertisedUrl(), entries)
      state.signInUrl = (entries.find(entry => entry.open) ?? entries[0])?.url ?? state.signInUrl
      web.show(true)
      if (state.announced) return
      state.announced = true
      say(c11.relay
        ? `c11: this terminal is the prompt for one dsh session. Its web page is on port ${inner.webServer.port} of this machine only; c11 cannot open it from yours.\n`
        : `c11: this terminal is the prompt for one dsh session. Its web page is on port ${inner.webServer.port}; /web opens it.\n`)
    })
    // The list of addresses is empty until dsh has finished loading.
    Promise.resolve(inner.get('loader')?.await()).then(ask, () => {})
  }))

  // ---- the c11 note, as a prompt section: dsh has no flag that carries text ----
  let note = ''
  try { note = fs.readFileSync(new URL('./note.txt', import.meta.url), 'utf8').trim() } catch { /* no note */ }
  if (note) ctx.inject(['systemPrompt'], guard(inner => {
    inner.systemPrompt.section({ name: 'c11:note', order: 10150, text: note, interpolate: false })
  }))

  // ---- what the bound session does ----
  const setModel = (provider, id) => {
    if (typeof provider !== 'string' || typeof id !== 'string' || !provider || !id) return
    const next = `${provider}/${id}`
    if (next === model) return
    model = next
    // The chip's label, because c11's `model` key takes no `/` and no `.`. It holds 16 characters.
    const label = id.length > 16 ? id.replace(/^deepseek-/, '') : id
    c11.run(['set-metadata', '--panel', c11.panel, '--key', 'model_label', '--value', label.slice(0, 16), '--type', 'string'])
  }

  // The session's folder exists only once dsh has stored its first event.
  const sessionDirectory = session => {
    try {
      const found = path.dirname(ctx.get('sessionPersistence').locate(session.header).path)
      if (fs.statSync(found).isDirectory()) return found
    } catch { /* look for it instead */ }
    const root = path.join(process.env.DSH_HOME || path.join(os.homedir(), '.dsh'), 'sessions')
    try {
      for (const project of fs.readdirSync(root)) {
        const candidate = path.join(root, project, state.sessionId)
        if (fs.existsSync(candidate)) return candidate
      }
    } catch { /* not stored yet */ }
    return null
  }
  const pushConversation = (session, attempt = 0) => {
    if (stopped || (pushed && attempt === 0)) return
    pushed = true
    const directory = sessionDirectory(session)
    if (!directory) {
      if (attempt < 40) setTimeout(guard(() => pushConversation(session, attempt + 1)), 250).unref()
      else pushed = false
      return
    }
    c11.conversation(['--kind', 'dsh', '--id', state.sessionId, '--source', 'hook', '--state', 'alive',
      '--cwd', session.header?.cwd ?? process.cwd(), '--payload', JSON.stringify({ session_directory_path: directory })])
    // From here c11 can resume the session, so the wrapper keeps this server's folder.
    const own = process.env.C11_DSH_STORAGE_ROOT
    if (own && path.basename(own) === state.sessionId) fs.writeFileSync(path.join(own, '.c11-session'), directory)
  }

  // The terminal's own word for the session's state (OSC 7501), for a panel on another machine.
  let told = null
  const tell = word => {
    if (!c11.relay || word === told) return
    told = word
    const { stdout } = process
    ;(state.stdoutWrite ?? stdout.write).call(stdout, `\x1b]7501;state=${word}:app=dsh\x1b\\`)
  }

  const waits = state.waits
  const answerThere = `Answer it on the web page (${c11.relay ? 'on this machine only' : '/web'}).`
  const waitFor = (id, kind, line, body) => {
    waits.set(id, kind)
    say(line)
    tell('blocked')
    ask(id, kind)
    c11.notify('--needs-you', body)
  }
  const ask = (id, kind) => c11.journal(`agent.${kind}.requested`, kind === 'approval' ? 'permission.asked' : 'question.asked', { request_id: id })
  const settle = (id, resolution) => {
    const kind = waits.get(id)
    if (!kind) return
    waits.delete(id)
    c11.journal('agent.attention.resolved', kind === 'approval' ? 'permission.replied' : 'question.replied', { request_id: id, resolution })
    // c11 follows one request at a time; another that is still open must not look answered.
    const open = [...waits].at(-1)
    if (open) ask(...open)
    else if (running) tell('working')
  }
  // Nothing can wait in a turn that is over. The newest is the one c11 follows.
  const settleAll = () => {
    const newest = [...waits.keys()].at(-1)
    for (const id of [...waits.keys()]) if (id !== newest) waits.delete(id)
    if (newest) settle(newest, 'cancelled')
  }

  const events = {
    'turn/start': () => { interrupted = false; state.turn = randomUUID(); c11.journal('agent.turn.started', 'turn.started') },
    'turn/end': data => {
      const reason = data?.reason ?? {}
      settleAll()
      if (reason.kind === 'aborted' || reason.kind === 'interrupted') {
        interrupted = true
        say('■ Conversation interrupted\n')
        c11.journal('agent.turn.interrupted', 'turn.interrupted')
      } else if (reason.kind === 'error') {
        say(`✗ dsh: ${oneLine(reason.error?.message ?? 'the turn failed', 300)}\n`)
        c11.journal('agent.error.reported', 'session.error', { reason_code: 'session_failure' })
      } else c11.journal('agent.turn.completed', 'turn.completed')
    },
    'user/message': data => {
      const source = data?.source ?? {}
      if (source.kind !== 'user' || ownRequests.delete(source.rpcId)) return
      const text = messageText(data) // sent from the web page
      if (text.trim()) say(echoBlock(text))
    },
    'assistant/message': data => {
      const text = messageText(data?.message)
      if (text.trim()) say(replyBlock(text))
      const usage = data?.usage
      const source = data?.message?.source ?? {}
      if (!usage) return
      const count = value => (Number.isFinite(value) && value >= 0 ? Math.round(value) : 0)
      const request = {
        at_ms: Date.now(), input_tokens: count(usage.inputTokens),
        cache_read_tokens: count(usage.cacheReadTokens), cache_write_tokens: count(usage.cacheWriteTokens),
      }
      if (typeof source.provider === 'string') request.provider = source.provider.slice(0, 128)
      if (typeof source.model === 'string') request.model = source.model.slice(0, 128)
      c11.promptCache({ request })
    },
    'compaction/end': data => data?.error ? undefined : c11.promptCache({ reset: { reason: 'compaction', at_ms: Date.now() } }),
    'tool/call': data => say(toolLine(data)),
    'model/selection': data => setModel(data?.provider, data?.model),
    'request/context': data => setModel(data?.provider, data?.model),
    'approval/asked': data => {
      // dsh records an ask even when its policy answers at once.
      const timer = setTimeout(guard(() => {
        asks.delete(data.id)
        waitFor(data.id, 'approval', `? dsh is waiting for an approval: ${oneLine(data.toolName, 60)}. ${answerThere}\n`, 'Approval needed')
      }), APPROVAL_GRACE_MS)
      timer.unref()
      asks.set(data.id, timer)
    },
    'approval/decided': data => {
      clearTimeout(asks.get(data.id))
      asks.delete(data.id)
      settle(data.id, data.outcome === 'allowed-once' ? 'resumed' : 'unknown')
    },
  }
  const asks = new Map()
  cleanup.push(() => { for (const timer of asks.values()) clearTimeout(timer) })

  // `global`: this plugin sits at the root, and a session's events are otherwise scoped to it.
  ctx.on('session/event', guard((session, event) => {
    if (session?.id !== state.sessionId) return
    if (!pushed) pushConversation(session)
    events[event.type]?.(event.data)
  }), { global: true })

  let toldOther = false
  ctx.on('agent/status', guard(({ agent, status }) => {
    if (agent?.id !== state.sessionId) {
      if (status === 'running' && ready && !toldOther && !agent?.session?.header?.origin) {
        toldOther = true
        say('c11: another session on this server is working; this panel follows only its own\n')
      }
      return
    }
    const now = status === 'running'
    if (now === running) return
    running = now
    cancelledAt = 0
    c11.activity(running ? 'working' : 'idle')
    tell(running ? 'working' : interrupted ? 'idle' : 'done')
    if (!running && !interrupted) c11.notify('--turn-end', 'Waiting for input')
  }), { global: true })

  // Observes a question and hands it on untouched; the answer comes from the web page.
  ctx.on('user-questions/request', function (request, next) {
    const id = `question-${randomUUID()}`
    let mine = false
    guard(() => {
      mine = request?.agent?.id === state.sessionId
      if (mine) waitFor(id, 'question', `? dsh is waiting for an answer: ${oneLine(request.questions?.[0]?.question, 120)} ${answerThere}\n`, 'Question waiting')
    })()
    const answer = next()
    if (mine) Promise.resolve(answer).then(guard(() => settle(id, 'resumed')), guard(() => settle(id, 'unknown')))
    return answer
  }, { global: true, prepend: true })

  const mail = nativeMail({
    reconnected: () => web.hold(), // a c11 that started again may have lost it
    ctx, guard, panel: c11.panel, sessionID: () => state.sessionId, open: () => reopen(state.sessionId), prompt,
    idle: () => ready && !running && !sending && !state.waiting.length && !waits.size && !stopped,
  })
  cleanup.push(() => mail.stop())

  // ---- bind ----
  const reopen = async id => {
    const result = await controller.resolveAgent(id)
    if (result?.error) throw result.error
    return result.agent
  }
  const bind = async () => {
    if (launch.notASession) say(`✗ dsh: ${oneLine(launch.notASession, 80)} is not a session id; starting a new session\n`)
    launch.notASession = null
    const wanted = state.sessionId ?? launch.session
    let agent = null
    if (wanted) {
      try {
        agent = await reopen(wanted)
        if (!state.sessionId) say(`c11: resumed session ${wanted}\n`)
      } catch (error) {
        // The stored id stays with c11 until this new session has something in it.
        say(`✗ dsh: session ${oneLine(wanted, 80)} could not be reopened: ${oneLine(error?.message, 200)}\n`)
      }
    }
    const resumed = agent !== null
    // This server's folder is named by the session: by the id the wrapper picked, or by the one that
    // could not be reopened. dsh takes a named id unless a session with content already has it.
    const named = launch.newSession ?? wanted
    const chosen = named ? { sessionId: named } : {}
    if (!agent) {
      const cwd = process.cwd()
      const created = await controller.create({ cwd, ...chosen }).catch(error => {
        if (!named) throw error
        return controller.create({ cwd })
      })
      agent = await reopen(created.sessionId)
    }
    if (stopped) return
    if (launch.model && !resumed) {
      // On the session's agent, not the controller: the controller would also save it as the
      // operator's default model.
      const slash = launch.model.indexOf('/')
      const choice = { provider: launch.model.slice(0, slash), model: launch.model.slice(slash + 1) }
      try {
        if (slash < 1) throw new Error('use provider/model')
        await ctx.get('llm')?.resolveCallConfig(choice)
        agent.model.select(choice)
      } catch (error) {
        say(`✗ dsh: model ${oneLine(launch.model, 80)} is not available (${oneLine(error?.message, 160)}); using the default\n`)
      }
    }
    launch.session = launch.model = null
    state.sessionId = agent.id
    running = agent.status === 'running'
    c11.journal('agent.session.started', 'session.created')
    // The wrapper sends this, with the time filled in, once the process is gone however it ended.
    fs.writeFileSync(new URL('./ended.json', import.meta.url), c11.event('agent.session.ended', 'session.ended', { emitted_at_ms: 0 }))
    const current = agent.model?.current?.()
    if (current) setModel(current.provider, current.model)
    if (resumed) pushConversation(agent.session)
    web.show(true)
    await web.held()
    if (stopped) return
    ready = true
    c11.activity(running ? 'working' : 'idle')
    tell(running ? 'working' : 'idle')
    if (!c11.relay) guard(() => mail.start(agent))()
    if (launch.prompt) {
      say(echoBlock(launch.prompt))
      state.waiting.unshift(launch.prompt)
      launch.prompt = null
    }
    await pump()
  }
  const begin = () => bind().catch(error => {
    state.waiting.length = 0
    bindFailed = true
    say(`✗ dsh: no session: ${oneLine(error?.message, 300)}. Nothing was sent; the next line tries again.\n`)
  })
  begin()
}
