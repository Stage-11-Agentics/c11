// Resources/bin/dsh-c11.mjs driven through a stand-in for dsh, a small terminal and a fake c11 CLI.
// No dsh, no network, no model. Run: node tests/test_dsh_plugin.mjs [<share>/<shares> | <title>]
import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import fs from 'node:fs'
import net from 'node:net'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)))
const fixtures = JSON.parse(fs.readFileSync(path.join(root, 'tests/fixtures/dsh-console-screens.json'), 'utf8'))
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'c11-dsh-plugin-'))
const tidy = () => fs.rmSync(temp, { recursive: true, force: true })
process.on('exit', tidy)
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))
const until = async (what, test) => {
  for (let i = 0; i < 300; i++) { if (test()) return; await sleep(10) }
  assert.fail(`timed out: ${what}`)
}

// The plugin runs from a private copy, as the wrapper makes one.
const plugin = path.join(temp, 'dsh-c11.mjs')
fs.copyFileSync(path.join(root, 'Resources/bin/dsh-c11.mjs'), plugin)
fs.copyFileSync(path.join(root, 'Resources/bin/mailbox-native.mjs'), path.join(temp, 'mailbox-native.mjs'))
fs.writeFileSync(path.join(temp, 'note.txt'), 'c11 9.9.9. Run c11 guide first.')

// Records each call as one JSON line: argv, stdin, and the interactive PID it was given.
const cli = path.join(temp, 'c11')
fs.writeFileSync(cli, `#!/usr/bin/env node
const args = process.argv.slice(2)
let stdin = ''
if (['--stdin', '--url-stdin', '--handle-stdin'].some(flag => args.includes(flag))) stdin = require('node:fs').readFileSync(0, 'utf8')
require('node:fs').appendFileSync(process.env.FAKE_C11_LOG, JSON.stringify({ args: args[0] === '--socket' ? args.slice(2) : args, parent: process.ppid, stdin, pid: process.env.C11_AGENT_INTERACTIVE_PID }) + '\\n')
if (args.includes('browser') && !args.includes('--close')) {
  // Answers as c11 does: a panel opens once, and --if-open never opens one.
  const fs = require('node:fs'), open = process.env.FAKE_C11_LOG + '.open'
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, Number(process.env.FAKE_C11_SLOW_MS || 0))
  if (process.env.FAKE_C11_REFUSES || fs.existsSync(process.env.FAKE_C11_LOG + '.refuse')) { console.error('Error: ' + process.env.FAKE_C11_REFUSES); process.exit(1) }
  if (args.includes('--hold')) { console.log(JSON.stringify({ opened: 'none' })); process.exit(0) }
  const had = fs.existsSync(open)
  if (!had && !args.includes('--if-open')) fs.writeFileSync(open, '')
  console.log(JSON.stringify(had ? { opened: 'existing', panel_id: 'WEB' } : args.includes('--if-open') ? { opened: 'none' } : { opened: 'new', panel_id: 'WEB', placement_strategy: process.env.FAKE_C11_PLACEMENT }))
}
`, { mode: 0o755 })

// Enough of a terminal to say what is on screen: printing, wrapping, CR, LF, erase below, autowrap.
class Terminal {
  constructor(cols) { this.cols = cols; this.rows = ['']; this.x = 0; this.y = 0; this.wrap = true; this.bytes = '' }
  write(text) {
    this.bytes += text
    for (let i = 0; i < text.length;) {
      const esc = /^\x1b(?:\[([0-9;?]*)([A-Za-z])|\][^\x07]*\x07)/.exec(text.slice(i))
      if (esc) {
        i += esc[0].length
        if (esc[2] === 'J') { this.rows.length = this.y + 1; this.rows[this.y] = this.rows[this.y].slice(0, this.x) }
        else if (esc[1] === '?7') this.wrap = esc[2] === 'h'
        else if (esc[2] && !esc[1].startsWith('?')) assert.fail(`the console moved the cursor: ${JSON.stringify(esc[0])}`)
        continue
      }
      const char = String.fromCodePoint(text.codePointAt(i))
      i += char.length
      if (char === '\r') this.x = 0
      else if (char === '\n') { this.y++; this.x = 0; this.rows[this.y] ??= '' }
      else {
        if (this.x >= this.cols) {
          if (!this.wrap) continue
          this.y++; this.x = 0; this.rows[this.y] ??= ''
        }
        this.rows[this.y] = this.rows[this.y].padEnd(this.x).slice(0, this.x) + char
        this.x++
      }
    }
    return true
  }
  get last() { return this.rows.at(-1) }
  get text() { return this.rows.join('\n') }
}

