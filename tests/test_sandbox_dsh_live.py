#!/usr/bin/env python3
"""The sandbox kinds dsh and dsh-live, on stand-ins: no guest, no network, no real key, and no dsh.

- the live guard: which connections it allows, and the provider pin on every request it sends;
- `sandbox-agent.sh stage`: one key, on SSH stdin only, one mode 600 file, wiped and searched for;
- `fixtures/dsh-stage.sh`: the host never runs dsh or a package script.

The guest is a folder: a stand-in `ssh` runs each guest script here with /usr/local and /Users/admin
moved under it and sudo dropped. macOS only (the scripts are zsh and BSD tools).
"""
import hashlib
import json
import os
import pathlib
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parents[1]
FIXTURES = REPO / "scripts" / "fixtures"
AGENT = REPO / "scripts" / "sandbox-agent.sh"
DUMMY = "sk-or-v1-dummy-value-for-a-test-0123456789"
NODE_NAME = "node-v26.15.1-darwin-arm64"

# Runs in a real Node. Connections to openrouter.ai land on a local TLS server; the guard is unchanged.
GUARD = r'''
import assert from 'node:assert/strict'
import fs from 'node:fs'
import https from 'node:https'
import net from 'node:net'
import tls from 'node:tls'
const [dir, fixtures] = process.argv.slice(2)
const seen = []
let closeNext = false
const server = https.createServer({ key: fs.readFileSync(`${dir}/key.pem`), cert: fs.readFileSync(`${dir}/cert.pem`) }, (req, res) => {
  let text = ''
  req.on('data', d => { text += d }).on('end', () => {
    seen.push({ url: req.url, auth: req.headers.authorization, length: Number(req.headers['content-length']), size: Buffer.byteLength(text), body: JSON.parse(text) })
    if (closeNext) res.setHeader('connection', 'close')
    if (seen.at(-1).body.redirect) { res.writeHead(307, { location: 'https://api.deepseek.com/chat/completions' }); return res.end() }
    res.end('ok')
  })
})
await new Promise(done => server.listen(0, '127.0.0.1', done))
const real = net.Socket.prototype.connect
const reached = []
net.Socket.prototype.connect = function (...args) {
  const to = Array.isArray(args[0]) ? args[0][0] : args[0]
  if (to?.host === 'openrouter.ai') { reached.push(to.host); return real.call(this, { ...to, host: '127.0.0.1', port: server.address().port }, args[1]) }
  if (to?.host && !/^(127\.0\.0\.1|localhost)$/.test(to.host)) { reached.push(to.host); process.nextTick(() => this.destroy(new Error('stand-in: off this machine'))); return this }
  return real.apply(this, args)
}
const { PROVIDER } = await import(`${fixtures}/dsh-live-guard.mjs`)
assert.deepEqual(PROVIDER, { only: ['fireworks', 'baseten', 'together'], allow_fallbacks: false, data_collection: 'deny', zdr: true })
const url = 'https://openrouter.ai/api/v1/chat/completions'
const ask = (body, init = {}, to = url) => fetch(to, { method: 'POST', headers: { authorization: 'Bearer k', 'content-type': 'application/json' }, body: JSON.stringify(body), ...init })
const model = 'deepseek/deepseek-v4.1-flash'

// Every request is pinned, whatever it asked for, also many at once and on a connection opened again.
assert.equal(await (await ask({ model, messages: ['é'] })).text(), 'ok')
await (await ask({ model, provider: { only: ['deepseek'], allow_fallbacks: true } }, { headers: { 'content-length': '7' } })).text()
closeNext = true
await Promise.all(Array.from({ length: 20 }, () => ask({ model }).then(r => r.text())))
closeNext = false
await (await ask({ model })).text()
assert.equal(seen.length, 23)
for (const { url, length, size, body } of seen) {
  assert.equal(url, '/api/v1/chat/completions'); assert.equal(length, size)
  assert.deepEqual(body.provider, PROVIDER); assert.equal(body.model, model)
}
assert.deepEqual(seen[0].body.messages, ['é']); assert.equal(seen[0].auth, 'Bearer k')

// What can't be pinned is not sent.
for (const [body, init, to] of [
  [{ model: 'openai/gpt-4o-mini' }], [{ model: `${model}:nitro` }], [{}],
  [{ model, models: ['deepseek/x', 'other/y'] }], [{ model, route: 'fallback' }], [{ model, plugins: [] }],
  [{ model }, { method: 'GET', body: undefined }], [{ model }, { body: new Blob(['{}']) }], [{ model }, { body: 'not json' }],
  [{ model }, {}, 'https://openrouter.ai/api/v1/responses'], [{ model }, {}, 'http://openrouter.ai/api/v1/chat/completions'],
]) await assert.rejects(ask(body, init, to), /sandbox guard: refused/, JSON.stringify([body, to]))
await assert.rejects(fetch(new Request(url, { method: 'POST', body: '{}' })), /sandbox guard/)
assert.equal(seen.length, 23)

// A redirect is not followed. Any other host is refused, and openrouter.ai by any other route.
await assert.rejects(ask({ model, redirect: true }))
const before = reached.length
await assert.rejects(fetch('https://api.deepseek.com/chat/completions', { method: 'POST', body: '{}' }))
await assert.rejects(fetch('https://openrouter.ai.evil.example/api/v1/chat/completions', { method: 'POST', body: '{}' }))
const refused = open => new Promise((done, fail) => open().on('error', e => done(e.message)).on('connect', () => fail(new Error('it connected'))))
assert.match(await refused(() => https.request(url, { method: 'POST' })), /sandbox guard: refused openrouter\.ai/)
assert.match(await refused(() => tls.connect({ host: 'openrouter.ai', port: 443 })), /sandbox guard/)
assert.match(await refused(() => net.connect(80, 'openrouter.ai')), /sandbox guard/)
assert.equal(reached.length, before)
assert.ok(!reached.includes('api.deepseek.com'))
const log = fs.readFileSync(`${process.env.HOME}/c11-sandbox/agents/dsh/refused.log`, 'utf8')
assert.match(log, /api\.deepseek\.com/); assert.match(log, /not a DeepSeek model/)
const local = net.createServer(s => s.end('hi')).listen(0, '127.0.0.1')
await new Promise(done => local.on('listening', done))
await new Promise((done, fail) => net.connect(local.address().port, '127.0.0.1').on('data', done).on('error', fail))
console.log('guard ok')
process.exit(0)
'''

