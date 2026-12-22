// Reads DeepSeek Harness (dsh) session logs for `c11 usage`, which has no zstd decoder of its own.
//
//   node dsh-usage.mjs --root <dsh home>/sessions [--since-ms <epoch ms>]
//
// Prints one JSON object per line: token counts, session ids, model and provider names, and times.
// It never prints a message, a tool call, a path or an error's text, and it writes nothing.
//   {"k":"usage","s":session,"t":ms|null,"n":"message|attempt|compaction","p":provider,"m":model,
//    "u":[uncached input, output, cache read, cache write, reasoning],"x":1 when the owner is unknown}
//   {"k":"unrecorded","t":ms|null,"n":kind}   a model call dsh logged without its token counts
//   {"k":"count","n":name,"v":number}  {"k":"gap","n":name}  {"k":"done"}
// Exit 3: this Node has no zstd. A run without a final "done" line is incomplete.
//
// What dsh writes, from its published source:
// - A session folder holds one log per format generation. A newer generation is a rewrite of the
//   older one, so only the highest counts.
// - `assistant/message` carries its step's usage. A failed, retried or cancelled attempt is an
//   `assistant/attempt`, whose usage is only inside its stream. `compaction/summary` carries its own.
//   Formats 0 and 1 log every stream chunk as a row instead, so a failed attempt is a usage chunk
//   that no message follows.
// - A fork, side conversation or rewind starts with a copy of its source's events, up to the last
//   `session/end-seed {inherited: true}` (formats 0 and 1: the header's `seedLength`).
// - A subagent has its own log. Its header says `origin: "subagent"` and names its parent.
import fs from 'node:fs'
import path from 'node:path'
import * as zlib from 'node:zlib'

const NEWEST_KNOWN_FORMAT = 4
const MAX_LINE_BYTES = 64 * 1024 * 1024
const LOG_NAME = /^session(?:\.v([1-9][0-9]*))?\.jsonl(\.zstd)?$/
const LEADING_TYPE = /^\{"type":"([^"\\]{1,80})"/
const RELEVANT = new Set([
  'session', 'session/end-seed', 'request/context', 'request/header', 'step/end', 'turn/end',
  'assistant/message', 'assistant/attempt', 'assistant/chunk',
  'text-chunks', 'reasoning-chunks', 'tool-call-chunks',
  'compaction/summary', 'compaction/end', 'session/title-llm-request', 'web/deepseek-search-llm-request',
])

let buffered = ''
function flush() {
  let bytes = Buffer.from(buffered)
  buffered = ''
  while (bytes.length > 0) {
    try { bytes = bytes.subarray(fs.writeSync(1, bytes)) } catch (error) {
      if (error.code === 'EAGAIN') continue
      process.exit(1)
    }
  }
}
function emit(row) {
  buffered += JSON.stringify(row) + '\n'
  if (buffered.length > 65536) flush()
}
const gaps = new Set()
const gap = name => { if (!gaps.has(name)) { gaps.add(name); emit({ k: 'gap', n: name }) } }
const counts = new Map()
const count = (name, by = 1) => counts.set(name, (counts.get(name) ?? 0) + by)

const text = value => typeof value === 'string' && value !== '' ? value : undefined
const time = value => Number.isSafeInteger(value) && value >= 0 ? value : null

/** dsh's counts are disjoint: `inputTokens` is already the uncached part. */
function tokens(usage) {
  if (usage === undefined || usage === null) return undefined
  const values = [usage.inputTokens, usage.outputTokens, usage.cacheReadTokens ?? 0,
    usage.cacheWriteTokens ?? 0, usage.reasoningTokens ?? 0]
  if (values.every(value => Number.isSafeInteger(value) && value >= 0)) return values
  gap('dsh_usage_malformed')
  return undefined
}

function streamUsage(stream) {
  if (!Array.isArray(stream)) return undefined
  return stream.findLast(record => record?.type === 'chunk' && record.chunk?.type === 'usage')
}

