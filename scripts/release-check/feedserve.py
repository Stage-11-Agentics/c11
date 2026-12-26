#!/usr/bin/env python3
"""feedserve.py: an HTTPS stand-in for github.com release URLs. Sandbox guest only.

Serves <root>/<Host header>/<URL path> over TLS 1.2+ with HTTP/1.1 keep-alive,
Content-Length on every response, single byte ranges, and no-store caching, so a
switched appcast is never served from a URL cache. A file is opened once per
request, so renaming a new file over a served one never tears a download in flight.
Anything not on disk is a 404. One log line per request: local time, client,
method, host, path, status, bytes sent / bytes due, milliseconds, user agent.
"""
import argparse
import datetime
import http.server
import os
import signal
import socket
import socketserver
import ssl
import sys
import threading
import time
import urllib.parse

LOCK = threading.Lock()
ARGS = None
LOG = None


def stamp():
    now = datetime.datetime.now().astimezone()
    return now.strftime("%Y-%m-%d %H:%M:%S.") + "%03d" % (now.microsecond // 1000) + " " + now.strftime("%Z")


def log_line(text):
    line = "%s  %s\n" % (stamp(), text)
    with LOCK:
        LOG.write(line)
        LOG.flush()


def content_type(fs_path):
    ext = os.path.splitext(fs_path)[1].lower()
    return {
        ".xml": "application/xml",
        ".dmg": "application/octet-stream",
        ".zip": "application/zip",
        ".html": "text/html; charset=utf-8",
        "": "text/html; charset=utf-8",
        ".txt": "text/plain; charset=utf-8",
        ".json": "application/json",
    }.get(ext, "application/octet-stream")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "c11-feed-harness/1"
    sys_version = ""
    timeout = 75

    def log_message(self, fmt, *args):  # replaced by log_line per request
        pass

    def do_GET(self):
        self.serve(head=False)

    def do_HEAD(self):
        self.serve(head=True)

    def resolve(self, host, path):
        rel = os.path.normpath(urllib.parse.unquote(path)).lstrip("/")
        if not host or "/" in host or host.startswith(".") or rel.startswith(".."):
            return None
        root = os.path.realpath(ARGS.root)
        fs = os.path.realpath(os.path.join(root, host, rel))
        if not fs.startswith(root + os.sep):
            return None
        if os.path.isdir(fs):
            fs = os.path.join(fs, "index.html")
        return fs if os.path.isfile(fs) else None

    def head_out(self, status, length, ctype, extra=()):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(length))
        self.send_header("Cache-Control", "no-store")
        for k, v in extra:
            self.send_header(k, v)
        self.end_headers()

    def send_body(self, status, body, ctype, head):
        self.status, self.due = status, len(body)
        self.head_out(status, len(body), ctype)
        if not head:
            self.wfile.write(body)
            self.sent = len(body)

    def serve(self, head):
        t0 = time.monotonic()
        self.status, self.sent, self.due, note = 0, 0, 0, ""
        host = (self.headers.get("Host") or "").split(":")[0].strip().lower()
        path = urllib.parse.urlsplit(self.path).path
        try:
            if path == "/__feed-harness/health":
                body = ("ok pid=%d root=%s\n" % (os.getpid(), ARGS.root)).encode()
                self.send_body(200, body, "text/plain; charset=utf-8", head)
                return
            fs = self.resolve(host, path)
            if fs is None:
                self.send_body(404, b"404: not served by the c11 feed harness\n", "text/plain; charset=utf-8", head)
                return
            with open(fs, "rb") as f:
                size = os.fstat(f.fileno()).st_size
                start, end, status, extra = 0, size - 1, 200, [("Accept-Ranges", "bytes")]
                rng = self.headers.get("Range")
                if rng:
                    note = "range=" + rng
                    try:
                        unit, spec = rng.split("=", 1)
                        a, b = spec.split(",")[0].strip().split("-", 1)
                        if unit.strip() != "bytes":
                            raise ValueError
                        if a == "":
                            start, end = max(0, size - int(b)), size - 1
                        else:
                            start, end = int(a), (int(b) if b else size - 1)
                        end = min(end, size - 1)
                        if start > end:
                            raise ValueError
                        status = 206
                        extra.append(("Content-Range", "bytes %d-%d/%d" % (start, end, size)))
                    except ValueError:
                        self.status, self.due = 416, 0
                        self.head_out(416, 0, "text/plain", [("Content-Range", "bytes */%d" % size)])
                        return
                length = end - start + 1
                self.status, self.due = status, length
                self.head_out(status, length, content_type(fs), extra)
                if head:
                    return
                f.seek(start)
                left = length
                while left > 0:
                    chunk = f.read(min(262144, left))
                    if not chunk:
                        note += " file shrank"
                        self.close_connection = True
                        break
                    self.wfile.write(chunk)
                    self.sent += len(chunk)
                    left -= len(chunk)
        except (BrokenPipeError, ConnectionResetError, ssl.SSLError, socket.timeout, OSError) as e:
            note += " client gone: %s" % type(e).__name__
            self.close_connection = True
        finally:
            ms = int((time.monotonic() - t0) * 1000)
            ua = (self.headers.get("User-Agent") or "-").replace('"', "'")
            log_line('%s %s %s %s %d %d/%d B %d ms ua="%s"%s' % (
                self.client_address[0], self.command, host or "-", self.path,
                self.status, self.sent, self.due, ms, ua, (" " + note.strip()) if note.strip() else ""))


class Server(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 64

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = "localhost", self.server_address[1]

    def finish_request(self, request, client_address):
        request.settimeout(30)
        try:
            tls = self.ctx.wrap_socket(request, server_side=True)
        except Exception as e:  # a client that rejects the certificate lands here
            log_line("%s TLS handshake failed: %s" % (client_address[0], e))
            return
        try:
            self.RequestHandlerClass(tls, client_address, self)
        finally:
            try:
                tls.close()
            except Exception:
                pass


def main():
    global ARGS, LOG
    p = argparse.ArgumentParser()
    p.add_argument("--root", required=True)
    p.add_argument("--port", type=int, default=443)
    p.add_argument("--cert", required=True)
    p.add_argument("--key", required=True)
    p.add_argument("--log", required=True)
    p.add_argument("--pidfile", required=True)
    ARGS = p.parse_args()
    LOG = open(ARGS.log, "a", buffering=1)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.set_ciphers("ECDHE+AESGCM:ECDHE+CHACHA20")
    ctx.load_cert_chain(ARGS.cert, ARGS.key)
    srv = Server(("::", ARGS.port), Handler)
    srv.ctx = ctx
    tmp = ARGS.pidfile + ".tmp"
    with open(tmp, "w") as f:
        f.write("%d\n" % os.getpid())
    os.chmod(tmp, 0o644)
    os.replace(tmp, ARGS.pidfile)

    def stop(signum, _frame):
        raise SystemExit("signal %d" % signum)

    signal.signal(signal.SIGTERM, stop)
    log_line("server start pid=%d port=%d root=%s %s" % (os.getpid(), ARGS.port, ARGS.root, ssl.OPENSSL_VERSION))
    try:
        srv.serve_forever(poll_interval=0.5)
    except SystemExit as e:
        log_line("server stop pid=%d (%s)" % (os.getpid(), e))
    finally:
        srv.server_close()


if __name__ == "__main__":
    sys.exit(main())