# A guest script or command, run here. argv: ssh options, user@host, command; the script is on stdin.
FAKE_SSH = r'''#!/usr/bin/env python3
import json, os, subprocess, sys
guest = os.environ["FAKE_GUEST"]
command = sys.argv[-1]
data = sys.stdin.buffer.read()
with open(os.environ["FAKE_SSH_LOG"], "a") as f:
    f.write(json.dumps({"argv": sys.argv[1:], "stdin": data.decode("utf-8", "replace")}) + "\n")
def here(b):
    for old, new in ((b"/usr/bin/sudo -n ", b""), (b"/usr/local", guest.encode() + b"/usr/local"), (b"/Users/admin", guest.encode() + b"/home"),
                     (b"/usr/bin/sudo -n ", b""), (b"/sbin/pfctl", guest.encode() + b"/pfctl")):
        b = b.replace(old, new)
    return b
script = command.endswith("zsh -s")
env = {"HOME": guest + "/home", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": os.environ["FAKE_TMP"], "SUDO_UID": "501"}
code = subprocess.run(["/bin/zsh", "-c", here(command.encode()).decode()], input=here(data) if script else data, env=env).returncode
for name in ("dsh-shim.sh", "dsh-live-net.sh"):  # these arrive packed, so they are moved after they land
    packed = guest + "/home/c11-sandbox/agents/dsh/" + name
    if os.path.exists(packed):
        text = open(packed, "rb").read()
        if guest.encode() not in text:
            open(packed, "wb").write(here(text))
sys.exit(code)
'''

