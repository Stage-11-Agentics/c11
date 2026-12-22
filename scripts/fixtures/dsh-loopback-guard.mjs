// Sandbox guest only: the dsh process may connect to its own machine and nothing else (a
// program its shell tool starts is not covered; the scripted model starts none). Any other TCP
// connection fails at once and its host is added to $HOME/c11-sandbox/agents/dsh/refused.log.
import { appendFileSync } from 'node:fs'
import net from 'node:net'

const local = host => !host || /^(localhost|127(\.\d+){3}|::1|::|0\.0\.0\.0)$/i.test(String(host).replace(/^\[|\]$|\.$/g, ''))
const connect = net.Socket.prototype.connect
net.Socket.prototype.connect = function (...args) {
  const first = Array.isArray(args[0]) ? args[0][0] : args[0]
  const second = Array.isArray(args[0]) ? args[0][1] : args[1]
  const byPath = typeof first === 'object' ? Boolean(first?.path) : typeof first === 'string' && Number.isNaN(Number(first))
  const host = typeof first === 'object' ? first?.host : typeof second === 'string' ? second : undefined
  if (byPath || local(host)) return connect.apply(this, args)
  try { appendFileSync(`${process.env.HOME}/c11-sandbox/agents/dsh/refused.log`, `${host}\n`) } catch { /* a record only */ }
  process.nextTick(() => this.destroy(Object.assign(new Error(`sandbox guard: refused ${host}`), { code: 'ECONNREFUSED' })))
  return this
}
