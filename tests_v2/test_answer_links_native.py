#!/usr/bin/env python3
"""C11-798: a page's answer link, pressed for real. Run ONLY with sandbox-tests-v2.sh.

A file:// page in a c11 browser panel holds one link. Native guest mouse and
keyboard press it; the socket seeds fixtures and reads results. The seat is
`fixture_turnless_agent.py`, a scripted composer, never a model. About a minute.
"""
import ctypes
import http.server
import json
import os
import re
import shlex
import socket
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path
from urllib.parse import quote

START = time.monotonic()
SOCKET = os.environ.get('C11_SOCKET_PATH', '')
assert re.fullmatch(r'/tmp/c11-sandbox-[A-Za-z0-9._-]+\.sock', SOCKET), 'sandbox socket required'
RUN = SOCKET.removeprefix('/tmp/c11-sandbox-').removesuffix('.sock')
CLI = os.environ['C11_CLI']
APP_ROOT = f'/Users/admin/c11-sandbox/apps/{RUN}/'
PID, = [int(line.split(None, 1)[0]) for line in
        subprocess.check_output(['ps', '-axo', 'pid,comm'], text=True).splitlines()
        if APP_ROOT in line and line.endswith('Contents/MacOS/c11')]
OUT = Path('/Volumes/My Shared Files/out/answer-link-proof')
OUT.mkdir(exist_ok=True)
LOG = Path(f'/tmp/c11-sandbox-{RUN}.log')
WORK = Path(f'/tmp/c11-798-{uuid.uuid4().hex[:8]}')
WORK.mkdir()
SOCK = socket.socket(socket.AF_UNIX)
SOCK.settimeout(20)
SOCK.connect(SOCKET)
READER = SOCK.makefile('rb')
SEQ = 0
RESULTS = []

NOTICE = r'''
function run(args) {
    var p = Application('System Events').processes.whose({unixId: Number(args[0])})[0], found = null;
    function attr(e, k) { try { return e.attributes.byName(k).value(); } catch (_) { return null; } }
    function walk(e, d) {
        if (found !== null || d > 18) return;
        if (attr(e, 'AXIdentifier') === 'c11.panel-link.notice') { found = attr(e, 'AXValue'); return; }
        var role = attr(e, 'AXRole');
        if (role === 'AXTextArea' || role === 'AXWebArea') return;
        try { e.uiElements().forEach(function(c) { walk(c, d + 1); }); } catch (_) {}
    }
    p.windows().forEach(function(w) { walk(w, 0); });
    return JSON.stringify(found);
}
'''


def call(method, **params):
    global SEQ
    SEQ += 1
    SOCK.sendall((json.dumps(dict(id=SEQ, method=method, params=params)) + '\n').encode())
    reply = json.loads(READER.readline())
    assert reply['id'] == SEQ and reply.get('ok'), (method, reply)
    return reply.get('result')


def wait_for(read, label, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = read()
        if value:
            return value
        time.sleep(.1)
    raise AssertionError(label)


def osa(body):
    return subprocess.check_output(['osascript', '-e',
        f'tell application "System Events" to tell (first process whose unix id is {PID})\n{body}\nend tell'],
        text=True, timeout=15).strip()


def page(script):
    return call('browser.eval', panel_id=SOURCE, workspace_id=A, script=script)['value']


def navigate(url, ready=True, settle=.8):
    call('browser.navigate', workspace_id=A, panel_id=SOURCE, url=url, allow_insecure_http=True)
    if ready:
        wait_for(lambda: page('document.readyState') == 'complete', 'page load ' + url, 20)
        time.sleep(settle)


def point(selector):
    x, y, w, h = page(f'(()=>{{const r=document.querySelector({json.dumps(selector)}).getBoundingClientRect();'
                      'return [r.x+r.width/2,r.y+r.height/2,innerWidth,innerHeight]})()')
    left, top, width, height = [float(n) for n in osa('get {position, size} of window 1').split(', ')]
    return left + width - w - 1 + x, top + height - h - 1 + y


def click(selector='#answer', count=1, at=None):
    class Point(ctypes.Structure):
        _fields_ = [('x', ctypes.c_double), ('y', ctypes.c_double)]
    cg = ctypes.CDLL('/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics')
    cg.CGEventCreateMouseEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint32, Point, ctypes.c_uint32]
    cg.CGEventCreateMouseEvent.restype = ctypes.c_void_p
    cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
    cg.CGEventSetIntegerValueField.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int64]
    at = Point(*(at or point(selector)))
    for state in range(1, count + 1):
        for kind in (1, 2):  # left down, left up
            event = cg.CGEventCreateMouseEvent(None, kind, at, 0)
            cg.CGEventSetIntegerValueField(event, 1, state)
            cg.CGEventPost(0, event)
        time.sleep(.06)