# The guest's packet filter: the real pfctl parses the rules and loads nothing (-n); this keeps what it
# printed, and whether the filter is on. The name in the table becomes an address, so nothing is looked up.
FAKE_PFCTL = r'''#!/bin/sh
d="$(dirname "$0")"
case "$*" in
  *"-f -"*) sed 's/{ openrouter.ai }/{ 192.0.2.1 }/' | /sbin/pfctl -nvf - 2>/dev/null | grep -Ev '^(set|table) ' > "$d/pf.rules" ;;
  *-E*) touch "$d/pf.on" ;;
  *"-s info"*) [ ! -e "$d/pf.on" ] || echo "Status: Enabled" ;;
  *"-s rules"*) cat "$d/pf.rules" 2>/dev/null || true ;;
esac
'''

# The stand-in Node: npm "installs" a dsh that leaves a mark if anything ever runs it.
FAKE_NODE = r'''#!/bin/sh
here="$(cd "$(dirname "$0")" && pwd)"
case "$1" in
  -) cat >/dev/null; exit "${FAKE_NODE_REFUSES:-0}" ;;
esac
{ echo "argv: $*"; env; } > "$HOME/dsh-ran.txt"
echo "dsh-standin 1.0"
'''
FAKE_NPM = r'''#!/bin/sh
echo "$*" > "$FAKE_NPM_LOG"
if [ -n "${FAKE_NPM_HANGS:-}" ]; then echo $$ > "$FAKE_NPM_HANGS"; exec sleep 30; fi
mkdir -p node_modules/@deepseek-ai/dsh/lib node_modules/node-pty/prebuilds/darwin-arm64
printf '#!/bin/sh\ntouch "%s"\n' "$TRIPWIRE" > node_modules/@deepseek-ai/dsh/lib/bin.js
chmod 755 node_modules/@deepseek-ai/dsh/lib/bin.js
echo '{"engines":{"node":">=26"},"scripts":{"postinstall":"touch '"$TRIPWIRE"'"}}' > node_modules/@deepseek-ai/dsh/package.json
echo helper > node_modules/node-pty/prebuilds/darwin-arm64/spawn-helper
'''


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.t = pathlib.Path(self.tmp.name).resolve()
        self.home = self.t / "host"
        self.guest = self.t / "guest"
        for d in (self.home / ".local/bin", self.home / ".ssh", self.guest / "home", self.t / "tmp"):
            d.mkdir(parents=True)
        node = self.t / "dist" / "v26.15.1" / NODE_NAME / "bin"
        node.mkdir(parents=True)
        for name, body in (("node", FAKE_NODE), ("npm", FAKE_NPM)):
            (node / name).write_text(body)
            (node / name).chmod(0o755)
        self.tgz = self.t / "dist" / "v26.15.1" / (NODE_NAME + ".tar.gz")
        with tarfile.open(self.tgz, "w:gz") as tar:
            tar.add(node.parent, NODE_NAME)
        self.env = {
            "HOME": str(self.home), "PATH": f"{self.home}/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": str(self.t / "tmp"),
            "C11_DSH_STAGE_NODE_DIST": (self.t / "dist").as_uri(),
            "C11_DSH_STAGE_NODE_SHA256": hashlib.sha256(self.tgz.read_bytes()).hexdigest(),
            "FAKE_NPM_LOG": str(self.t / "npm.log"), "TRIPWIRE": str(self.t / "dsh-ran-on-the-host"),
        }


