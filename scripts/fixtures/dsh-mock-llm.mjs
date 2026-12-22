// Sandbox guest only: a scripted, keyless model route for DeepSeek Harness, loaded by --patch
// (dsh-mock-llm.patch.yml). No network and no credential. Lines of the last operator message steer it:
//   MOCK:RUN <shell>          call the bash tool, once per line, in order
//   MOCK:CALL <tool> <json>   call any other tool, for example ask_user_question
//   MOCK:SAY <text>           reply with <text>; a literal \n starts a new line
//   MOCK:BIG <n>              reply with n numbered lines
//   MOCK:SLOW <n> <ms>        reply with n short lines, <ms> apart (a long turn)
// Tool calls run first, then the reply. With calls and no reply line, the reply is what the calls returned.
// c11's own two messages work too: "Read the file at <path>. It is your brief." reads that file with the
// bash tool and follows the MOCK lines in it, and the mailbox doorbell runs `c11 mailbox recv --ack`.
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const DOORBELL = 'c11 mail waiting: run c11 mailbox recv --ack'
const BRIEF = /Read the file at (.+?)\. It is your brief\./
const usage = { inputTokens: 1200, outputTokens: 40, totalTokens: 1240, cacheReadTokens: 1000, cacheWriteTokens: 0 }

const wait = (ms, signal) => new Promise((resolve, reject) => {
  const timer = setTimeout(resolve, ms)
  signal?.addEventListener('abort', () => { clearTimeout(timer); reject(signal.reason ?? new Error('aborted')) }, { once: true })
})

/** Every text fragment inside a message, whatever its exact shape. */
export function textOf(node) {
  if (typeof node === 'string') return node
  if (Array.isArray(node)) return node.map(textOf).filter(Boolean).join('\n')
  if (!node || typeof node !== 'object') return ''
  if (typeof node.text === 'string') return node.text
  return textOf(node.content ?? node.output ?? node.value ?? '')
}

export function directives(text) {
  const calls = []
  let reply = null
  for (const [, verb, arg] of text.matchAll(/^[ \t]*MOCK:(RUN|CALL|SAY|BIG|SLOW)[ \t]?(.*)$/gm)) {
    if (verb === 'RUN') calls.push({ name: 'bash', args: { command: arg, description: 'Scripted call' } })
    else if (verb === 'CALL') {
      const [, name, json] = /^(\S+)\s*(.*)$/.exec(arg) ?? []
      if (name) calls.push({ name, args: JSON.parse(json || '{}') })
    } else reply = { verb, arg }
  }
  return { calls, reply }
}