/** Where the zstd frame at `at` ends, `undefined` when the bytes stop first, or -1 when it is no frame. */
function frameEnd(bytes, at) {
  const has = length => at + length <= bytes.length
  if (!has(5)) return undefined
  if (bytes.readUInt32LE(at) !== 0xFD2FB528) return -1
  const descriptor = bytes[at + 4]
  const single = (descriptor & 0x20) !== 0, sizeFlag = descriptor >>> 6
  at += 5 + (single ? 0 : 1) + [0, 1, 2, 4][descriptor & 3] + (sizeFlag === 0 ? Number(single) : 1 << sizeFlag)
  for (let last = false; !last;) {
    if (!has(3)) return undefined
    const block = bytes.readUIntLE(at, 3), kind = (block >>> 1) & 3
    if (kind === 3) return -1
    last = (block & 1) === 1
    at += 3 + (kind === 1 ? 1 : block >>> 3)
  }
  if ((descriptor & 4) !== 0) at += 4
  return has(0) ? at : undefined
}

/**
 * The log's plaintext in pieces. dsh writes one frame for the header and one for each batch, and an
 * append cut short leaves a torn last frame. Decoding frame by frame keeps all that came before it.
 */
async function* pieces(file, report, headerOnly) {
  if (!file.zstd) {
    yield* fs.createReadStream(file.path)
    return
  }
  const bytes = headerOnly ? await firstBytes(file.path) : fs.readFileSync(file.path)
  for (let at = 0; at < bytes.length;) {
    const end = frameEnd(bytes, at)
    if (end === undefined) {
      report('dsh_final_record_torn')
      try { yield zlib.zstdDecompressSync(bytes.subarray(at), { finishFlush: zlib.constants.ZSTD_e_flush }) } catch {}
      return
    }
    let plain
    try { if (end !== -1) plain = zlib.zstdDecompressSync(bytes.subarray(at, end)) } catch {}
    if (plain === undefined) { report('dsh_file_corrupt'); return }
    yield plain
    at = end
  }
}

async function firstBytes(name) {
  for await (const chunk of fs.createReadStream(name, { end: 65535 })) return chunk
  return Buffer.alloc(0)
}

/** Yields each complete line as bytes. Only a line that its newline ends is a record. */
async function* lines(file, report, headerOnly = false) {
  let parts = [], size = 0, dropping = false
  try {
    for await (const piece of pieces(file, report, headerOnly)) {
      let from = 0
      for (let end = piece.indexOf(10); end !== -1; end = piece.indexOf(10, from)) {
        const rest = piece.subarray(from, end)
        from = end + 1
        const line = dropping || size + rest.length > MAX_LINE_BYTES ? undefined : Buffer.concat([...parts, rest])
        parts = []; size = 0; dropping = false
        if (line === undefined) report('dsh_line_oversized')
        else yield line
      }
      if (from < piece.length && !dropping) {
        parts.push(piece.subarray(from))
        size += piece.length - from
        if (size > MAX_LINE_BYTES) { dropping = true; parts = []; size = 0 }
      }
    }
    if (size > 0 || dropping) report('dsh_final_record_torn')
  } catch {
    report('dsh_file_unreadable')
  }
}

function parse(line) {
  const type = LEADING_TYPE.exec(line.toString('latin1', 0, 100))?.[1]
  if (type !== undefined && !RELEVANT.has(type)) return undefined
  try {
    const row = JSON.parse(line.toString('utf8'))
    if (row !== null && typeof row === 'object' && !Array.isArray(row)) return row
  } catch {}
  gap('dsh_line_malformed')
  return undefined
}

function directories(folder) {
  try {
    return fs.readdirSync(folder, { withFileTypes: true }).filter(entry => entry.isDirectory())
      .map(entry => path.join(folder, entry.name)).sort()
  } catch {
    gap('dsh_folder_unreadable')
    return []
  }
}

/** The highest generation in one session folder. */
function newestLog(folder) {
  let names
  try { names = fs.readdirSync(folder) } catch { gap('dsh_folder_unreadable'); return undefined }
  let best
  for (const name of names) {
    const match = LOG_NAME.exec(name)
    if (match === null) continue
    const log = { path: path.join(folder, name), version: Number(match[1] ?? 0), zstd: match[2] !== undefined }
    if (best === undefined || log.version > best.version) best = log
    else if (log.version === best.version) {
      gap('dsh_generation_stored_twice')
      if (log.zstd) best = log
    }
  }
  return best
}