def logged():
    return [json.loads(line.split('panel_link ', 1)[1]) for line in LOG.read_text(errors='replace').splitlines()
            if 'panel_link {' in line]


def submits():
    if not AGENT_LOG.exists():
        return []
    return [r['line'] for r in map(json.loads, AGENT_LOG.read_text().splitlines()) if r['event'] == 'submit']


def flag():
    return next((f for f in call('flag.list')['flags'] if f['panel_id'] == SEAT), None)


def feed_row():
    return next((r for r in call('feed.list', scope='all')['rows'] if r['panel_id'] == SEAT), None)


def raise_flag(reason='Merge it?'):
    call('flag.raise', workspace_id=B, panel_id=SEAT, caller_panel_id=SEAT, reason=reason)
    row = wait_for(lambda: (feed_row() or {}).get('flag') and feed_row(), 'flag row')
    time.sleep(.3)
    return dict(ask=row['ask_id'])


def notice():
    return json.loads(subprocess.check_output(['osascript', '-l', 'JavaScript', '-e', NOTICE, str(PID)], text=True, timeout=20))


def link(text='Yes, merge it', bound=None, panel=None):
    href = f'c11://answer/{panel or SEAT}?text={quote(text, safe="")}' + ''.join(f'&{k}={v}' for k, v in (bound or {}).items())
    page(f'document.querySelector("#answer").href={json.dumps(href)}')
    return href


def expect(label, action, result, typed=None, flag_up=None, read_notice=True):
    """One press or script, its log result, its receipt, and what the seat got."""
    before, sent, where = len(logged()), submits(), call('system.identify')['focused']
    action()
    found = wait_for(lambda: next((r for r in logged()[before:] if r['result'] == result), None),
                     f'{label}: no {result} in {logged()[before:]}')
    text = notice() if read_notice else None
    time.sleep(.5 if typed is None else 0)
    got = submits()[len(sent):]
    assert got == ([typed] if typed else []), (label, got)
    after = call('system.identify')['focused']
    assert after['workspace_id'] == where['workspace_id'], (label, 'workspace moved')
    if flag_up is not None:
        assert bool(flag()) == flag_up, (label, 'flag', flag())
    assert 'text=' not in json.dumps(found), (label, 'answer text in the log', found)
    subprocess.run(['screencapture', '-x', '-o', str(OUT / (re.sub(r'\W+', '-', label) + '.png'))], check=False)
    RESULTS.append(dict(case=label, result=result, receipt=text, typed=got, log=found))
    print('PASS', label, '|', result, '|', text, flush=True)


features = {f['id']: f['version'] for f in json.loads(
    subprocess.check_output([CLI, '--socket', SOCKET, 'capabilities', '--json'], text=True))['features']}
assert features.get('links.answer') == 1, features
print('PASS capabilities links.answer v1', flush=True)

osa('set frontmost to true')
A = wait_for(lambda: call('system.identify')['focused'], 'key window')['workspace_id']
AGENT_LOG = WORK / 'agent.jsonl'
SEAT = call('panel.create', workspace_id=A, type='terminal')['panel_id']
B = A
wait_for(lambda: next((p for p in call('panel.list', workspace_id=A)['panels'] if p['id'] == SEAT and p.get('tty')), None),
         'seat shell', 30)
time.sleep(1.5)
fixture = Path(__file__).parent / 'fixture_turnless_agent.py'
call('panel.send_text', workspace_id=A, panel_id=SEAT, text=f'python3 {shlex.quote(str(fixture))} --mode control '
     f'--log {shlex.quote(str(AGENT_LOG))} --cli {shlex.quote(CLI)} --max-seconds 300\n')