let runs = 0
async function boot({ cols = 80, env = {}, controller = {}, terminal = true, before = () => {} } = {}) {
  const log = path.join(temp, `calls-${++runs}.log`)
  for (const key of ['C11_DSH_SESSION', 'C11_DSH_NEW_SESSION', 'C11_DSH_MODEL', 'C11_AGENT_PROMPT', 'C11_DSH_CONSOLE_DISABLED', 'FAKE_C11_REFUSES', 'C11_DSH_RELAY', 'C11_DSH_NATIVE_MAIL_DISABLED', 'FAKE_C11_PLACEMENT', 'FAKE_C11_SLOW_MS']) delete process.env[key]
  Object.assign(process.env, {
    C11_AGENT_HOOK_CLI: cli, C11_SOCKET_PATH: '/fake.sock', FAKE_C11_LOG: log, C11_AGENT_INTERACTIVE_PID: '1',
    C11_PANEL_ID: 'PANEL', C11_TAB_ID: 'PANEL', C11_WORKSPACE_ID: 'WORKSPACE', DSH_HOME: path.join(temp, `home-${runs}`), ...env,
  })
  const term = new Terminal(cols)
  const stdin = Object.assign(new EventEmitter(), {
    isTTY: terminal, isRaw: false, setRawMode(on) { this.isRaw = on }, resume() {}, pause() {},
  })
  before(stdin)
  const stdout = Object.assign(new EventEmitter(), { isTTY: terminal, columns: cols, write: text => term.write(text) })
  const stderr = { isTTY: false, write: text => { stray.push(text); return true } }
  const stray = []
  for (const [key, value] of Object.entries({ stdin, stdout, stderr })) Object.defineProperty(process, key, { value, configurable: true })
  process.removeAllListeners('SIGHUP')
  // Each boot stands for a process of its own; the file's own exit handler stays.
  for (const listener of process.listeners('exit')) if (listener !== tidy) process.off('exit', listener)
  const listeners = {}
  const fire = (event, ...args) => (listeners[event] ?? []).map(({ fn }) => fn(...args))
  const calls = { create: [], resolve: [], prompt: [], cancel: [], select: [], sections: [] }
  const agents = {}
  const agentFor = id => (agents[id] ??= {
    id, status: 'idle', session: { id, header: { id, cwd: '/work' } },
    model: { current: () => ({ provider: 'mock', model: 'default' }), select: choice => calls.select.push(choice) },
  })
  let dispose = () => {}
  const services = {
    webServer: { port: 5151 },
    webApp: { getAdvertisedUrl: () => 'http://127.0.0.1:5151/' },
    loader: { await: async () => {} },
    llm: { resolveCallConfig: async choice => { if (choice.model === 'missing') throw new Error('unknown model') } },
    systemPrompt: { section: section => calls.sections.push(section) },
    sessionPersistence: { locate: ({ id }) => ({ path: path.join(temp, 'sessions', id, 'log.jsonl.zstd') }) },
  }
  const ctx = {
    ...services,
    on: (event, fn, options) => { (listeners[event] ??= []).push({ fn, options }) },
    emit: (_scope, event, ...args) => fire(event, ...args),
    get: key => services[key],
    inject: (_names, fn) => fn(ctx),
    effect: fn => { dispose = fn() },
    sessionController: {
      create: async request => { calls.create.push(request); return { sessionId: request.sessionId ?? 'session-new' } },
      resolveAgent: async id => { calls.resolve.push(id); return { agent: agentFor(id) } },
      prompt: async request => { calls.prompt.push(request); return { accepted: true } },
      cancel: request => { calls.cancel.push(request); return { accepted: true } },
      selectModel: () => assert.fail('selectModel also saves the operator\'s default model'),
      ...controller,
    },
  }
  const token = 'SECRETsecretSECRETsecretSECRETsecretSECRET1'
  const url = `http://127.0.0.1:5151/?token=${token}`
  listeners['webserver/entry-url'] = [{ fn: (_base, entries) => entries.push({ label: 'dsh web', url, open: true }) }]
  delete globalThis[Symbol.for('com.stage11.c11.dsh')]
  const module = await import(`${plugin}?run=${runs}`)
  const writers = [stdout.write, stderr.write]
  module.apply(ctx)
  const session = { id: 'session-new', header: { id: 'session-new', cwd: '/work' } }
  return {
    log, term, stdin, stdout, stderr, stray, calls, fire, listeners, url, token, writers, agentFor, session,
    internals: module.internals,
    type: text => stdin.emit('data', Buffer.from(text)),
    event: (type, data, from = session) => fire('session/event', from, { type, data }),
    status: (status, id = 'session-new') => fire('agent/status', { agent: agentFor(id), status }),
    reports: () => (fs.existsSync(log) ? fs.readFileSync(log, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse) : [])
      .filter(({ args }) => !args.includes('browser')),
    web: () => (fs.existsSync(log) ? fs.readFileSync(log, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse) : [])
      .filter(({ args }) => args.includes('browser') && !args.includes('--hold')),
    holds: () => (fs.existsSync(log) ? fs.readFileSync(log, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse) : [])
      .filter(({ args }) => args.includes('--hold')),
    exit: () => { for (const listener of process.listeners('exit')) if (listener !== tidy) listener(0) },
    kinds: () => (fs.existsSync(log) ? fs.readFileSync(log, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse) : [])
      .filter(({ args }) => !args.includes('browser')).map(({ args, stdin }) => (stdin ? JSON.parse(stdin).native_event : args.slice(0, 2).join(' '))),
    stop: () => dispose(),
    // dsh stops and starts a plugin when its patch file changes.
    start: async () => { for (const event of Object.keys(listeners)) if (event !== 'webserver/entry-url') delete listeners[event]; module.apply(ctx); await sleep(20) },
  }
}
// c11's end of the mail stream, and a dsh whose session keeps a real queue. `claim` is the session
// taking its next prompt, as dsh does at the start of a turn.
const DOORBELL = 'c11 mail waiting: run c11 mailbox recv --ack'
async function mailbox({ env = {}, prompt } = {}) {
  const socketPath = path.join(temp, `m${runs}.sock`)
  const frames = [], subscribed = [], peers = []
  const server = net.createServer(peer => {
    peers.push(peer)
    peer.on('error', () => {})
    let text = ''
    peer.on('data', chunk => {
      text += chunk
      for (let end; (end = text.indexOf('\n')) >= 0; text = text.slice(end + 1)) {
        const frame = JSON.parse(text.slice(0, end))
        if (frame.method) { subscribed.push(frame.params); peer.write(JSON.stringify({ id: frame.id, ok: true, result: { subscription_id: 'S' } }) + '\n') } else frames.push(frame)
      }
    })
  })
  await new Promise(resolve => server.listen(socketPath, resolve))
  const queue = [], asked = [], opening = { ms: 0 }
  const inbox = {
    nextStep: [], get nextTurn() { return [...queue] },
    remove(id) { const at = queue.findIndex(message => message.id === id); if (at >= 0) queue.splice(at, 1); return at >= 0 },
  }
  const admit = request => { asked.push(request); queue.push({ id: `m-${request.requestId}`, source: { kind: 'user', rpcId: request.requestId }, text: request.content[0].text }); return { accepted: true } }
  const dsh = await boot({
    env: { C11_SOCKET_PATH: socketPath, C11_AGENT_INTERACTIVE_PID: String(process.pid), ...env },
    controller: {
      prompt: request => (prompt ? prompt(request, admit) : admit(request)),
      resolveAgent: async id => { await sleep(opening.ms); return { agent: dsh.agentFor(id) } },
    },
    before: () => {},
  })
  dsh.agentFor('session-new').inbox = inbox
  return {
    dsh, queue, asked, opening, frames, subscribed,
    ring: (id, sentAt = Date.now()) => peers.at(-1).write(JSON.stringify({ type: 'deliver', delivery_id: id, text: DOORBELL, sent_at_ms: sentAt }) + '\n'),
    claim: () => { const message = queue.shift(); dsh.fire('agent/inbox/claimed', { agent: dsh.agentFor('session-new'), message, turn: 1 }); return message },
    drop: () => peers.at(-1).destroy(),
    end: () => { dsh.stop(); for (const peer of peers) peer.destroy(); server.close() },
  }
}
const store = id => fs.mkdirSync(path.join(temp, 'sessions', id), { recursive: true })
const reply = text => ({ message: { content: [{ type: 'text', text }], source: { provider: 'mock', model: 'm1' } }, usage: { inputTokens: 11, outputTokens: 7, cacheReadTokens: 5 } })