async function readHeader(file) {
  for await (const line of lines(file, () => {}, true)) {
    let header
    try { header = JSON.parse(line.toString('utf8')) } catch { return undefined }
    if (header?.type !== 'session' || text(header.id) === undefined) return undefined
    return {
      id: header.id, version: header.version, parent: text(header.parentSession), origin: header.origin,
      seedLength: header.seedLength, seeded: header.isSeeded === true || header.seedLength !== undefined,
    }
  }
  return undefined
}

/** One log's calls, in order, each marked as this session's own or copied from its source. */
async function readCalls(file) {
  const calls = []
  const legacy = file.header.version < 2
  let route = {}, cut, open
  const summarized = new Set()
  const add = (row, n, u, extra) => calls.push({ q: row.seq, t: time(row.time), n, u, ...extra })
  const attempt = (row, turn, step, u) => add(row, 'attempt', u, { ...route, id: `${turn}/${step}` })
  // Formats 0 and 1: `open` is the attempt whose chunks are arriving.
  const settle = () => {
    if (open !== undefined) attempt(open.usageRow ?? open.row, open.turn, open.step, open.u)
    open = undefined
  }
  const chunkArrived = (row, turn, step) => {
    if (open !== undefined && (open.turn !== turn || open.step !== step || open.usageRow !== undefined)) settle()
    open ??= { row: { seq: row.seq ?? row.seq0, time: row.time ?? row.time0 }, turn, step }
  }
  for await (const line of lines(file, gap)) {
    const row = parse(line)
    if (row === undefined) continue
    const data = row.data ?? {}
    switch (row.type) {
      case 'session/end-seed':
        if (data.inherited === true) cut = row.seq
        break
      case 'request/context':
        route = { p: text(data.provider), m: text(data.model) }
        break
      case 'request/header': {
        const config = data.header?.config
        if (text(config?.model) !== undefined) route = { p: text(config.provider), m: config.model }
        break
      }
      case 'text-chunks': case 'reasoning-chunks': case 'tool-call-chunks':
        chunkArrived(row, data.turn, data.step)
        break
      case 'assistant/chunk': {
        const chunk = data.chunk ?? {}
        if (chunk.type === 'usage') {
          if (open !== undefined && (open.turn !== data.turn || open.step !== data.step)) settle()
          open ??= { row, turn: data.turn, step: data.step }
          open.usageRow = row
          open.u = tokens(chunk.usage)
        } else if (chunk.type === 'finish') {
          open ??= { row, turn: data.turn, step: data.step }
          if (chunk.reason?.kind === 'error' || chunk.reason?.kind === 'aborted') settle()
        } else chunkArrived(row, data.turn, data.step)
        break
      }
      case 'step/end': case 'turn/end':
        settle()
        break
      case 'assistant/message': {
        const source = data.message?.source
        const u = tokens(data.usage ?? streamUsage(data.stream)?.chunk.usage) ?? open?.u
        open = undefined
        add(row, 'message', u, {
          p: text(source?.provider) ?? route.p, m: text(source?.model) ?? route.m, id: `${data.turn}/${data.step}`,
        })
        break
      }
      case 'assistant/attempt': {
        const record = streamUsage(data.stream)
        attempt({ seq: row.seq, time: record?.time ?? row.time }, data.turn, data.step, tokens(record?.chunk.usage))
        break
      }
      case 'compaction/summary':
        // A summary with neither usage nor this mark came from a template, not a model call.
        if (data.usage !== undefined || data.llmStreamCall === true) {
          summarized.add(data.compactionId)
          add(row, 'compaction', tokens(data.usage), { p: text(data.provider), m: text(data.model), id: data.compactionId })
        }
        break
      case 'compaction/end':
        // The call is already counted when it was the commit after the summary that failed.
        if (data.error !== undefined && !summarized.has(data.compactionId)) add(row, 'compaction', undefined, { id: data.compactionId })
        break
      case 'session/title-llm-request':
        add(row, 'title', undefined, {})
        break
      case 'web/deepseek-search-llm-request':
        add(row, 'web_search', undefined, {})
        break
    }
  }
  settle()
  if (!file.header.seeded) cut = 0
  else if (legacy) cut = file.header.seedLength
  if (!Number.isSafeInteger(cut)) {
    // A copy whose end is not marked: treat all of it as copied, so nothing is counted twice.
    if (calls.length > 0) gap('dsh_copied_history_end_unknown')
    cut = Infinity
  }
  for (const call of calls) call.copied = call.q < cut
  return calls
}