const isCall = message => message.role === 'assistant' && JSON.stringify(message.content ?? '').includes('"tool-call"')
const quote = value => `'${value.replaceAll("'", `'\\''`)}'`

/** The next thing to do: `{ call }` for one tool call, else `{ lines, delay }` for the reply. */
export function next(messages, canCall = true) {
  // dsh adds its own user-role context; only messages an operator (or c11) submitted steer the script.
  const mine = message => message.role === 'user' && (message.source === undefined || message.source.kind === 'user')
  const at = messages.findLastIndex(mine)
  const prompt = at < 0 ? '' : textOf(messages[at].content)
  const after = messages.slice(at + 1)
  const results = after.filter(message => message.role !== 'assistant' && message.role !== 'system' && !(message.role === 'user' && message.source !== undefined))
    .map(message => textOf(message.content))
  let done = after.filter(isCall).length
  let script = directives(prompt)
  const brief = BRIEF.exec(prompt)?.[1]
  if (!script.calls.length && !script.reply) {
    if (prompt.trim() === DOORBELL) script = { calls: [{ name: 'bash', args: { command: 'c11 mailbox recv --ack', description: 'Read c11 mail' } }], reply: null }
    else if (brief) {
      if (done === 0) return canCall ? { call: { name: 'bash', args: { command: `cat ${quote(brief)}`, description: 'Read the brief' } } } : { lines: ['mock reply'] }
      script = directives(results[0] ?? '')
      results.shift()
      done -= 1
    }
  }
  if (canCall && done < script.calls.length) return { call: script.calls[done] }
  const { verb, arg } = script.reply ?? {}
  if (verb === 'SAY') return { lines: arg.split('\\n') }
  if (verb === 'BIG') return { lines: Array.from({ length: Number(arg) || 10 }, (_, i) => `mock line ${i + 1} of ${arg} ${'x'.repeat(60)}`) }
  if (verb === 'SLOW') {
    const [count, delay] = arg.split(/\s+/).map(Number)
    return { lines: Array.from({ length: count || 5 }, (_, i) => `slow ${i + 1}`), delay: delay || 200 }
  }
  if (script.calls.length && results.length) return { lines: ['Result:', ...results.join('\n').split('\n')] }
  return { lines: ['mock reply'] }
}

export async function* respond(options) {
  options.signal?.throwIfAborted()
  const step = next(options.messages, (options.tools ?? []).length > 0)
  if (step.call) {
    const id = `mockcall_${Date.now().toString(36)}_${Math.random().toString(36).slice(2, 8)}`
    const { name } = step.call
    const args = JSON.stringify(step.call.args)
    yield { type: 'block-start', index: 0, blockType: 'tool-call' }
    yield { type: 'tool-call-delta', index: 0, id, name, argumentsDelta: args }
    yield { type: 'block-end', index: 0, block: { type: 'tool-call', id, name, arguments: args } }
    yield { type: 'usage', usage }
    yield { type: 'finish', reason: { kind: 'tool-calls' } }
    return
  }
  yield { type: 'block-start', index: 0, blockType: 'text' }
  let text = ''
  for (const line of step.lines) {
    if (step.delay) await wait(step.delay, options.signal)
    options.signal?.throwIfAborted()
    const piece = (text ? '\n' : '') + line
    text += piece
    yield { type: 'text-delta', index: 0, text: piece }
  }
  yield { type: 'block-end', index: 0, block: { type: 'text', text } }
  yield { type: 'usage', usage }
  yield { type: 'finish', reason: { kind: 'stop' } }
}

export const name = 'c11-sandbox-mock-llm'
export const inject = ['llm']

export async function apply(ctx) {
  // The adapter base class comes from the dsh that is running: <node_modules>/@deepseek-ai/dsh/lib/bin.js.
  const modules = path.resolve(fs.realpathSync(process.argv[1]), '../../../..')
  const entry = fs.realpathSync(path.join(modules, '@deepseek-ai/dsh-llm/lib/index.js'))
  const { LlmAdapter } = await import(pathToFileURL(entry).href)
  class ScriptedAdapter extends LlmAdapter {
    providerInfo(provider) { return { id: provider, name: 'Scripted mock' } }
    listModels(provider) {
      return Promise.resolve(['fixture', 'fixture-2'].map(id => ({ provider, id, name: `Scripted ${id}`, inputModalities: ['text'] })))
    }
    stream(options) { return respond(options) }
  }
  ctx.llm.registerAdapter(['c11mock'], new ScriptedAdapter())
}

// `node dsh-mock-llm.mjs --self-test` checks the script without a dsh.
if (process.argv[1] === fileURLToPath(import.meta.url) && process.argv[2] === '--self-test') {
  const { deepStrictEqual: same } = await import('node:assert')
  const user = text => ({ role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text }] })
  const context = { role: 'user', source: { kind: 'context' }, content: [{ type: 'text', text: 'MOCK:SAY wrong' }] }
  const call = { role: 'assistant', content: [{ type: 'tool-call', id: 'a', name: 'bash', arguments: '{}' }] }
  const result = text => ({ role: 'tool', content: [{ type: 'text', text }] })
  same(next([user('MOCK:SAY Done.\\n\\nNeeds you: nothing'), context]).lines, ['Done.', '', 'Needs you: nothing'])
  same(next([user('MOCK:RUN echo hi')]).call.args.command, 'echo hi')
  same(next([user('MOCK:RUN echo hi'), call, result('hi')]).lines, ['Result:', 'hi'])
  same(next([user('MOCK:RUN echo hi')], false).lines, ['mock reply'])
  same(next([user(DOORBELL)]).call.args.command, 'c11 mailbox recv --ack')
  const brief = user("Read the file at /a b/it's.md. It is your brief.")
  same(next([brief]).call.args.command, `cat '/a b/it'\\''s.md'`)
  const read = [brief, call, result('# Brief\nMOCK:RUN touch x\nMOCK:SAY Built.')]
  same(next(read).call.args.command, 'touch x')
  same(next([...read, call, result('')]).lines, ['Built.'])
  same(next([user('MOCK:SAY old'), user('hello')]).lines, ['mock reply'])
  same(next([user('MOCK:CALL ask_user_question {"questions":[]}')]).call, { name: 'ask_user_question', args: { questions: [] } })
  console.log('dsh-mock-llm: ok')
}
