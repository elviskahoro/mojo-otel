"""COL-1600..COL-1609: the `http_forwarder` extension against the REAL collector.

The same config (ingress, egress.endpoint/headers/timeout, max_request_body_size) runs in
both collectors in front of a python upstream that records what it received; the same
requests go to the ingress port of each and what the upstream saw (method, path, raw query,
headers, body) and what came back (status, headers, body) must match. Known and documented
differences are asserted separately (docs/collector.md, "http_forwarder"):
  * hop-by-hop request headers (te, upgrade, proxy-authorization, connection-listed ones)
    are forwarded by the Collector and stripped by ours;
  * a PUT/POST with an empty body: Collector sends chunked, ours Content-Length: 0;
  * HEAD: the Collector echoes the upstream Content-Length, ours answers 0;
  * the 502 body text names the error in each implementation's own words (status must match).

  fwd_check.py WORKDIR   (needs build/otelcol/otelcol-contrib and $MOJO_OTELCOL_BIN)"""
import http.client, http.server, json, os, signal, socket, subprocess, sys, threading, time, gzip

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
REAL = os.path.join(ROOT, "build/otelcol/otelcol-contrib")
OURS = os.environ["MOJO_OTELCOL_BIN"]
W = sys.argv[1]
os.makedirs(W, exist_ok=True)
ING, UP, RX = 14694, 14695, 14693
bad = []


def check(c, m):
    print(("ok   " if c else "FAIL ") + m)
    if not c:
        bad.append(m)


seen = []


