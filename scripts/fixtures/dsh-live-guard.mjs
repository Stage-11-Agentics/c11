// Sandbox guest only, kind dsh-live. The dsh process may reach this machine and openrouter.ai, and
// openrouter.ai only through the pinned fetch below. (As with the loopback guard, a program its shell
// tool starts is not covered.)
//
// The pin is here because dsh's provider settings have no place for OpenRouter's routing object: its
// adapter refuses the field. Every request goes out with PROVIDER, whatever it carried before, and a
// request this file can't pin is not sent.
import { AsyncLocalStorage } from 'node:async_hooks'
import { appendFileSync } from 'node:fs'
import net from 'node:net'

const HOST = 'openrouter.ai'
export const PROVIDER = { only: ['fireworks', 'baseten', 'together'], allow_fallbacks: false, data_collection: 'deny', zdr: true }

const direct = net.Socket.prototype.connect
await import('./dsh-loopback-guard.mjs')
const localOnly = net.Socket.prototype.connect
const pinned = new AsyncLocalStorage()
net.Socket.prototype.connect = function (...args) {
  const to = Array.isArray(args[0]) ? args[0][0] : args[0]
  const allowed = pinned.getStore() === true && typeof to === 'object' && to?.host === HOST && Number(to.port) === 443
  return (allowed ? direct : localOnly).apply(this, args)
}

function refuse(why) {
  try { appendFileSync(`${process.env.HOME}/c11-sandbox/agents/dsh/refused.log`, `${HOST}: ${why}\n`) } catch { /* a record only */ }
  throw new Error(`sandbox guard: refused a request to ${HOST}: ${why}`)
}

/** The request's options with the provider pin in its body, or a refusal. */
function pin(url, init) {
  if (url.protocol !== 'https:' || url.port || url.pathname !== '/api/v1/chat/completions' || init?.method?.toUpperCase() !== 'POST') refuse('not a chat completion')
  if (typeof init.body !== 'string') refuse('unreadable body')
  let body
  try { body = JSON.parse(init.body) } catch { refuse('unreadable body') }
  // A plain DeepSeek id: no ":variant" suffix and no fallback list, each of which is routing of its own.
  if (!/^deepseek\/[\w.-]+$/.test(body?.model ?? '')) refuse('not a DeepSeek model')
  if (body.models !== undefined || body.route !== undefined || body.plugins !== undefined) refuse('it carries other routing')
  const headers = new Headers(init.headers)
  headers.delete('content-length')
  return { ...init, headers, redirect: 'error', body: JSON.stringify({ ...body, provider: PROVIDER }) }
}

const send = globalThis.fetch
globalThis.fetch = async function (input, init) {
  const url = new URL(input instanceof Request ? input.url : input)
  // Any other host is the connection guard's to refuse.
  if (url.hostname !== HOST) return send(input, init)
  if (input instanceof Request) refuse('unreadable body')
  const options = pin(url, init)
  return pinned.run(true, () => send(url, options))
}
