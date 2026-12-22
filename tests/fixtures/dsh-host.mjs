// Stands in for dsh around Resources/bin/dsh-c11.mjs on a real terminal: it stops on SIGTERM after a
// slow flush, exits 1 on an error nobody handled (as dsh does), and has no session to talk to.
import fs from 'node:fs'
const [, , plugin, result] = process.argv
let dispose = () => {}
const fail = error => { fs.writeFileSync(result, `fatal: ${error.message}`); process.exit(1) }
process.on('uncaughtException', fail)
process.on('unhandledRejection', fail)
process.on('SIGTERM', () => {
  dispose()
  setTimeout(() => { fs.writeFileSync(result, 'flushed'); process.exit(0) }, 400)
})
const agent = { id: 'session-new', status: 'idle', session: { id: 'session-new', header: {} } }
const ctx = {
  on() {}, inject() {}, get() {}, effect: start => { dispose = start() },
  sessionController: { create: async () => ({ sessionId: 'session-new' }), resolveAgent: async () => ({ agent }) },
}
;(await import(plugin)).apply(ctx)
setInterval(() => {}, 1000)