async function main() {
  const args = process.argv.slice(2)
  const option = name => { const at = args.indexOf(name); return at === -1 ? undefined : args[at + 1] }
  const root = option('--root')
  if (root === undefined) process.exit(2)
  if (typeof zlib.zstdDecompressSync !== 'function') process.exit(3)
  const since = Number(option('--since-ms') ?? 0)

  const files = [], sessions = new Map()
  for (const project of directories(root)) {
    for (const folder of directories(project)) {
      const file = newestLog(folder)
      if (file === undefined) continue
      file.header = await readHeader(file)
      if (file.header === undefined) { gap('dsh_file_unreadable'); count('dsh_files_unreadable'); continue }
      if (!(file.header.version <= NEWEST_KNOWN_FORMAT)) gap('dsh_format_unrecognized')
      files.push(file)
      const known = sessions.get(file.header.id)
      if (known === undefined) sessions.set(file.header.id, { ...file.header, logs: 1 })
      else known.logs += 1
    }
  }

  /** A subagent's work belongs to the panel of the session at the top of its chain. */
  const owner = (id) => {
    const seen = new Set()
    for (;;) {
      const header = sessions.get(id)
      if (header === undefined) { gap('dsh_parent_session_missing'); return id }
      if (header.origin !== 'subagent' || header.parent === undefined || seen.has(id)) return id
      seen.add(id)
      id = header.parent
    }
  }
  const usageRow = (session, call) => ({
    k: 'usage', s: session, t: call.t, n: call.n, p: call.p ?? 'unknown', m: call.m ?? 'unknown', u: call.u,
  })
  // Copying keeps an event's time and data but a format upgrade renumbers it, so `seq` is no identity.
  const identity = call => JSON.stringify([call.t, call.n, call.id, call.m, call.u])

  const own = new Set(), copied = new Map(), stored = new Set()
  for (const file of files) {
    const { id } = file.header
    try {
      if (fs.statSync(file.path).mtimeMs < since) {
        count('dsh_files_before_since_skipped'); gap('dsh_file_mtime_filter_applied')
        continue
      }
    } catch { gap('dsh_file_unreadable'); count('dsh_files_unreadable'); continue }
    count('dsh_files_read')
    if (file.header.origin === 'subagent') count('dsh_subagent_files_read')
    const session = owner(id)
    for (const call of await readCalls(file)) {
      if (call.t !== null && call.t < since) continue
      const key = identity(call)
      if (call.copied) {
        if (call.u !== undefined) { count('dsh_copied_calls'); copied.set(key, call) }
        continue
      }
      if (sessions.get(id).logs > 1) {
        const place = JSON.stringify([id, call.q, key])
        if (stored.has(place)) { count('dsh_session_stored_twice_calls'); continue }
        stored.add(place)
      }
      if (call.u === undefined) { emit({ k: 'unrecorded', t: call.t, n: call.n }); continue }
      own.add(key)
      emit(usageRow(session, call))
    }
  }
  // A copy whose original is gone is the only record of that call: count it once, owner unknown.
  for (const [key, call] of copied) {
    if (own.has(key)) continue
    gap('dsh_copied_usage_source_missing')
    count('dsh_copied_calls_without_source')
    emit({ ...usageRow('unknown', call), x: 1 })
  }
  for (const [n, v] of counts) emit({ k: 'count', n, v })
  emit({ k: 'done' })
  flush()
}

await main()
