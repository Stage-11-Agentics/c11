// Resources/bin/dsh-usage.mjs against synthetic dsh session logs. No dsh, no network, no real transcript.
// Run: node tests/test_dsh_usage.mjs
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import * as zlib from 'node:zlib'

assert.equal(typeof zlib.zstdCompressSync, 'function', `Node ${process.version} has no zstd; dsh logs need Node 22.15 or later`)
const reader = path.join(path.dirname(path.dirname(fileURLToPath(import.meta.url))), 'Resources/bin/dsh-usage.mjs')
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'c11-dsh-usage-'))
process.on('exit', () => fs.rmSync(temp, { recursive: true, force: true }))

const SECRET = 'PRIVATE-TEXT'
const checksum = { params: { [zlib.constants.ZSTD_c_checksumFlag]: 1 } }
const frame = rows => zlib.zstdCompressSync(rows.map(row => JSON.stringify(row) + '\n').join(''), checksum)
let clock = 1_800_000_000_000
const tick = () => (clock += 1000)
const usage = (inputTokens, outputTokens, more = {}) => ({ inputTokens, outputTokens, ...more })
const header = (id, more = {}) => ({ type: 'session', version: 4, id, createdAt: clock, isSeeded: false, delegationDepth: 0, cwd: `/${SECRET}`, ...more })
/** Gives events their seq and a time, as Session.append does. */
const log = (events, from = 0) => events.map(([type, data], i) => ({ type, seq: from + i, time: tick(), data }))
const chunk = value => ({ type: 'chunk', time: tick(), chunk: value })
const message = (step, u, model = 'model-a') => ['assistant/message', {
  turn: 0, step, message: { role: 'assistant', content: [{ type: 'text', text: SECRET }], source: { provider: 'maker', model } },
  stream: [{ type: 'text-chunks', time0: clock, index: 0, dt: [], texts: [SECRET] }, ...u ? [chunk({ type: 'usage', usage: u })] : []],
  ...u ? { usage: u } : {},
}]
const attempt = (step, u) => ['assistant/attempt', { turn: 0, step, stream: [
  ...u ? [chunk({ type: 'usage', usage: usage(1, 1) }), chunk({ type: 'usage', usage: u })] : [],
  chunk({ type: 'finish', reason: { kind: 'error', failure: { message: SECRET } } }),
] }]
const route = model => ['request/context', { provider: 'maker', model }]