@unittest.skipUnless(sys.platform == "darwin", "macOS tools")
class HostStage(Base):
    def stage(self, *args, **env):
        return subprocess.run(["/bin/bash", str(FIXTURES / "dsh-stage.sh"), *args], env={**self.env, **env},
                              capture_output=True, text=True, timeout=30)

    def test_it_installs_without_running_dsh_or_a_package_script(self):
        out = self.stage(str(self.t / "stage"), "0.9.0-rc.1")
        self.assertEqual(out.returncode, 0, out.stderr)
        folder = pathlib.Path(out.stdout.strip())
        self.assertEqual(folder.name, "0.9.0-rc.1-" + NODE_NAME)
        npm = (self.t / "npm.log").read_text()
        self.assertIn("--ignore-scripts", npm)
        self.assertIn("@deepseek-ai/dsh@0.9.0-rc.1", npm)
        self.assertNotIn("--before", npm)
        self.assertFalse(pathlib.Path(self.env["TRIPWIRE"]).exists())
        self.assertFalse((self.home / "dsh-ran.txt").exists())
        self.assertTrue(os.access(folder / "dsh/app/node_modules/node-pty/prebuilds/darwin-arm64/spawn-helper", os.X_OK))
        (self.t / "npm.log").unlink()
        self.assertEqual(self.stage(str(self.t / "stage"), "0.9.0-rc.1").stdout, out.stdout)
        self.assertFalse((self.t / "npm.log").exists(), "a finished stage is used again")

    def test_a_killed_runs_half_made_stage_is_never_used(self):
        root = self.t / "stage"
        half = root / ("0.9.0-" + NODE_NAME) / "dsh/app"
        half.mkdir(parents=True)
        (half / "junk").write_text("half")
        old, fresh = root / ".partial-old", root / ".partial-fresh"
        for folder in (old, fresh):
            folder.mkdir()
        os.utime(old, (0, 0))
        out = self.stage(str(root), "0.9.0")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertFalse((pathlib.Path(out.stdout.strip()) / "dsh/app/junk").exists())
        self.assertEqual({p.name for p in root.iterdir()}, {"0.9.0-" + NODE_NAME, ".partial-fresh"})

    def test_the_pin_keeps_its_date_and_a_date_can_be_given(self):
        self.assertEqual(self.stage(str(self.t / "stage")).returncode, 0)
        self.assertRegex((self.t / "npm.log").read_text(), r"--before=\d{4}-\d\d-\d\d @deepseek-ai/dsh@")
        self.assertEqual(self.stage(str(self.t / "stage"), "0.9.0", "2027-01-02").returncode, 0)
        self.assertIn("--before=2027-01-02", (self.t / "npm.log").read_text())

    def test_a_dsh_that_refuses_this_node_is_its_own_exit(self):
        out = self.stage(str(self.t / "stage"), "0.9.0", FAKE_NODE_REFUSES="1")
        self.assertEqual(out.returncode, 3, out.stderr)
        self.assertIn("does not accept", out.stderr)

    def test_a_wrong_checksum_or_version_stops_it(self):
        self.assertEqual(self.stage(str(self.t / "stage"), C11_DSH_STAGE_NODE_SHA256="0" * 64).returncode, 1)
        self.assertEqual(self.stage(str(self.t / "stage"), "latest; true").returncode, 1)