class Up(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle_any(self):
        te = self.headers.get("transfer-encoding", "")
        if "chunked" in te:
            body = b""
            while True:
                n = int(self.rfile.readline().strip() or b"0", 16)
                if n == 0:
                    self.rfile.readline()
                    break
                body += self.rfile.read(n)
                self.rfile.readline()
        else:
            body = self.rfile.read(int(self.headers.get("content-length", 0)))
        seen.append({"method": self.command, "target": self.path, "headers": {k.lower(): v for k, v in self.headers.items()}, "len": len(body), "body": body[:64].decode("latin1")})
        if self.path.startswith("/slow"):
            time.sleep(3)
        if self.path.startswith("/redir"):
            self.send_response(302); self.send_header("location", "/teapot"); self.send_header("content-length", "0"); self.end_headers(); return
        if self.path.startswith("/gz"):
            z = gzip.compress(b"zipped body", mtime=0)
            self.send_response(200); self.send_header("content-encoding", "gzip"); self.send_header("content-length", str(len(z))); self.end_headers(); self.wfile.write(z); return
        if self.path.startswith("/chunk"):
            self.send_response(200); self.send_header("transfer-encoding", "chunked"); self.send_header("content-type", "text/plain"); self.end_headers()
            self.wfile.write(b"3\r\nabc\r\n3\r\ndef\r\n0\r\n\r\n"); return
        if self.path.startswith("/nocontent"):
            self.send_response(204); self.send_header("x-up", "nc"); self.end_headers(); return
        out = b"upstream:" + self.path.encode() + b":" + str(len(body)).encode()
        code = {"/teapot": 418, "/err500": 500, "/notfound": 404}.get(self.path.split("?")[0], 200)
        self.send_response(code)
        self.send_header("content-type", "text/x-up")
        self.send_header("x-up", "1")
        self.send_header("set-cookie", "a=1")
        self.send_header("content-length", str(len(out)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(out)

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = do_HEAD = do_OPTIONS = handle_any

    def log_message(self, *a):
        pass


class Quiet(http.server.ThreadingHTTPServer):
    def handle_error(self, *a):
        pass


srv = Quiet(("127.0.0.1", UP), Up)
threading.Thread(target=srv.serve_forever, daemon=True).start()

CFG = """
extensions:
  http_forwarder:
    ingress: {endpoint: "127.0.0.1:%(ing)d", max_request_body_size: 1048576}
    egress:
      endpoint: %(eg)s
      headers: {X-Added: added, X-Two: two}
      timeout: 1s
receivers:
  otlp:
    protocols:
      http: {endpoint: "127.0.0.1:%(rx)d"}
exporters:
  file: {path: %(w)s/%(tag)s.out.jsonl}
service:
  extensions: [http_forwarder]
  pipelines:
    logs: {receivers: [otlp], exporters: [file]}
"""


def start(binary, eg, tag):
    cfg = os.path.join(W, tag + ".yaml")
    open(cfg, "w").write(CFG % {"ing": ING, "rx": RX, "eg": eg, "w": W, "tag": tag})
    p = subprocess.Popen([binary, "--config", cfg], cwd=ROOT, stdout=open(cfg + ".out", "w"), stderr=subprocess.STDOUT, start_new_session=True)
    for _ in range(240):
        if p.poll() is not None:
            raise SystemExit("collector exited early; see " + cfg + ".out")
        try:
            socket.create_connection(("127.0.0.1", ING), timeout=0.5).close()
            return p
        except OSError:
            time.sleep(0.25)
    raise SystemExit("ingress never opened")


def stop(p):
    try:
        os.killpg(p.pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):
        pass
    try:
        p.wait(timeout=20)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.wait()
    time.sleep(0.3)


def req(method, target, body=None, headers=None, host=None):
    """-> (status, response headers sans noise, body, what the upstream saw)"""
    del seen[:]
    c = http.client.HTTPConnection("127.0.0.1", ING, timeout=15)
    c.putrequest(method, target, skip_host=True, skip_accept_encoding=True)
    c.putheader("Host", host or "127.0.0.1:%d" % ING)
    c.putheader("User-Agent", "fwd-check")
    for k, v in (headers or {}).items():
        c.putheader(k, v)
    if body is not None:
        c.putheader("Content-Length", str(len(body)))
    c.endheaders(body)
    r = c.getresponse()
    data = r.read() if method != "HEAD" else b""
    hd = {k.lower(): v for k, v in r.getheaders()}
    c.close()
    time.sleep(0.05)
    return r.status, hd, data, [dict(s) for s in seen]


HOP = ("te", "upgrade", "proxy-authorization", "connection", "keep-alive", "transfer-encoding", "proxy-connection")
NOISE = ("date", "server", "connection", "content-length", "transfer-encoding", "keep-alive")


def norm(res):
    status, hd, data, up = res
    hd = {k: v for k, v in hd.items() if k not in NOISE}
    ups = []
    for u in up:
        h = {k: v for k, v in u["headers"].items() if k not in HOP and k not in ("content-length", "accept-encoding")}
        ups.append({"method": u["method"], "target": u["target"], "headers": h, "len": u["len"], "body": u["body"]})
    return status, hd, data, ups


CASES = [
    ("GET with path+query", "GET", "/a/b?x=1&y=%20z", None, {}, None),
    ("raw query/path bytes", "GET", "/x;p=1?q=a%2Fb&&r", None, {}, None),
    ("POST body + headers", "POST", "/post", b"hello", {"Content-Type": "text/plain", "X-Custom": "v1"}, None),
    ("DELETE", "DELETE", "/del", None, {}, None),
    ("PATCH body", "PATCH", "/patch", b'{"a":1}', {"Content-Type": "application/json"}, None),
    ("OPTIONS", "OPTIONS", "/opt", None, {}, None),
    ("upstream 418", "GET", "/teapot", None, {}, None),
    ("upstream 404", "GET", "/notfound", None, {}, None),
    ("upstream 500", "GET", "/err500", None, {}, None),
    ("upstream 204 + header", "GET", "/nocontent", None, {}, None),
    ("configured header overrides the client's", "GET", "/", None, {"X-Added": "client", "X-Keep": "k"}, None),
    ("client Via replaced, Host kept in Via", "GET", "/", None, {"Via": "1.0 prev"}, "foo.example"),
    ("gzip response passed through untouched", "GET", "/gz", None, {"Accept-Encoding": "gzip"}, None),
    ("chunked upstream response", "GET", "/chunk", None, {}, None),
    ("3 MB request not over a 1 MiB cap -> 413 from the cap", "POST", "/big", b"z" * 2097152, {"Content-Type": "application/octet-stream"}, None),
    ("900 KB body", "POST", "/mid", b"y" * 900000, {"Content-Type": "application/octet-stream"}, None),
    ("timeout 1s -> 502", "GET", "/slow", None, {}, None),
    ("multi-valued request header", "GET", "/", None, {"X-Multi": "a, b"}, None),
]

results = {}
for which, binary in (("real", REAL), ("ours", OURS)):
    p = start(binary, "http://127.0.0.1:%d/ignored/base" % UP, which)
    try:
        r = []
        for name, m, t, b, h, host in CASES:
            try:
                r.append(norm(req(m, t, b, h, host)))
            except Exception as e:
                r.append(("EXC", str(type(e).__name__), b"", []))
        # redirects are returned or followed?
        results[which] = r
        results[which + "_redir"] = req("GET", "/redir")[0]
        # hop-by-hop request headers
        results[which + "_hop"] = req("GET", "/hop", None, {"TE": "trailers", "Upgrade": "x", "Proxy-Authorization": "p", "Connection": "X-Drop, close", "X-Drop": "d", "X-Keep": "k"})[3]
        results[which + "_empty_put"] = req("PUT", "/put", b"")[3]
        results[which + "_head"] = req("HEAD", "/head")[:2]
    finally:
        stop(p)

for i, (name, *_rest) in enumerate(CASES):
    r, o = results["real"][i], results["ours"][i]
    if name.startswith("timeout"):
        check(r[0] == 502 and o[0] == 502, "%s: real=%s ours=%s" % (name, r[0], o[0]))
        check('/slow' in o[2].decode("latin1"), "502 body names the request: %r" % o[2][:100])
        continue
    if name.startswith("3 MB"):
        check(r[0] in (413, 502, "EXC") and o[0] in (413, "EXC"), "%s: real=%s ours=%s (documented: ours 413 / reset, the Collector 502 or a reset, as on macOS)" % (name, r[0], o[0]))
        check(len(o[3]) == 0, "oversized body never reaches the upstream")
        continue
    check(r == o, "%s: real=%r | ours=%r" % (name, r, o) if r != o else name)

# upstream down: both answer 502
for which, binary in (("real", REAL), ("ours", OURS)):
    p = start(binary, "http://127.0.0.1:14699", which + "dead")
    try:
        results[which + "_dead"] = req("GET", "/x")[0]
    finally:
        stop(p)
check(results["real_dead"] == 502 and results["ours_dead"] == 502, "unreachable upstream -> 502 (real=%s ours=%s)" % (results["real_dead"], results["ours_dead"]))

# documented differences
check(results["real_redir"] == results["ours_redir"], "redirect handling: real=%s ours=%s" % (results["real_redir"], results["ours_redir"]))
print("difference (documented): hop-by-hop request headers; real upstream saw %s ; ours saw %s" % (
    sorted(k for k in (results["real_hop"][0]["headers"] if results["real_hop"] else {}) if k in ("te", "upgrade", "proxy-authorization", "x-drop")),
    sorted(k for k in (results["ours_hop"][0]["headers"] if results["ours_hop"] else {}) if k in ("te", "upgrade", "proxy-authorization", "x-drop"))))
oh = results["ours_hop"][0]["headers"] if results["ours_hop"] else {}
check(not any(k in oh for k in ("te", "upgrade", "proxy-authorization", "x-drop")) and oh.get("x-keep") == "k", "ours strips hop-by-hop request headers (incl. those listed in Connection) and keeps the rest")
check(results["ours_empty_put"] and results["ours_empty_put"][0]["len"] == 0 and results["real_empty_put"][0]["len"] == 0, "empty PUT reaches the upstream with an empty body in both")
check(results["ours_head"][0] == results["real_head"][0], "HEAD status real=%s ours=%s" % (results["real_head"][0], results["ours_head"][0]))


def invalid(ext, tag):
    cfg = os.path.join(W, tag + ".yaml")
    open(cfg, "w").write("extensions:\n  http_forwarder:\n%s\nreceivers:\n  otlp:\n    protocols:\n      http: {endpoint: \"127.0.0.1:%d\"}\nexporters:\n  nop:\nservice:\n  extensions: [http_forwarder]\n  pipelines:\n    logs: {receivers: [otlp], exporters: [nop]}\n" % (ext, RX))
    return subprocess.run([OURS, "validate", "--config", cfg], cwd=ROOT, capture_output=True, text=True, timeout=60).returncode != 0


check(invalid("    ingress: {endpoint: 127.0.0.1:1}", "bad1"), "egress.endpoint is required")
check(invalid("    egress: {endpoint: 127.0.0.1:9}", "bad2"), "egress.endpoint needs a scheme")
check(invalid("    egress: {endpoint: http://127.0.0.1:9, timeout: 0s}", "bad3"), "egress.timeout must be > 0")
check(invalid("    egress: {endpoint: http://127.0.0.1:9, tls: {cert_file: a, key_file: b}}", "bad4"), "egress client certificates are rejected, not ignored")
check(not invalid("    egress: {endpoint: http://127.0.0.1:9}", "ok1"), "minimal config validates")
if bad:
    print("%d FAILED" % len(bad))
    sys.exit(1)
print("http_forwarder ok")