let roots = 0
const newRoot = () => { const root = path.join(temp, `root-${++roots}`); fs.mkdirSync(root); return root }
function store(root, id, head, rows, { name = 'session.v4.jsonl.zstd', project = '--w--', cut = 0, frames = 3 } = {}) {
  const folder = path.join(root, project, id)
  fs.mkdirSync(folder, { recursive: true })
  const file = path.join(folder, name)
  if (!name.endsWith('.zstd')) {
    const body = [head, ...rows].map(row => JSON.stringify(row) + '\n').join('')
    fs.writeFileSync(file, body.slice(0, body.length - cut))
    return file
  }
  const batches = [[head]]
  for (let i = 0; i < rows.length; i += frames) batches.push(rows.slice(i, i + frames))
  const bytes = Buffer.concat(batches.map(frame))
  fs.writeFileSync(file, bytes.subarray(0, bytes.length - cut))
  return file
}
function read(root, ...args) {
  const run = spawnSync(process.execPath, [reader, '--root', root, ...args], { encoding: 'utf8', timeout: 20_000 })
  assert.equal(run.status, 0, run.stderr)
  assert.equal(run.stderr, '')
  assert.ok(!run.stdout.includes(SECRET) && !run.stdout.includes(temp), 'only counts, ids, models and times leave the reader')
  const out = run.stdout.trim().split('\n').map(line => JSON.parse(line))
  assert.equal(out.at(-1).k, 'done')
  const pick = k => out.filter(row => row.k === k)
  return {
    usage: pick('usage'), unrecorded: pick('unrecorded').map(row => row.n).sort(), gaps: pick('gap').map(row => row.n).sort(),
    counts: Object.fromEntries(pick('count').map(row => [row.n, row.v])),
    input: pick('usage').map(row => row.u[0]).sort((a, b) => a - b),
  }
}
const tests = {
  // tests/test_cli_activity_analysis.py feeds this same output to `c11 usage` in place of a node.
  'prints exactly the rows c11 usage is tested with'() {
    const fixture = path.join(path.dirname(fileURLToPath(import.meta.url)), 'fixtures/dsh-usage')
    const root = path.join(fixture, 'sessions')
    read(root)
    const run = spawnSync(process.execPath, [reader, '--root', root], { encoding: 'utf8', timeout: 20_000 })
    assert.equal(run.stdout, fs.readFileSync(path.join(fixture, 'reader-output.ndjson'), 'utf8'))
  },
  'counts messages, failed attempts and compaction once each, in dsh\'s disjoint counts'() {
    const root = newRoot()
    const rows = log([
      route('model-a'), attempt(0, usage(7, 2)), attempt(0), message(0, usage(100, 40, { cacheReadTokens: 900, cacheWriteTokens: 5, reasoningTokens: 30 })),
      ['compaction/summary', { compactionId: 'c1', summary: [{ type: 'text', text: SECRET }], provider: 'maker', model: 'model-b', usage: usage(50, 5), llmStreamCall: true }],
      ['compaction/summary', { compactionId: 'c2', summary: [], provider: 'none', model: 'template' }],
      ['compaction/end', { compactionId: 'c1', error: 'the commit failed' }], ['compaction/end', { compactionId: 'c3', error: 'the call failed' }],
      ['tool/result', { turn: 0, step: 0, message: { content: `"usage" ${SECRET}` } }], message(1),
      ['session/title-llm-request', { system: SECRET }], ['web/deepseek-search-llm-request', { query: SECRET }],
    ])
    store(root, 's1', header('s1'), rows)
    const got = read(root)
    assert.deepEqual(got.usage.map(row => [row.s, row.n, row.p, row.m, row.u]), [
      ['s1', 'attempt', 'maker', 'model-a', [7, 2, 0, 0, 0]],
      ['s1', 'message', 'maker', 'model-a', [100, 40, 900, 5, 30]],
      ['s1', 'compaction', 'maker', 'model-b', [50, 5, 0, 0, 0]],
    ])
    assert.equal(got.usage[1].t, rows[3].time)
    assert.deepEqual(got.unrecorded, ['attempt', 'compaction', 'message', 'title', 'web_search'])
    assert.deepEqual(got.gaps, [])
  },
  'reads only the highest generation, by number, in either encoding'() {
    const root = newRoot()
    store(root, 's1', header('s1', { version: 3 }), log([message(0, usage(1, 1))]), { name: 'session.v3.jsonl.zstd' })
    store(root, 's1', header('s1', { version: 10 }), log([message(0, usage(10, 1))]), { name: 'session.v10.jsonl.zstd' })
    store(root, 's1', header('s1'), log([message(0, usage(99, 1))]), { name: 'session.v11.jsonl.zstd.tmp' })
    store(root, 's2', header('s2'), log([message(0, usage(20, 1))]), { name: 'session.v4.jsonl', project: '_no-cwd' })
    const got = read(root)
    assert.deepEqual(got.input, [10, 20])
    assert.deepEqual(got.gaps, ['dsh_format_unrecognized'])
  },
  'counts copied history once, across nested forks and a format upgrade'() {
    const root = newRoot()
    const parent = log([route('model-a'), attempt(0, usage(3, 1)), message(0, usage(100, 1)), message(1, usage(200, 1))])
    store(root, 'parent', header('parent'), parent)
    const inherited = parent.slice(0, 3)
    const marker = seq => ({ type: 'session/end-seed', seq, time: tick(), data: { inherited: true } })
    const child = [...inherited, marker(3), ...log([message(1, usage(300, 1))], 4)]
    store(root, 'child', header('child', { isSeeded: true }), child)
    // The grandchild's copy was renumbered by an upgrade.
    const shifted = child.map(row => ({ ...row, seq: row.seq + 10 }))
    store(root, 'grandchild', header('grandchild', { isSeeded: true, origin: 'side', parentSession: 'child' }),
      [...log(Array(10).fill(['turn/start', {}])), ...shifted, marker(15), ...log([message(2, usage(400, 1))], 16)])
    const got = read(root)
    assert.deepEqual(got.input, [3, 100, 200, 300, 400])
    assert.deepEqual(got.usage.map(row => row.s).sort(), ['child', 'grandchild', 'parent', 'parent', 'parent'])
    assert.equal(got.counts.dsh_copied_calls, 5)
    assert.deepEqual(got.gaps, [])
    fs.rmSync(path.join(root, '--w--', 'parent'), { recursive: true })
    const orphaned = read(root)
    assert.deepEqual(orphaned.input, [3, 100, 300, 400])
    assert.deepEqual(orphaned.usage.filter(row => row.x === 1).map(row => row.u[0]), [3, 100])
    assert.deepEqual(orphaned.gaps, ['dsh_copied_usage_source_missing'])
  },
  'gives a subagent\'s work to the session at the top of its chain'() {
    const root = newRoot()
    const child = (id, parentSession) => header(id, { origin: 'subagent', parentSession, delegationDepth: 1 })
    store(root, 'root', header('root', { origin: 'rewind', parentSession: 'archived' }), log([message(0, usage(1, 1))]))
    store(root, 'a', child('a', 'root'), log([message(0, usage(2, 1))]))
    store(root, 'b', child('b', 'a'), log([message(0, usage(3, 1))]), { project: '--other--' })
    assert.deepEqual(read(root).usage.map(row => row.s), ['root', 'root', 'root'])
    store(root, 'c', child('c', 'lost'), log([message(0, usage(4, 1))]))
    store(root, 'loop', child('loop', 'loop'), log([message(0, usage(5, 1))]))
    const got = read(root)
    assert.deepEqual(Object.fromEntries(got.usage.map(row => [row.u[0], row.s])), { 1: 'root', 2: 'root', 3: 'root', 4: 'lost', 5: 'loop' })
    assert.deepEqual(got.gaps, ['dsh_parent_session_missing'])
  },
  'formats 0 and 1: a usage chunk counts only when no message carries it'() {
    const root = newRoot()
    const piece = (step, value) => ['assistant/chunk', { turn: 0, step, chunk: value }]
    const used = u => ({ type: 'usage', usage: u })
    const finish = kind => ({ type: 'finish', reason: { kind } })
    const plain = (step, u) => { const [type, { stream, ...data }] = message(step, u); return [type, data] }
    const rows = log([
      ['request/header', { header: { config: { provider: 'maker', model: 'model-old' } } }],
      piece(0, { type: 'block-start' }), piece(0, used(usage(5, 1))), piece(0, finish('error')),
      // A refusal ends after its usage, with no finish; the retry follows in the same step.
      piece(0, { type: 'block-start' }), piece(0, used(usage(6, 1))),
      piece(0, { type: 'block-start' }), piece(0, used(usage(70, 1))), piece(0, finish('stop')), plain(0, usage(70, 1)),
      ['step/end', { turn: 0, step: 0 }],
      piece(1, { type: 'block-start' }), ['turn/end', { turn: 0 }],
    ])
    const old = (id, more) => { const { isSeeded, ...rest } = header(id, { version: 1, ...more }); return rest }
    store(root, 'old', old('old'), rows, { name: 'session.v1.jsonl.zstd' })
    store(root, 'fork', old('fork', { seedLength: rows.length }), [...rows, ...log([plain(2, usage(80, 1))], rows.length)], { name: 'session.jsonl' })
    const got = read(root)
    assert.deepEqual(got.usage.map(row => [row.s, row.n, row.m, row.u[0]]).sort((a, b) => a[3] - b[3]), [
      ['old', 'attempt', 'model-old', 5], ['old', 'attempt', 'model-old', 6], ['old', 'message', 'model-a', 70], ['fork', 'message', 'model-a', 80],
    ])
    assert.deepEqual(got.unrecorded, ['attempt'])
    assert.deepEqual(got.gaps, [])
  },
  'keeps every whole record before a torn tail, and names damage'() {
    const rows = () => log([message(0, usage(1, 1)), message(1, usage(2, 1)), message(2, usage(3, 1))])
    for (const name of ['session.v4.jsonl.zstd', 'session.v4.jsonl']) {
      const root = newRoot()
      store(root, 's', header('s'), rows(), { name, cut: 9, frames: 1 })
      const got = read(root)
      assert.deepEqual([got.input, got.gaps], [[1, 2], ['dsh_final_record_torn']], name)
    }
    const root = newRoot()
    fs.appendFileSync(store(root, 'junk', header('junk'), rows()), 'not a frame')
    assert.deepEqual([read(root).input, read(root).gaps], [[1, 2, 3], ['dsh_file_corrupt']])
    const flipped = newRoot()
    const file = store(flipped, 'flip', header('flip'), rows(), { frames: 1 })
    const bytes = fs.readFileSync(file)
    bytes[bytes.length - 1] ^= 0xff
    fs.writeFileSync(file, bytes)
    assert.deepEqual([read(flipped).input, read(flipped).gaps], [[1, 2], ['dsh_file_corrupt']])
    if (process.getuid() !== 0) {
      const locked = newRoot()
      fs.chmodSync(store(locked, 'l', header('l'), rows()), 0)
      assert.deepEqual([read(locked).usage, read(locked).gaps], [[], ['dsh_file_unreadable']])
    }
    const headless = newRoot()
    fs.writeFileSync(store(headless, 'h', header('h'), []), 'nothing here')
    assert.deepEqual([read(headless).gaps, read(headless).counts.dsh_files_unreadable], [['dsh_file_unreadable'], 1])
    const odd = newRoot()
    store(odd, 'odd', header('odd'), log([message(0, usage(-4, 1)), message(1, usage(8, 1))]))
    assert.deepEqual([read(odd).input, read(odd).unrecorded, read(odd).gaps], [[8], ['message'], ['dsh_usage_malformed']])
  },
  'skips logs untouched since the window opened, but still follows their lineage'() {
    const root = newRoot()
    const oldRow = log([message(0, usage(1, 1))])
    const since = tick()
    const file = store(root, 'root', header('root'), oldRow)
    fs.utimesSync(file, new Date(since - 60_000), new Date(since - 60_000))
    const kid = store(root, 'kid', header('kid', { origin: 'subagent', parentSession: 'root' }), log([message(0, usage(2, 1))]))
    fs.utimesSync(kid, new Date(since + 60_000), new Date(since + 60_000))
    const got = read(root, '--since-ms', String(since))
    assert.deepEqual(got.usage.map(row => [row.s, row.u[0]]), [['root', 2]])
    assert.equal(got.counts.dsh_files_before_since_skipped, 1)
    assert.deepEqual(got.gaps, ['dsh_file_mtime_filter_applied'])
  },
  'counts a session stored in two folders once, and reads a long log through many frames'() {
    const root = newRoot()
    const rows = log(Array.from({ length: 3000 }, (_, i) => message(i, usage(1, 1))))
    store(root, 's', header('s'), rows, { frames: 7 })
    store(root, 's', header('s'), rows, { frames: 1000, project: '--moved--' })
    const got = read(root)
    assert.equal(got.usage.length, 3000)
    assert.equal(got.counts.dsh_session_stored_twice_calls, 3000)
  },
  'an empty root is empty, and an unreadable one is a gap'() {
    assert.deepEqual([read(newRoot()).usage, read(newRoot()).gaps], [[], []])
    assert.deepEqual(read(path.join(temp, 'absent')).gaps, ['dsh_folder_unreadable'])
  },
}
for (const [name, test] of Object.entries(tests)) {
  test()
  console.log(`ok - ${name}`)
}