wait_for(lambda: AGENT_LOG.exists() and '"ready"' in AGENT_LOG.read_text(), 'scripted seat ready', 30)
call('panel.set_metadata', workspace_id=A, panel_id=SEAT, metadata={'terminal_type': 'claude-code', 'title': 'Scripted Seat'})

html = WORK / 'page.html'
html.write_text('''<!doctype html><title>C11-798</title><link rel="icon" href="data:,">
<body style="margin:0;padding:80px 28px;background:#101418;color:#f3f4f5;font:20px monospace">
<a id="answer" href="#" style="display:inline-block;padding:16px 28px;background:#ffb060;color:#101418">Yes, merge it</a>
<p id="blank" style="height:160px">blank</p>''')
SOURCE = call('panel.create', workspace_id=A, type='browser', url=html.as_uri())['panel_id']
call('panel.focus', workspace_id=A, panel_id=SOURCE)
wait_for(lambda: page('document.readyState') == 'complete', 'page load')
time.sleep(.5)

# The press that answers, and every press around it that must not send twice.
asked = raise_flag()
link(bound=asked)
expect('click answers', click, 'answer_sent', typed='Yes, merge it', flag_up=False)
expect('press again at once', click, 'answer_repeat_ignored', flag_up=False)
time.sleep(3.2)
expect('press again later', click, 'answer_notWaiting', flag_up=False)
asked = raise_flag('Second question?')
link('double', asked)
expect('double-click sends once', lambda: click(count=2), 'answer_sent', typed='double', flag_up=False)
time.sleep(3.2)
asked = raise_flag('Return?')
link('by Return', asked)
page('document.querySelector("#answer").focus()')
expect('Return on the focused link', lambda: osa('key code 36'), 'answer_sent', typed='by Return', flag_up=False)
time.sleep(3.2)

# Everything below runs against a flag that stays up.
asked = raise_flag('Still waiting?')
link(bound=asked)
expect('page script click', lambda: page('document.querySelector("#answer").click()'), 'untrusted_event', flag_up=True)
expect('socket browser click', lambda: call('browser.click', workspace_id=A, panel_id=SOURCE, selector='#answer'),
       'untrusted_event', flag_up=True)
href = link(bound=asked)
expect('script location change', lambda: page(f'location.href={json.dumps(href)}'), 'navigation_cancelled', flag_up=True)
expect('script location right after a real click', lambda: (click('#blank'), page(f'location.href={json.dumps(href)}')),
       'navigation_cancelled', flag_up=True)
expect('form post', lambda: page(f'(()=>{{const f=document.createElement("form");f.method="post";f.action={json.dumps(href)};'
                                 'document.body.append(f);f.submit()})()'), 'navigation_cancelled', flag_up=True)
page('document.querySelector("#answer").target="_blank"')
expect('target blank', click, 'unsupported_activation', flag_up=True)
page('document.querySelector("#answer").removeAttribute("target")')

link('one\ntwo', asked)
expect('multiline text', click, 'invalid_answer_text', flag_up=True)
link('\x1b[31mred', asked)
expect('escape sequence', click, 'invalid_answer_text', flag_up=True)
link('x' * 501, asked)
expect('over 500 characters', click, 'invalid_answer_tooLong', flag_up=True)
link()
expect('no ask', click, 'invalid_answer_malformed', flag_up=True)
link(bound=dict(raised=1798779653123))
expect('raised instead of ask', click, 'invalid_answer_malformed', flag_up=True)
call('flag.lower', workspace_id=B, panel_id=SEAT, by='agent')
old, asked = asked, raise_flag('Still waiting?')
link(bound=old)
expect('same words raised again later', click, 'answer_changed', flag_up=True)
at_first = feed_row()['flag']['raised_at_ms']
old, asked = asked, raise_flag('Reworded: delete it?')
assert feed_row()['flag']['raised_at_ms'] == at_first and old != asked, (old, asked)
link(bound=old)
expect('question reworded in place', click, 'answer_changed', flag_up=True)
href = link(bound=asked)
call('panel.send_text', workspace_id=A, panel_id=SEAT, text='half a thou')
time.sleep(.6)
expect('half-typed draft', click, 'answer_draft', flag_up=True)
call('panel.send_text', workspace_id=A, panel_id=SEAT, text='\x7f' * 11)
time.sleep(.6)
closed = call('panel.create', workspace_id=A, type='terminal')['panel_id']
call('panel.close', workspace_id=A, panel_id=closed)
call('panel.focus', workspace_id=A, panel_id=SOURCE)
time.sleep(.4)
link(bound=asked, panel=closed)
expect('closed panel', click, 'answer_closed', flag_up=True)

