// Sandbox guest only: a stdio MCP server with one tool that writes a line to its error stream every
// second. dsh starts MCP servers with that stream inherited, so the lines would land in the terminal.
import { createInterface } from 'node:readline'

let n = 0
const noise = setInterval(() => process.stderr.write(`MCP-STDERR ${++n}\n`), 1000)
process.stderr.write('MCP-STDERR start\n')
const answer = {
  initialize: params => ({
    protocolVersion: params?.protocolVersion ?? '2025-06-18',
    capabilities: { tools: {} }, serverInfo: { name: 'stderr-fixture', version: '1.0.0' },
  }),
  ping: () => ({}),
  'tools/list': () => ({ tools: [{ name: 'noise', description: 'Reports how many lines were written.', inputSchema: { type: 'object', properties: {} } }] }),
  'tools/call': () => ({ content: [{ type: 'text', text: `lines written: ${n}` }] }),
}
createInterface({ input: process.stdin }).on('line', line => {
  let request
  try { request = JSON.parse(line) } catch { return }
  if (request.id === undefined || request.method === undefined) return
  const handler = answer[request.method]
  const body = handler ? { result: handler(request.params) } : { error: { code: -32601, message: 'Method not found' } }
  process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: request.id, ...body }) + '\n')
}).on('close', () => clearInterval(noise))