const tests = {
  async 'the prompt row matches the shared fixtures'() {
    const dsh = await boot()
    for (const { name, cols, draft, row } of fixtures.prompt) {
      assert.equal(dsh.internals.promptRow(draft, cols), row, name)
      assert.ok(dsh.internals.textWidth(row) < cols, `${name} reaches the last column`)
    }
    dsh.stop()
  },

  async 'a brief runs and the finished screen matches the fixture'() {
    store('session-new')
    const dsh = await boot({ env: { C11_AGENT_PROMPT: 'do the thing', C11_DSH_MODEL: 'mock/vendor/m1' } })
    assert.deepEqual([process.env.C11_AGENT_PROMPT, process.env.C11_DSH_MODEL], [undefined, undefined])
    await until('the brief', () => dsh.calls.prompt.length === 1)
    dsh.event('user/message', { content: [{ type: 'text', text: 'do the thing' }], source: { kind: 'user', rpcId: dsh.calls.prompt[0].requestId } })
    assert.equal(dsh.calls.prompt[0].content[0].text, 'do the thing')
    assert.deepEqual(dsh.calls.select, [{ provider: 'mock', model: 'vendor/m1' }])
    assert.match(dsh.calls.sections[0].text, /Run c11 guide first/)
    dsh.status('running')
    dsh.event('turn/start', { turn: 1 })
    dsh.event('request/context', { provider: 'mock', model: 'deepseek-v4.1-flash-preview-long' })
    dsh.event('request/context', { provider: 'mock', model: 'm1' })
    dsh.event('tool/call', { name: 'bash', arguments: '{"command":"npm test"}' })
    dsh.event('assistant/message', reply('All tests pass.\n\nNeeds you: nothing'))
    dsh.event('turn/end', { reason: { kind: 'completed' } })
    dsh.status('idle')
    await until('the turn-end notice', () => dsh.kinds().includes('notify --turn-end'))
    const wanted = fixtures.replies.find(({ name }) => name === 'done').lines.slice(2)
    assert.deepEqual(dsh.term.rows.slice(-wanted.length), wanted)
    assert.equal(dsh.term.text.split('> do the thing').length, 2, 'the brief is echoed once')
    assert.deepEqual(dsh.listeners['session/event'][0].options, { global: true })
    assert.deepEqual(dsh.listeners['agent/status'][0].options, { global: true })
    const kinds = dsh.kinds().filter(kind => !/^(set-metadata|rpc|conversation)/.test(kind))
    assert.deepEqual(kinds, ['session.created', 'agent-hook idle', 'agent-hook working', 'turn.started', 'turn.completed', 'agent-hook idle', 'notify --turn-end'])
    const reports = dsh.reports()
    assert.ok(reports.every(({ pid }) => pid === String(process.pid)), 'reports carry dsh\'s own PID')
    assert.ok(reports.some(({ args }) => args.join(' ') === 'set-metadata --panel PANEL --key model_label --value m1 --type string'))
    assert.ok(reports.some(({ args }) => args[0] === 'set-metadata' && args[6] === 'v4.1-flash-previ'), 'a long id is cut to what the chip holds')
    const turns = reports.filter(({ stdin }) => stdin).map(({ stdin }) => JSON.parse(stdin)).filter(({ kind }) => kind.startsWith('agent.turn'))
    assert.match(turns[0].turn_id, /^[0-9a-f-]{36}$/)
    assert.deepEqual(turns.map(({ turn_id: id }) => id === turns[0].turn_id), [true, true], 'one turn, one id')
    const push = reports.find(({ args }) => args[0] === 'conversation').args
    assert.deepEqual(push.slice(0, 6), ['conversation', 'push', '--kind', 'dsh', '--id', 'session-new'])
    assert.deepEqual(JSON.parse(push.at(-1)), { session_directory_path: path.join(temp, 'sessions/session-new') })
    const cache = JSON.parse(reports.find(({ args }) => args[1] === 'agent.prompt_cache.report').args[2])
    assert.deepEqual([cache.request.input_tokens, cache.request.cache_read_tokens, cache.request.model], [11, 5, 'm1'])
    assert.doesNotMatch(JSON.stringify(reports), /All tests pass|npm test|do the thing/)
    dsh.stop()
  },

  async 'resume reopens the named session and never creates one'() {
    store('session-11111111-0000-4000-8000-000000000000')
    const dsh = await boot({ env: { C11_DSH_SESSION: 'session-11111111-0000-4000-8000-000000000000' } })
    await until('the push', () => dsh.kinds().includes('conversation push'))
    assert.deepEqual([dsh.calls.create, dsh.calls.resolve], [[], ['session-11111111-0000-4000-8000-000000000000']])
    assert.equal(process.env.C11_DSH_SESSION, undefined)
    dsh.stop()
  },

  async 'a new session takes the id its storage folder is named by'() {
    const dsh = await boot({ env: { C11_DSH_NEW_SESSION: 'session-chosen' } })
    await until('the session', () => dsh.kinds().includes('session.created'))
    assert.deepEqual(dsh.calls.resolve, ['session-chosen'])
    assert.equal(process.env.C11_DSH_NEW_SESSION, undefined)
    dsh.stop()
  },

  async 'the wrapper is left the report of the session\'s end'() {
    const dsh = await boot()
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    const { kind, native_event: native, session_id: id, emitted_at_ms: at } = JSON.parse(fs.readFileSync(path.join(temp, 'ended.json'), 'utf8'))
    assert.deepEqual([kind, native, id, at], ['agent.session.ended', 'session.ended', 'session-new', 0])
    dsh.stop()
  },

  async 'what is not a session id is never asked for'() {
    const dsh = await boot({ env: { C11_DSH_SESSION: '../../escape' } })
    await until('the session', () => dsh.kinds().includes('session.created'))
    assert.deepEqual([dsh.calls.create.map(({ sessionId }) => sessionId), dsh.calls.resolve], [[undefined], ['session-new']])
    assert.match(dsh.term.text, /\.\.\/escape is not a session id; starting a new session/)
    dsh.stop()
  },

  async 'c11 is told whether a prompt is drawn'() {
    const told = dsh => dsh.reports().filter(({ args }) => args[4] === 'dsh_console').map(({ args }) => args.join(' '))
    for (const [env, value] of [[{}, 'on'], [{ C11_DSH_CONSOLE_DISABLED: '1' }, 'off']]) {
      const dsh = await boot({ env })
      await until('the session', () => dsh.kinds().includes('session.created'))
      assert.deepEqual(told(dsh), [`set-metadata --panel PANEL --key dsh_console --value ${value} --type string`])
      dsh.stop()
    }
  },

  async 'a session that cannot be reopened is said, and its stored id is not replaced'() {
    store('session-new')
    const dsh = await boot({
      env: { C11_DSH_SESSION: 'session-22222222-0000-4000-8000-000000000000' },
      controller: {
        // dsh gives another id when the named session has something in it.
        create: async request => { assert.equal(request.sessionId, 'session-22222222-0000-4000-8000-000000000000'); return { sessionId: 'session-new' } },
        resolveAgent: async id => (id === 'session-22222222-0000-4000-8000-000000000000' ? { error: new Error('not found') } : { agent: dsh.agentFor(id) }),
      },
    })
    await until('the new session', () => dsh.kinds().includes('session.created'))
    await until('rest', () => dsh.kinds().includes('agent-hook idle'))
    await sleep(100)
    assert.match(dsh.term.text.replaceAll('\n', ''), /session-22222222-0000-4000-8000-000000000000 could not be reopened: not found/)
    assert.ok(!dsh.kinds().includes('conversation push'))
    dsh.stop()
  },

  async 'what was typed before the session is ready is sent after the brief, in order'() {
    let open
    const dsh = await boot({
      env: { C11_AGENT_PROMPT: 'brief' },
      controller: { create: request => new Promise(resolve => { open = () => resolve({ sessionId: request.sessionId ?? 'session-new' }) }) },
    })
    dsh.type('first\r')
    dsh.type('second\r')
    open()
    await until('all three', () => dsh.calls.prompt.length === 3)
    assert.deepEqual(dsh.calls.prompt.map(({ content }) => content[0].text), ['brief', 'first', 'second'])
    dsh.stop()
  },

  async 'without a session a line is refused aloud, and the next one tries again'() {
    let broken = true
    const dsh = await boot({ controller: { create: async () => { if (broken) throw new Error('disk full'); return { sessionId: 'session-new' } } } })
    dsh.type('lost\r')
    await until('the refusal', () => /no session: disk full\. Nothing was sent/.test(dsh.term.text.replace(/\n/g, '')))
    broken = false
    dsh.type('kept\r')
    await until('the prompt', () => dsh.calls.prompt.length === 1)
    assert.equal(dsh.calls.prompt[0].content[0].text, 'kept')
    dsh.stop()
  },

  async 'a failed turn says why and is reported as an error'() {
    const dsh = await boot()
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    dsh.event('turn/end', { reason: { kind: 'error', error: { message: 'quota used up', code: 'X' } } })
    await until('the report', () => dsh.kinds().includes('session.error'))
    assert.match(dsh.term.text, /^✗ dsh: quota used up$/m)
    assert.doesNotMatch(JSON.stringify(dsh.reports()), /quota/)
    dsh.stop()
  },

  async 'a terminal another program part already reads is left to it'() {
    const dsh = await boot({ before: stdin => stdin.on('data', () => {}) })
    await sleep(20)
    assert.equal(dsh.stdin.isRaw, false)
    assert.equal(dsh.term.bytes, '')
    dsh.stop()
  },

  async 'the sign-in token never reaches the screen, /url and /web included'() {
    const dsh = await boot({ cols: 200 })
    dsh.stdout.write(`dsh web: ${dsh.url.slice(0, 40)}`)
    dsh.stderr.write('meanwhile\n')
    await sleep(200)
    dsh.stdout.write(`${dsh.url.slice(40)}\n`)
    dsh.stderr.write(`bare ${dsh.token}\n`)
    await until('the address line', () => dsh.term.text.includes('on port 5151'))
    dsh.event('assistant/message', reply(`see ${dsh.url}`))
    await sleep(20)
    assert.match(dsh.term.text, /dsh web: http:\/\/127\.0\.0\.1:5151\/\?token=\[withheld\]/)
    dsh.type('/url\r')
    await until('/url', () => dsh.term.text.includes('c11: http://127.0.0.1:5151/ needs a sign-in'))
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    dsh.type('/web\r')
    await until('/web', () => dsh.term.text.includes('is open beside this panel'))
    assert.equal(dsh.calls.prompt.length, 0)
    dsh.stdout.write(`dsh web: ${dsh.url.slice(0, 40)}`)
    dsh.stop()
    assert.ok(!dsh.term.bytes.includes('SECRET'), 'token reached the terminal')
  },

  async 'a dsh that would open its page opens it once, as /web does'() {
    const dsh = await boot({ cols: 200, env: { C11_DSH_OPEN_WEB: '1' } })
    await until('the page', () => dsh.term.text.includes('is open beside this panel, signed in'))
    assert.equal(process.env.C11_DSH_OPEN_WEB, undefined, 'a dsh the agent starts would inherit it')
    assert.equal(dsh.web().length, 1)
    assert.ok(dsh.web()[0].args.includes('--operator-only') && !dsh.web()[0].args.includes('--if-open'))
    assert.ok(dsh.web()[0].args.includes('dsh.sessions.current={"sessionId":"session-new"}'), 'not on its session')
    await dsh.start()
    await until('the look after a restart', () => dsh.kinds().filter(kind => kind === 'agent-hook idle').length === 2)
    assert.equal(dsh.web().filter(({ args }) => !args.includes('--if-open')).length, 1, 'opened again')
    dsh.stop()
  },

  async 'a page c11 will not show at the start goes to the default browser, once'() {
    const opened = path.join(temp, 'opened')
    const browser = path.join(temp, 'browser')
    fs.writeFileSync(browser, `#!/bin/sh\necho "$@" >> '${opened}'\n`, { mode: 0o755 })
    const dsh = await boot({ cols: 200, env: { C11_DSH_OPEN_WEB: '1', C11_OPEN_WRAPPER_SYSTEM_OPEN: browser, FAKE_C11_REFUSES: 'plain HTTP' } })
    await until('the default browser', () => fs.existsSync(opened) && dsh.term.text.includes('is open in your default browser'))
    await sleep(100)
    assert.equal(fs.readFileSync(opened, 'utf8'), `${dsh.url}\n`)
    assert.ok(!dsh.term.text.includes(dsh.token), 'the token is on the screen')
    dsh.stop()
  },

  async '/web hands c11 the address on stdin and the bound session by id'() {
    const dsh = await boot({ cols: 200 })
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    await until('the look for an open panel', () => dsh.web().length === 1)
    assert.ok(dsh.web()[0].args.includes('--if-open'))
    dsh.type('/web\r')
    await until('the first', () => dsh.term.text.includes('is open beside this panel, signed in'))
    dsh.type('/web\r')
    await until('the second', () => dsh.term.text.includes('shows this session, signed in'))
    const [, first, second] = dsh.web()
    assert.deepEqual(first.args, ['--json', '--id-format', 'uuids', 'browser', 'open', '--operator-only', '--url-stdin', '--handle-stdin',
      '--local-storage', 'dsh.sessions.current={"sessionId":"session-new"}'])
    assert.deepEqual([first.stdin.split('\n')[0], second.args], [dsh.url, first.args])
    assert.ok(!JSON.stringify([...dsh.reports(), ...dsh.web()].map(({ args }) => args)).includes('SECRET'), 'the token is in an argument list')
    dsh.stop()
  },

  async 'every call for the page carries one handle, which goes nowhere else'() {
    const handleOf = ({ stdin }) => stdin.trimEnd().split('\n').at(-1)
    const dsh = await boot({ cols: 200 })
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    dsh.type('/web\r')
    await until('/web', () => dsh.term.text.includes('is open beside this panel'))
    const handle = handleOf(dsh.web()[0])
    assert.match(handle, /^[A-Za-z0-9_-]{43}$/)
    dsh.stop()
    await dsh.start() // the plugin again, in the same process
    await until('the session again', () => dsh.kinds().filter(kind => kind === 'agent-hook idle').length === 2)
    dsh.type('/web\r')
    await until('the second', () => dsh.term.text.includes('shows this session, signed in'))
    dsh.stdout.write(`a log line with ${handle}\n`)
    dsh.event('assistant/message', reply(`and a reply with ${handle}`))
    await until('the lines', () => dsh.term.text.includes('a reply with [withheld]'))
    dsh.stop(); dsh.exit()
    const calls = [...dsh.holds(), ...dsh.web()]
    assert.ok(dsh.holds().length && calls.length >= 5 && calls.at(-1).args.includes('--close'))
    assert.deepEqual(calls.map(handleOf), calls.map(() => handle))
    assert.ok(calls.every(({ args }) => args.includes('--handle-stdin')))
    assert.ok(!dsh.term.bytes.includes(handle), 'the handle reached the terminal')
    assert.ok(![...calls, ...dsh.reports()].some(({ args }) => JSON.stringify(args).includes(handle)), 'the handle is in an argument list')
    assert.ok(!dsh.reports().some(({ stdin }) => stdin.includes(handle)), 'the handle is in a report')
    assert.ok(!Object.values(process.env).some(value => value.includes(handle)), 'the agent\'s shell would inherit the handle')
    const other = await boot()
    await until('the other session', () => other.web().length === 1)
    assert.notEqual(handleOf(other.web()[0]), handle)
    other.stop()
  },

  async 'c11 has the handle before the agent gets a prompt, and is asked again until it has'() {
    const slow = await boot({ env: { C11_AGENT_PROMPT: 'go', FAKE_C11_SLOW_MS: '400' } })
    await until('the hold', () => slow.holds().length === 1)
    await sleep(150)
    assert.equal(slow.calls.prompt.length, 0, 'the agent could have taken the page first')
    await until('the brief', () => slow.calls.prompt.length === 1)
    slow.stop()

    const refused = await boot({ env: { C11_AGENT_PROMPT: 'go' }, before: () => fs.writeFileSync(`${path.join(temp, `calls-${runs}.log`)}.refuse`, '') })
    await until('the first try', () => refused.holds().length === 1)
    await sleep(300)
    assert.equal(refused.calls.prompt.length, 0, 'an answer that is no is no hold')
    fs.rmSync(refused.log + '.refuse')
    await until('the brief', () => refused.calls.prompt.length === 1)
    assert.equal(refused.holds().length, 2)
    await sleep(1200)
    assert.equal(refused.holds().length, 2, 'once c11 has it, it is not told again')
    refused.stop()
  },

  async 'a c11 that answers too late does not hold the agent back'() {
    const stuck = await boot({ env: { C11_AGENT_PROMPT: 'go', FAKE_C11_SLOW_MS: '2200' } })
    await until('the brief', () => stuck.calls.prompt.length === 1)
    stuck.stop()
    await sleep(1800)
    assert.equal(stuck.web().length, 0, 'a plugin that has stopped asked for the page')
  },

  async 'a c11 that starts again is given the handle again'() {
    const mail = await mailbox()
    await until('the subscription', () => mail.subscribed.length === 1)
    await sleep(100)
    assert.equal(mail.dsh.holds().length, 1)
    mail.drop()
    await until('the second hold', () => mail.dsh.holds().length === 2)
    assert.equal(mail.dsh.holds()[1].stdin, mail.dsh.holds()[0].stdin)
    mail.end()
  },

  async 'the signal that opens the debugger does nothing'() {
    const dsh = await boot()
    assert.ok(process.listenerCount('SIGUSR1') > 0)
    dsh.stop()
  },

  async 'a page c11 had no room to put beside the panel is not said to be there'() {
    const dsh = await boot({ cols: 200, env: { FAKE_C11_PLACEMENT: 'panel_in_area' } })
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    dsh.type('/web\r')
    await until('the line', () => dsh.term.text.includes('is open behind this panel, in the same area, signed in'))
    dsh.stop()
  },

  async 'a server that starts again gives its new address to the open panel'() {
    const dsh = await boot()
    await until('the first look', () => dsh.web().length === 1)
    dsh.type('/web\r')
    await until('/web', () => dsh.web().length === 2)
    await dsh.start()
    await sleep(100)
    assert.equal(dsh.web().length, 2, 'the same address is not loaded again')
    dsh.listeners['webserver/entry-url'] = [{ fn: (_base, entries) => entries.push({ url: dsh.url.replace('5151', '6161'), open: true }) }]
    await dsh.start()
    await until('the new address', () => dsh.web().length === 3)
    assert.ok(dsh.web()[2].args.includes('--if-open'))
    assert.match(dsh.web()[2].stdin, /:6161\//)
    dsh.stop()
  },

  async 'an orderly end closes the web page; a crash or a hang-up leaves it to c11'() {
    const closes = dsh => dsh.web().filter(({ args }) => args.includes('--close'))
    const ends = {
      orderly: dsh => { dsh.stop(); dsh.exit() },
      crash: dsh => dsh.exit(),
      hangup: dsh => { const kill = process.kill; process.kill = () => true; process.emit('SIGHUP'); process.kill = kill; dsh.stop(); dsh.exit() },
    }
    for (const [how, end] of Object.entries(ends)) {
      const dsh = await boot()
      await until('the session', () => dsh.kinds().includes('agent-hook idle'))
      dsh.type('/web\r')
      await until('/web', () => dsh.term.text.replace(/\n/g, '').includes('beside this panel, signed in'))
      end(dsh)
      // At once: c11 refuses a command whose parent process is already gone.
      const now = closes(dsh)
      await sleep(250)
      assert.equal(closes(dsh).length, now.length)
      assert.deepEqual(now.map(({ args }) => args), how === 'orderly' ? [['browser', 'open', '--operator-only', '--close', '--handle-stdin']] : [], how)
      assert.ok(now.every(({ parent }) => parent === process.pid))
      if (how === 'crash') dsh.stop()
    }
  },

  async 'a page still opening when dsh stops is closed too, and none is closed that was never asked for'() {
    const quiet = await boot()
    await until('the look for an open panel', () => quiet.web().length === 1)
    await sleep(100)
    quiet.stop(); quiet.exit()
    assert.equal(quiet.web().length, 1)
    const dsh = await boot()
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    await until('the look for an open panel', () => dsh.web().length === 1)
    await sleep(100)
    dsh.type('/web\r')
    await sleep(5)
    dsh.stop(); dsh.exit()
    assert.ok(dsh.web().at(-1).args.includes('--close'))
  },

  async 'a refused re-point is tried again, unless the operator got there first'() {
    const dsh = await boot()
    fs.writeFileSync(dsh.log + '.refuse', '')
    await until('the first look', () => dsh.web().length === 1)
    await sleep(100)
    fs.rmSync(dsh.log + '.refuse')
    dsh.type('/web\r')
    await until('/web', () => dsh.web().length === 2)
    await sleep(2300)
    assert.equal(dsh.web().length, 2, 'the operator\'s page was loaded again')
    dsh.stop()
  },

  async 'on another machine /web opens nothing and says so'() {
    const dsh = await boot({ cols: 200, env: { C11_DSH_RELAY: '1' } })
    await until('the session', () => dsh.term.bytes.includes('state=idle'))
    dsh.type('/web\r')
    await until('the line', () => dsh.term.text.includes('can be opened only there'))
    dsh.type('/url\r')
    await until('the address', () => dsh.term.text.includes('needs a sign-in; it is on this machine only'))
    await sleep(100)
    assert.deepEqual(dsh.web(), [])
    dsh.stop()
  },

  async '/web says why it could not open, without the token'() {
    const dsh = await boot({ cols: 200, env: { FAKE_C11_REFUSES: 'no room for token=SECRETsecretSECRETsecretSECRETsecretSECRET1' } })
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    dsh.type('/web\r')
    await until('the reason', () => dsh.term.text.includes('✗ c11: the web page could not be opened: Error: no room for token=[withheld]'))
    dsh.stop()
  },

  async 'a paste split anywhere is one message, and a draft survives a burst of output'() {
    const dsh = await boot({ cols: 40 })
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    for (const byte of Buffer.from('\x1b[200~line one\r\nligne deux é\x1b[201~')) dsh.stdin.emit('data', Buffer.from([byte]))
    await sleep(20)
    assert.equal(dsh.term.last, '› line one⏎ligne deux é')
    for (let i = 0; i < 500; i++) {
      const line = `out ${String(i).padStart(3, '0')}`
      const stream = i % 2 ? dsh.stdout : dsh.stderr
      stream.write(line.slice(0, 5)); stream.write(line.slice(5) + '\n')
    }
    await sleep(30)
    assert.equal(dsh.term.rows.filter(row => /^out \d{3}$/.test(row)).length, 500)
    assert.equal(dsh.term.last, '› line one⏎ligne deux é')
    assert.equal(dsh.stray.length, 0)
    dsh.type('\r')
    await until('the prompt', () => dsh.calls.prompt.length === 1)
    assert.equal(dsh.calls.prompt[0].content[0].text, 'line one\nligne deux é')
    await sleep(20)
    assert.equal(dsh.term.last, '› ')
    dsh.stop()
  },

  async 'a paste outlives a pause, a reload and a lost end'() {
    const dsh = await boot()
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    assert.ok(dsh.term.bytes.startsWith('\x1b[?2004h'))
    dsh.type('\x1b[20')
    await sleep(100)
    dsh.type('0~one\n')
    dsh.stop()
    await dsh.start()
    dsh.type('two\r')
    await sleep(20)
    assert.equal(dsh.calls.prompt.length, 0, 'a half pasted message was sent')
    assert.equal(dsh.term.last, '› one⏎two')
    await sleep(1100)
    dsh.type('\x03')
    await sleep(20)
    assert.equal(dsh.term.last, '› ')
    dsh.type('typed\r')
    await until('the prompt', () => dsh.calls.prompt.length === 1)
    dsh.stop()
  },

  async 'a narrower panel redraws the draft without wrapping it'() {
    const dsh = await boot()
    dsh.type('c11 mail waiting: run c11 mailbox recv --ack')
    await sleep(20)
    dsh.term.cols = dsh.stdout.columns = 40
    dsh.stdout.emit('resize')
    await sleep(20)
    assert.equal(dsh.term.last, '› …11…iting: run c11 mailbox recv --ack')
    // Drawn before the resize was heard of: cut at the edge, on one row.
    const rows = dsh.term.rows.length
    dsh.stdout.columns = 80
    dsh.stdout.write('late line\n')
    await sleep(20)
    assert.equal(dsh.term.rows.length, rows + 1)
    dsh.stop()
  },

  async 'the row is marked as a prompt and output is not'() {
    const dsh = await boot()
    await sleep(30)
    dsh.stdout.write('hello\n')
    await sleep(20)
    assert.ok(dsh.term.bytes.includes('\r\x1b[J\x1b]133;C\x07hello\n\x1b]133;P;k=i\x07\x1b[?7l› \x1b[?7h'))
    dsh.stop()
  },

  async 'interrupts cancel a turn, then stop dsh, and an interrupted turn is no turn end'() {
    const dsh = await boot()
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    const signals = []
    const { kill } = process
    process.kill = (pid, signal) => { signals.push([pid, signal]) }
    try {
      dsh.status('running')
      dsh.type('\x03')
      dsh.type('\x03')
      assert.deepEqual(dsh.calls.cancel, [{ sessionId: 'session-new' }, { sessionId: 'session-new' }])
      dsh.event('turn/end', { reason: { kind: 'aborted', reason: { kind: 'user' } } })
      dsh.status('idle')
      dsh.type('\x03')
      assert.deepEqual(signals, [])
      dsh.type('\x03')
      assert.deepEqual(signals, [[process.pid, 'SIGTERM']])
      process.emit('SIGHUP'); process.emit('SIGHUP')
      assert.equal(signals.length, 2, 'a hangup is forwarded once')
    } finally { process.kill = kill }
    await until('the interrupt', () => dsh.kinds().filter(kind => kind === 'agent-hook idle').length === 2)
    // Reports go out one at a time, so a notice for this turn would arrive before this one.
    const sent = dsh.kinds().filter(kind => kind.startsWith('set-metadata')).length
    dsh.event('request/context', { provider: 'mock', model: 'after' })
    await until('a later report', () => dsh.kinds().filter(kind => kind.startsWith('set-metadata')).length > sent)
    assert.ok(dsh.kinds().includes('turn.interrupted'))
    assert.ok(!dsh.kinds().includes('notify --turn-end'))
    assert.match(dsh.term.text, /^■ Conversation interrupted$/m)
    dsh.stop()
  },

  async 'waits are reported and never answered'() {
    const dsh = await boot()
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    dsh.event('approval/asked', { id: 'quick', toolName: 'bash' })
    await sleep(50)
    dsh.event('approval/decided', { id: 'quick', outcome: 'rejected' })
    dsh.event('approval/asked', { id: 'slow', toolName: 'bash' })
    await until('the approval', () => dsh.kinds().includes('notify --needs-you'))
    dsh.event('approval/decided', { id: 'slow', outcome: 'allowed-once' })
    const answer = { answers: [] }
    let answered
    const question = dsh.listeners['user-questions/request'][0]
    assert.deepEqual(question.options, { global: true, prepend: true })
    const returned = question.fn({ agent: { id: 'session-new' }, questions: [{ question: 'Which one?' }] }, () => new Promise(resolve => { answered = resolve }))
    await until('the question', () => dsh.kinds().includes('question.asked'))
    answered(answer)
    assert.equal(await returned, answer)
    await until('the answer', () => dsh.kinds().includes('question.replied'))
    // Two at once: the one still open is asked again, and the end of the turn closes it.
    for (const id of ['one', 'two']) dsh.event('approval/asked', { id, toolName: 'bash' })
    await until('both', () => dsh.kinds().filter(kind => kind === 'permission.asked').length === 3)
    dsh.event('approval/decided', { id: 'two', outcome: 'allowed-once' })
    dsh.event('turn/end', { reason: { kind: 'aborted' } })
    await until('the interrupt', () => dsh.kinds().includes('turn.interrupted'))
    const moves = dsh.reports().filter(({ stdin }) => stdin).map(({ stdin }) => JSON.parse(stdin)).slice(-5)
    assert.deepEqual(moves.map(move => [move.native_event, move.request_id, move.resolution]), [
      ['permission.asked', 'two', undefined], ['permission.replied', 'two', 'resumed'], ['permission.asked', 'one', undefined],
      ['permission.replied', 'one', 'cancelled'], ['turn.interrupted', undefined, undefined],
    ])
    const ids = dsh.reports().filter(({ stdin }) => stdin).map(({ stdin }) => JSON.parse(stdin)).filter(({ native_event: event }) => event.startsWith('permission'))
    assert.deepEqual(ids.map(({ request_id: id }) => id), ['slow', 'slow', 'one', 'two', 'two', 'one', 'one'])
    dsh.stop()
  },

  async 'other sessions on the server leave the panel alone'() {
    const dsh = await boot()
    await until('the session', () => dsh.kinds().includes('agent-hook idle'))
    const before = dsh.kinds().length
    dsh.status('running', 'session-other')
    dsh.event('assistant/message', reply('not mine'), { id: 'session-other' })
    dsh.event('turn/end', { reason: { kind: 'completed' } }, { id: 'session-other' })
    await sleep(100)
    assert.equal(dsh.kinds().length, before)
    assert.doesNotMatch(dsh.term.text, /not mine/)
    dsh.stop()
  },

  async 'switched off or without a terminal, there is no console and reports still flow'() {
    for (const options of [{ env: { C11_DSH_CONSOLE_DISABLED: '1' } }, { terminal: false }]) {
      const dsh = await boot(options)
      await until('the session', () => dsh.kinds().includes('agent-hook idle'))
      assert.equal(dsh.term.bytes, '')
      assert.equal(dsh.stdout.write, dsh.writers[0])
      assert.equal(dsh.stdin.isRaw, false)
      dsh.stop()
    }
  },

  async 'nothing dsh or c11 does wrong escapes a callback'() {
    const dsh = await boot({
      env: { C11_AGENT_HOOK_CLI: '/nonexistent/c11' },
      controller: { prompt: async () => { throw new Error('no such model') }, cancel: () => { throw new Error('gone') } },
    })
    await sleep(50)
    dsh.type('hello\r')
    await until('the failure', () => /^✗ dsh: no such model$/m.test(dsh.term.text))
    for (const type of ['turn/end', 'assistant/message', 'tool/call', 'model/selection', 'approval/asked', 'approval/decided', 'user/message', 'request/context', 'unknown/event']) dsh.event(type, undefined)
    dsh.fire('session/event', undefined, undefined)
    dsh.status('running')
    dsh.type('\x03')
    await sleep(500)
    dsh.stop()
  },

  async 'mail arrives as a prompt and is accepted when the session claims it'() {
    const mail = await mailbox()
    await until('the subscription', () => mail.subscribed.length === 1)
    assert.deepEqual(mail.subscribed[0], { panel_id: 'PANEL', agent_pid: process.pid, session_id: 'session-new', route: 'dsh_plugin', can_queue: false })
    mail.dsh.type('half a line')
    mail.ring('one')
    await until('the prompt', () => mail.queue.length === 1)
    assert.equal(mail.queue[0].text, DOORBELL)
    await sleep(100)
    assert.deepEqual(mail.frames, [], 'a queued prompt is not an accepted one')
    const message = mail.claim()
    await until('the answer', () => mail.frames.length === 1)
    assert.deepEqual(mail.frames[0], { type: 'accepted', delivery_id: 'one' })
    mail.dsh.event('user/message', { content: [{ type: 'text', text: DOORBELL }], source: message.source })
    await sleep(20)
    assert.ok(mail.dsh.term.text.includes(`> ${DOORBELL}`), 'the operator sees what woke the agent')
    assert.equal(mail.dsh.term.last, '› half a line', 'the draft is untouched')
    mail.end()
  },

  async 'a busy session refuses mail before anything is queued'() {
    const mail = await mailbox()
    await until('the subscription', () => mail.subscribed.length === 1)
    mail.dsh.status('running')
    mail.ring('busy')
    await until('the refusal', () => mail.frames.length === 1)
    mail.dsh.status('idle')
    mail.queue.push({ id: 'theirs', source: { kind: 'user', rpcId: 'web' } })
    mail.ring('queued')
    await until('the second refusal', () => mail.frames.length === 2)
    assert.deepEqual(mail.frames.map(({ type }) => type), ['rejected', 'rejected'])
    assert.deepEqual(mail.queue.map(({ id }) => id), ['theirs'])
    assert.deepEqual(mail.asked, [], 'dsh was asked for nothing')
    mail.end()
  },

  async 'mail nobody claims is taken back before c11 is told no'() {
    let late = null
    const mail = await mailbox({ prompt: (request, admit) => (late ? new Promise(resolve => { late.admit = () => resolve(admit(request)) }) : admit(request)) })
    await until('the subscription', () => mail.subscribed.length === 1)
    let queuedAtAnswer = null
    const watch = setInterval(() => { if (mail.frames.length === 1) queuedAtAnswer ??= mail.queue.length }, 1)
    mail.ring('unclaimed')
    await until('the prompt', () => mail.queue.length === 1)
    await until('the refusal', () => mail.frames.length === 1)
    await sleep(10)
    clearInterval(watch)
    assert.deepEqual([mail.frames[0].type, queuedAtAnswer], ['rejected', 0])
    // dsh admits this one only after c11 was told no: it is taken back too.
    late = {}
    mail.ring('late')
    await until('the second refusal', () => mail.frames.length === 2)
    late.admit()
    await sleep(20)
    assert.deepEqual([mail.frames[1].type, mail.queue.length], ['rejected', 0])
    mail.end()
  },

  async 'mail c11 has given up on is never sent to dsh'() {
    const mail = await mailbox()
    await until('the subscription', () => mail.subscribed.length === 1)
    // Read late, as after dsh was too busy to look: c11's two seconds ran out, and it typed instead.
    mail.ring('stale', Date.now() - 1600)
    await until('the refusal', () => mail.frames.length === 1)
    // Opening the session takes the rest of the time.
    mail.opening.ms = 120
    mail.ring('slow', Date.now() - 1400)
    await until('the second refusal', () => mail.frames.length === 2)
    mail.opening.ms = 0
    assert.deepEqual([mail.frames.map(({ type }) => type), mail.asked], [['rejected', 'rejected'], []])
    // The time left is what counts, not a fresh 1.5 s.
    const at = Date.now()
    mail.ring('short', at - 1200)
    await until('the third refusal', () => mail.frames.length === 3)
    assert.ok(Date.now() - at < 1000, `${Date.now() - at} ms`)
    assert.deepEqual([mail.asked.length, mail.queue.length], [1, 0])
    mail.end()
  },

  async 'a plugin restart takes unclaimed mail back and subscribes again'() {
    const mail = await mailbox()
    await until('the subscription', () => mail.subscribed.length === 1)
    mail.ring('cut')
    await until('the prompt', () => mail.queue.length === 1)
    mail.dsh.stop()
    assert.equal(mail.queue.length, 0, 'c11 rings again, so this copy must go')
    await mail.dsh.start()
    await until('the new subscription', () => mail.subscribed.length === 2)
    assert.equal(mail.subscribed[1].session_id, 'session-new')
    mail.ring('again')
    await until('the prompt', () => mail.queue.length === 1)
    mail.claim()
    await until('the answer', () => mail.frames.length === 1)
    assert.deepEqual(mail.frames, [{ type: 'accepted', delivery_id: 'again' }])
    mail.end()
  },

  async 'the native route stays off when asked, for another process, and through the relay'() {
    for (const env of [{ C11_DSH_NATIVE_MAIL_DISABLED: '1' }, { C11_AGENT_INTERACTIVE_PID: '1' }, { C11_DSH_RELAY: '1' }]) {
      const mail = await mailbox({ env })
      await sleep(150)
      assert.deepEqual(mail.subscribed, [], JSON.stringify(env))
      mail.end()
    }
  },

  async 'on another machine reports go through the relay and the terminal says the state'() {
    store('session-new')
    const dsh = await boot({ cols: 160, env: { C11_DSH_RELAY: '1' } })
    await sleep(50)
    assert.match(dsh.term.text, /port 5151 of this machine only/)
    dsh.status('running')
    dsh.event('turn/start', { turn: 1 })
    dsh.event('approval/asked', { id: 'a1', toolName: 'bash' })
    await until('the wait', () => dsh.term.bytes.includes('state=blocked'))
    await until('the line', () => dsh.term.text.replace(/\n/g, '').includes('Answer it on the web page (on this machine only)'))
    dsh.event('approval/decided', { id: 'a1', outcome: 'allowed-once' })
    dsh.event('assistant/message', reply('Done.'))
    dsh.event('turn/end', { reason: { kind: 'completed' } })
    dsh.status('idle')
    await until('the turn-end notice', () => dsh.kinds().includes('notify --turn-end'))
    const said = [...dsh.term.bytes.matchAll(/\x1b\]7501;state=(\w+):app=dsh\x1b\\/g)].map(([, word]) => word)
    assert.deepEqual(said, ['idle', 'working', 'blocked', 'working', 'done'])
    const calls = dsh.reports()
    const events = calls.filter(({ stdin }) => stdin).map(({ stdin }) => JSON.parse(stdin))
    assert.deepEqual(events.map(({ native_event: name }) => name), ['session.created', 'turn.started', 'permission.asked', 'permission.replied', 'turn.completed'])
    assert.ok(events.every(({ session_id: id, tab_id: tab }) => id === null && tab === 'PANEL'), 'c11 names the owner itself')
    assert.ok(events.every(event => !('turn_id' in event)), 'c11 numbers the turns itself, and drops a wait that names another')
    const verbs = new Set(calls.map(({ args }) => args[0]))
    assert.deepEqual([...verbs].sort(), ['agent-event', 'notify', 'set-metadata'], 'nothing the relay refuses is sent')
    dsh.stop()
  },

  async 'stopping gives the terminal back'() {
    const dsh = await boot()
    await sleep(20)
    dsh.stop()
    assert.deepEqual([dsh.stdout.write, dsh.stderr.write], dsh.writers)
    assert.equal(dsh.stdin.isRaw, false)
    assert.equal(dsh.stdin.listenerCount('data'), 0)
    assert.ok(fs.existsSync(path.join(temp, 'console-closed')), 'the wrapper is told of an orderly end')
    assert.ok(dsh.term.bytes.endsWith('\x1b[?2004l\x1b[?7h'))
  },
}

const escaped = []
process.on('uncaughtException', error => escaped.push(error))
process.on('unhandledRejection', error => escaped.push(error))
let failed = 0
// `2/3` runs every third test from the second, so shares can run side by side; other text picks by title.
const share = /^(\d+)\/(\d+)$/.exec(process.argv[2] ?? '')
for (const [index, [title, test]] of Object.entries(tests).entries()) {
  if (share ? index % share[2] !== share[1] - 1 : process.argv[2] && !title.includes(process.argv[2])) continue
  try {
    await test()
    if (escaped.length) throw escaped.splice(0)[0]
    fs.writeSync(1, `ok   ${title}\n`)
  } catch (error) {
    failed++
    fs.writeSync(1, `FAIL ${title}\n${error?.stack ?? error}\n`)
  }
}
process.exit(failed ? 1 : 0)