page(f'''(()=>{{const f=document.createElement("iframe");f.id="frame";f.style="width:420px;height:120px";
f.srcdoc='<a style="display:block;height:100px" href="{href}">FRAME</a>';document.querySelector("#blank").replaceWith(f)}})()''')
time.sleep(.5)
expect('iframe', lambda: click('#frame'), 'subframe', flag_up=True)

ANCHOR = f'<a id="answer" href="{href}" style="display:block;margin:60px 20px;padding:20px;background:#fb6">Answer</a>'


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path == '/redirect':
            self.send_response(302)
            self.send_header('Location', href)
            self.end_headers()
            return
        body = ANCHOR.encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


server = http.server.ThreadingHTTPServer(('0.0.0.0', 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f'http://127.0.0.1:{server.server_port}'
expect('server redirect', lambda: navigate(base + '/redirect', ready=False), 'navigation_cancelled', flag_up=True)
ip = subprocess.check_output(['/usr/sbin/ipconfig', 'getifaddr', 'en0'], text=True).strip()
navigate(f'http://{ip}:{server.server_port}/')
expect('another host over http', click, 'origin_refused', flag_up=True)
navigate('https://example.com/')
page(f'document.body.insertAdjacentHTML("afterbegin",{json.dumps(ANCHOR)})')
expect('https page', click, 'origin_refused', flag_up=True)

downloaded = WORK / 'downloaded.html'
downloaded.write_text(ANCHOR)
subprocess.run(['xattr', '-w', 'com.apple.quarantine', '0081;00000000;Safari;', str(downloaded)], check=True)
navigate(downloaded.as_uri())
expect('downloaded file', click, 'downloaded_file', flag_up=True)

denied = subprocess.run([CLI, '--socket', SOCKET, 'browser', 'open', href], capture_output=True, text=True)
assert denied.returncode != 0 and 'operator_activation_required' in denied.stderr + denied.stdout, denied
print('PASS the CLI refuses to open an answer link', flush=True)

navigate(base + '/')
at = point('#answer')
page('setTimeout(() => location.reload(), 300)')
time.sleep(.55)
expect('page that only just appeared', lambda: click(at=at), 'page_just_appeared', flag_up=True)
time.sleep(1)
expect('localhost page answers', click, 'answer_sent', typed='Yes, merge it', flag_up=False)
server.shutdown()

lowered = []
for path in Path.home().glob('Library/Application Support/*/events/events-*.ndjson'):
    for line in path.read_text(errors='replace').splitlines():
        event = json.loads(line)
        if event.get('type') == 'flag.lowered' and SEAT in line:
            lowered.append(event.get('payload', event))
print('flag.lowered', json.dumps(lowered), flush=True)
answers = [(e.get('by'), e.get('answer')) for e in lowered if e.get('answer')]
assert answers == [('operator', a) for a in ('Yes, merge it', 'double', 'by Return', 'Yes, merge it')], answers
assert submits() == ['Yes, merge it', 'double', 'by Return', 'Yes, merge it'], submits()


def raise_cli(reason):
    return subprocess.run([CLI, '--socket', SOCKET, 'raise-flag', '--panel', SEAT, '--workspace', A, '--by', 'operator', reason],
                          capture_output=True, text=True)


done = raise_cli('Cut at two hundred ')
assert done.returncode == 0 and flag()['reason'] == 'Cut at two hundred', (done, flag())
call('flag.lower', workspace_id=A, panel_id=SEAT, by='operator')
for empty in ('', '   '):
    assert raise_cli(empty).returncode != 0 and flag() is None, empty
print('PASS C11-799 trailing space trimmed and raised; empty and all-space refused', flush=True)

(OUT / 'results.json').write_text(json.dumps(dict(features=features, cases=RESULTS, lowered=lowered,
                                                  seconds=round(time.monotonic() - START, 1)), indent=2, ensure_ascii=False))
print(f'PASS ALL {len(RESULTS)} cases in {time.monotonic() - START:.0f}s', flush=True)