@unittest.skipUnless(sys.platform == "darwin", "macOS tools")
class AgentStage(Base):
    def setUp(self):
        super().setUp()
        (self.home / ".ssh/c11-sandbox").write_text("not a key\n")
        (self.home / ".local/bin/ssh").write_text(FAKE_SSH)
        tart = self.t / "tart"
        tart.write_text('#!/bin/sh\ncase "$1" in\n  list) echo "Source Name Disk Size Accessed State"; cat "$FAKE_VMS" ;;\n  ip) echo 192.0.2.7 ;;\nesac\n')
        for f in (self.home / ".local/bin/ssh", tart):
            f.chmod(0o755)
        (self.guest / "pfctl").write_text(FAKE_PFCTL)
        (self.guest / "pfctl").chmod(0o755)
        self.vms = self.t / "vms"
        self.vms.write_text("local c11-sb-t1 50 32 now running\n")
        run = self.home / ".c11-sandbox/runs/t1"
        run.mkdir(parents=True)
        (run / "meta.env").write_text("VM=c11-sb-t1\nIP=192.0.2.7\nSOCKET=/tmp/none\nCLI=/tmp/none\n")
        self.golden = self.home / ".tart/vms/c11-sandbox-golden/disk.img"
        self.golden.parent.mkdir(parents=True)
        self.golden.write_bytes(b"\0" * 4096)
        self.ssh_log = self.t / "ssh.jsonl"
        self.env.update(C11_SANDBOX_HOST="local", C11_SANDBOX_TART_BIN=str(tart), FAKE_VMS=str(self.vms),
                        FAKE_GUEST=str(self.guest), FAKE_SSH_LOG=str(self.ssh_log), FAKE_TMP=str(self.t / "tmp"))

    def agent(self, *args, **env):
        return subprocess.run(["/bin/bash", str(AGENT), "t1", *args], env={**self.env, **env},
                              capture_output=True, text=True, timeout=60)

    def guest_dsh(self, *args, **env):
        return subprocess.run([str(self.guest / "usr/local/bin/dsh"), *args], capture_output=True, text=True,
                              env={"HOME": str(self.guest / "home"), "PATH": "/usr/bin:/bin", "SUDO_UID": "501", **env})

    def ran(self):
        return (self.guest / "home/dsh-ran.txt").read_text()

    def test_live_needs_a_key_and_says_which(self):
        out = self.agent("stage", "dsh-live")
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("C11_SANDBOX_OPENROUTER_KEY", out.stderr)

    def test_live_key_is_in_one_private_file_and_nowhere_else(self):
        out = self.agent("stage", "dsh-live", C11_SANDBOX_OPENROUTER_KEY=DUMMY)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("staged=dsh-live", out.stdout)
        self.assertFalse(pathlib.Path(self.env["TRIPWIRE"]).exists())
        secret = self.guest / "home/.c11-sandbox-secrets/dsh-credentials.yaml"
        self.assertEqual(secret.read_text(), f'version: 1\nrefs:\n  OPENROUTER_API_KEY: "{DUMMY}"\n')
        self.assertEqual(stat.S_IMODE(secret.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(secret.parent.stat().st_mode), 0o700)
        self.assertNotIn(DUMMY, out.stdout + out.stderr)
        calls = [json.loads(line) for line in self.ssh_log.read_text().splitlines()]
        self.assertFalse([c for c in calls if DUMMY in " ".join(c["argv"])], "the key was in an argument")
        self.assertEqual(sum(DUMMY in c["stdin"] for c in calls), 1, "the key goes over once, on stdin")
        holders = [p for root in (self.home, self.guest, self.t / "tmp") for p in root.rglob("*")
                   if p.is_file() and DUMMY.encode() in p.read_bytes()]
        self.assertEqual(holders, [secret])
        self.assertRegex((self.home / ".c11-sandbox/runs/t1/agents.env").read_text(), r"dsh-live:[0-9a-f]{16}")
        # The path in dsh's settings is the file that was written.
        self.assertIn("/Users/admin/.c11-sandbox-secrets/dsh-credentials.yaml", (FIXTURES / "dsh-live-llm.patch.yml").read_text())

        # What starts: the live guard and settings, and no key in the process's environment or arguments.
        run = self.guest_dsh("web", "--no-open", DEEPSEEK_API_KEY="other", OPENROUTER_API_KEY=DUMMY)
        self.assertEqual(run.returncode, 0, run.stderr)
        ran = self.ran()
        self.assertRegex(ran, r"argv: --import \S*/dsh-live-guard\.mjs \S*/bin\.js web --patch \S*/dsh-live-llm\.patch\.yml --no-open")
        self.assertNotIn(DUMMY, ran)
        self.assertNotIn("API_KEY", ran)

        # It starts only behind the guest's own filter, which covers what dsh starts as well.
        loaded = self.guest / "pf.rules"
        rules = loaded.read_text()
        only, tcp, udp = rules.splitlines()
        self.assertEqual(only, "pass out quick proto tcp from any to <openrouter> port = 443 user = 501 flags S/SA keep state")
        for wrong in (rules.replace("501", "502"), f"{tcp}\n{udp}\n", f"{only}\n{tcp}\n", f"pass out quick all\n{rules}", ""):
            loaded.write_text(wrong)
            refused = self.guest_dsh("web", "--no-open")
            self.assertEqual(refused.returncode, 1, wrong)
            self.assertIn("network filter is off", refused.stderr)
        loaded.write_text(rules)
        self.assertEqual(self.guest_dsh("web", "--no-open").returncode, 0)
        (self.guest / "pf.on").unlink()
        off = self.guest_dsh("web", "--no-open")
        self.assertEqual(off.returncode, 1)
        self.assertIn("network filter is off", off.stderr)

        # verify-clean re-exports the key, searches for it, and fails when it is still somewhere.
        self.vms.write_text("")
        clean = self.agent("verify-clean", C11_SANDBOX_OPENROUTER_KEY=DUMMY)
        self.assertEqual(clean.returncode, 0, clean.stdout + clean.stderr)
        self.assertIn("verify_clean=pass", clean.stdout)
        leak = self.home / ".c11-sandbox/out/leak.txt"
        leak.parent.mkdir(exist_ok=True)
        leak.write_text(DUMMY)
        found = self.agent("verify-clean", C11_SANDBOX_OPENROUTER_KEY=DUMMY)
        self.assertNotEqual(found.returncode, 0)
        self.assertIn("host_sandbox_tree=FOUND", found.stdout)
        self.assertNotIn(DUMMY, found.stdout + found.stderr)

    def test_live_will_not_start_without_its_key_and_wipe_removes_it(self):
        self.assertEqual(self.agent("stage", "dsh-live", C11_SANDBOX_OPENROUTER_KEY=DUMMY).returncode, 0)
        out = self.agent("wipe")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertFalse((self.guest / "home/.c11-sandbox-secrets").exists())
        run = self.guest_dsh("web")
        self.assertEqual(run.returncode, 1)
        self.assertIn("stage dsh-live", run.stderr)

    def test_mock_kind_takes_another_version_and_no_key(self):
        out = self.agent("stage", "dsh", C11_SANDBOX_DSH_VERSION="0.9.0-rc.1", C11_SANDBOX_DSH_BEFORE="2027-01-02")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn(f"version_dsh=0.9.0-rc.1 {NODE_NAME} 2027-01-02", out.stdout)
        self.assertIn("--before=2027-01-02 @deepseek-ai/dsh@0.9.0-rc.1", (self.t / "npm.log").read_text())
        self.assertEqual(self.guest_dsh("web").returncode, 0)
        self.assertRegex(self.ran(), r"dsh-loopback-guard\.mjs \S*/bin\.js web --patch \S*/dsh-mock-llm\.patch\.yml")
        again = self.agent("stage", "dsh")
        self.assertEqual(again.returncode, 0, again.stderr)
        self.assertIn("copied=dsh", again.stdout, "going back to the pin replaces the other version")


@unittest.skipUnless(shutil.which("node"), "needs a Node")
class LiveGuard(unittest.TestCase):
    def test_only_the_pinned_provider_route_leaves_the_machine(self):
        with tempfile.TemporaryDirectory() as tmp:
            t = pathlib.Path(tmp)
            (t / "c11-sandbox/agents/dsh").mkdir(parents=True)
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=openrouter.ai",
                            "-keyout", str(t / "key.pem"), "-out", str(t / "cert.pem")], check=True, capture_output=True)
            (t / "guard.mjs").write_text(GUARD)
            out = subprocess.run([shutil.which("node"), str(t / "guard.mjs"), str(t), str(FIXTURES)], capture_output=True, text=True,
                                 timeout=30, env={"HOME": str(t), "PATH": os.environ["PATH"], "NODE_TLS_REJECT_UNAUTHORIZED": "0"})
            self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
            self.assertIn("guard ok", out.stdout)


if __name__ == "__main__":
    unittest.main()
