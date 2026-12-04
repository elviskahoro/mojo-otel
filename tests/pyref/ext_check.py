"""COL-1200..COL-1219: extensions against the REAL collector.

* basicauth / bearertokenauth server mode on the otlp HTTP and gRPC receivers:
  the same credential matrix is sent to both collectors, accept/reject must match.
* client mode and headers_setter: the headers the otlphttp exporter sends.
* health_check (path, response_body, check_collector_pipeline) and zpages: ours only.

  ext_check.py WORKDIR   (needs build/otelcol/otelcol-contrib and $MOJO_OTELCOL_BIN)"""
import base64, hashlib, http.server, json, os, signal, subprocess, sys, threading, time, urllib.error, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
REAL = os.path.join(ROOT, "build/otelcol/otelcol-contrib")
OURS = os.environ["MOJO_OTELCOL_BIN"]
W = sys.argv[1]
os.makedirs(W, exist_ok=True)
bad = []
HTTP_P, GRPC_P, SINK_P, HC_P, ZP_P = 14670, 14671, 14672, 14673, 14674


def check(c, m):
    print(("ok   " if c else "FAIL ") + m)
    if not c:
        bad.append(m)


def start(cmd, text, tag):
    cfg = os.path.join(W, tag + ".yaml")
    open(cfg, "w").write(text)
    p = subprocess.Popen(cmd + ["--config", cfg], cwd=ROOT, stdout=open(cfg + ".out", "w"), stderr=subprocess.STDOUT, start_new_session=True)
    return p


def stop(p):
    try: os.killpg(p.pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError): pass
    try: p.wait(timeout=20)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL); p.wait()
    time.sleep(0.4)


def wait_port(port, p, secs=60):
    import socket
    for _ in range(secs * 4):
        if p.poll() is not None:
            raise SystemExit("collector exited early; see %s" % W)
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.5).close()
            return
        except OSError:
            time.sleep(0.25)
    raise SystemExit("port %d never opened" % port)


def apr1(pw, salt):
    return subprocess.run(["openssl", "passwd", "-apr1", "-salt", salt, pw], capture_output=True, text=True, check=True).stdout.strip()


SHA = "{SHA}" + base64.b64encode(hashlib.sha1(b"hunter2").digest()).decode()
import bcrypt
PW72, PW73 = "q" * 72, "q" * 73


def bc(pw, cost, ver):
    return (ver + bcrypt.hashpw(pw.encode(), bcrypt.gensalt(cost))[4:]).decode()


HT = "alice:secret\n" + "bob:" + SHA + "\n" + "carol:" + apr1("p@ss:w0rd", "xyz12345") + "\n"
HT += "dave:" + bc("bc:pass w0rd", 5, b"$2y$") + "\n" + "erin:" + bc("h\u00e9llo", 10, b"$2a$") + "\n"
HT += "frank:" + bc(PW72, 4, b"$2b$") + "\n"

SERVER = """
extensions:
  %(ext)s
receivers:
  otlp:
    protocols:
      http: {endpoint: "127.0.0.1:%(http)d", auth: {authenticator: %(id)s}}
      grpc: {endpoint: "127.0.0.1:%(grpc)d", auth: {authenticator: %(id)s}}
exporters:
  file: {path: %(w)s/%(tag)s.out.jsonl}
service:
  extensions: [%(id)s]
  pipelines:
    logs: {receivers: [otlp], exporters: [file]}
"""


def http_status(headers):
    body = json.dumps({"resourceLogs": [{"scopeLogs": [{"logRecords": [{"body": {"stringValue": "x"}}]}]}]}).encode()
    h = {"content-type": "application/json"}
    h.update(headers)
    try:
        return urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:%d/v1/logs" % HTTP_P, data=body, headers=h), timeout=5).status
    except urllib.error.HTTPError as e:
        return e.code


def grpc_status(headers):
    import grpc
    ch = grpc.insecure_channel("127.0.0.1:%d" % GRPC_P)
    call = ch.unary_unary("/opentelemetry.proto.collector.logs.v1.LogsService/Export")
    try:
        call(b"", metadata=list(headers.items()), timeout=5)
        return "OK"
    except grpc.RpcError as e:
        return e.code().name


def basic(u, p):
    return {"authorization": "Basic " + base64.b64encode((u + ":" + p).encode()).decode()}


MATRIX = {
    "basic": [
        ("plain ok", basic("alice", "secret")),
        ("plain wrong password", basic("alice", "nope")),
        ("unknown user", basic("mallory", "secret")),
        ("{SHA} ok", basic("bob", "hunter2")),
        ("{SHA} wrong", basic("bob", "hunter3")),
        ("apr1 ok (password has a colon)", basic("carol", "p@ss:w0rd")),
        ("apr1 wrong", basic("carol", "p@ss")),
        ("bcrypt $2y$ ok (colon and space in password)", basic("dave", "bc:pass w0rd")),
        ("bcrypt $2y$ wrong", basic("dave", "bc:pass w0rd!")),
        ("bcrypt $2a$ cost 10 ok (utf-8)", basic("erin", "h\u00e9llo")),
        ("bcrypt $2a$ wrong", basic("erin", "hello")),
        ("bcrypt $2b$ 72-byte password ok", basic("frank", PW72)),
        ("bcrypt 73-byte password (first 72 bytes count)", basic("frank", PW73)),
        ("bcrypt repeated ok (cache)", basic("dave", "bc:pass w0rd")),
        ("no header", {}),
        ("Bearer scheme", {"authorization": "Bearer abc"}),
        ("lowercase scheme", {"authorization": "basic " + base64.b64encode(b"alice:secret").decode()}),
        ("bad base64", {"authorization": "Basic !!!!"}),
        ("empty password", basic("alice", "")),
    ],
    "bearer": [
        ("token ok", {"authorization": "Bearer s3cret"}),
        ("second token ok", {"authorization": "Bearer other"}),
        ("wrong token", {"authorization": "Bearer nope"}),
        ("no header", {}),
        ("no scheme", {"authorization": "s3cret"}),
        ("basic scheme", {"authorization": "Basic czNjcmV0"}),
        ("lowercase scheme", {"authorization": "bearer s3cret"}),
    ],
}
EXT = {
    "basic": ("basicauth/s:\n    htpasswd:\n      inline: |\n" + "".join("        %s\n" % l for l in HT.splitlines()), "basicauth/s"),
    "bearer": ("bearertokenauth/s:\n    tokens: [s3cret, other]", "bearertokenauth/s"),
}

results = {}
for kind in ("basic", "bearer"):
    for which, cmd in (("real", [REAL]), ("ours", [OURS])):
        text = SERVER % {"ext": EXT[kind][0], "id": EXT[kind][1], "http": HTTP_P, "grpc": GRPC_P, "w": W, "tag": which + kind}
        p = start(cmd, text, which + kind)
        try:
            wait_port(HTTP_P, p)
            wait_port(GRPC_P, p)
            time.sleep(0.5)
            results[(kind, which)] = [(n, http_status(h), grpc_status(h)) for n, h in MATRIX[kind]]
        finally:
            stop(p)
    for r, o in zip(results[(kind, "real")], results[(kind, "ours")]):
        check(r == o, "%s server '%s': real http=%s grpc=%s | ours http=%s grpc=%s" % (kind, r[0], r[1], r[2], o[1], o[2]))
    first = results[(kind, "ours")][0]
    check(first[1] == 200 and first[2] == "OK", "%s: valid credentials are accepted" % kind)
    check(results[(kind, "ours")][2][1] == 401 or kind == "bearer", "%s: unknown user is 401" % kind)

# ---- client side: headers the otlphttp exporter sends ----
seen = []


class Sink(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length", 0)))
        seen.append({k.lower(): v for k, v in self.headers.items()})
        self.send_response(200)
        self.send_header("content-type", self.headers.get("content-type", ""))
        self.end_headers()
        self.wfile.write(b"{}" if "json" in self.headers.get("content-type", "") else b"")
    def log_message(self, *a): pass


srv = http.server.ThreadingHTTPServer(("127.0.0.1", SINK_P), Sink)
threading.Thread(target=srv.serve_forever, daemon=True).start()
CLIENT = """
extensions:
  %(ext)s
receivers:
  otlp:
    protocols:
      http: {endpoint: "127.0.0.1:%(http)d"}
exporters:
  otlphttp:
    endpoint: http://127.0.0.1:%(sink)d
    auth: {authenticator: %(id)s}
    retry_on_failure: {enabled: false}
service:
  extensions: [%(id)s]
  pipelines:
    logs: {receivers: [otlp], exporters: [otlphttp]}
"""
CEXT = {
    "basic": ("basicauth/c:\n    client_auth: {username: alice, password: \"s:e c\"}", "basicauth/c", "authorization"),
    "bearer": ("bearertokenauth/c:\n    token: tok123", "bearertokenauth/c", "authorization"),
    "bearer-scheme": ("bearertokenauth/c:\n    scheme: Token\n    token: tok123", "bearertokenauth/c", "authorization"),
    "setter": ("headers_setter/c:\n    headers:\n      - {key: X-Tenant, value: acme, action: upsert}", "headers_setter/c", "x-tenant"),
}
for name, (ext, id_, hdr) in CEXT.items():
    got = {}
    for which, cmd in (("real", [REAL]), ("ours", [OURS])):
        del seen[:]
        p = start(cmd, CLIENT % {"ext": ext, "id": id_, "http": HTTP_P, "sink": SINK_P}, which + "c" + name)
        try:
            wait_port(HTTP_P, p)
            time.sleep(0.3)
            http_status({})
            for _ in range(40):
                if seen: break
                time.sleep(0.25)
        finally:
            stop(p)
        got[which] = seen[0].get(hdr) if seen else None
    check(got["real"] is not None and got["real"] == got["ours"], "client %s: %s header real=%r ours=%r" % (name, hdr, got["real"], got["ours"]))
srv.shutdown()

# ---- config errors (ours) ----
def start_fails(text, tag):
    cfg = os.path.join(W, tag + ".yaml")
    open(cfg, "w").write(text)
    r = subprocess.run([OURS, "validate", "--config", cfg], cwd=ROOT, capture_output=True, text=True, timeout=60)
    return r.returncode != 0
BASEC = "receivers:\n  otlp:\n    protocols:\n      http: {endpoint: \"127.0.0.1:%d\", auth: {authenticator: %s}}\nexporters:\n  nop:\nextensions:\n  %s\nservice:\n  extensions: [%s]\n  pipelines:\n    logs: {receivers: [otlp], exporters: [nop]}\n"
check(start_fails(BASEC % (HTTP_P, "nope/x", "basicauth/x:\n    htpasswd: {inline: 'a:b'}", "basicauth/x"), "bad2"), "undefined authenticator is an error")
check(start_fails(BASEC % (HTTP_P, "basicauth/x", "basicauth/x:\n    htpasswd: {inline: 'a:$2y$10$abcdefghijklmnopqrstuuabcdefghijklmnopqrstuvwxyz0123'}", "basicauth/x"), "bad3"), "malformed bcrypt htpasswd entry is rejected")
check(start_fails(BASEC % (HTTP_P, "basicauth/x", "basicauth/x:\n    htpasswd: {inline: 'a:%s'}" % bc("x", 13, b"$2y$"), "basicauth/x"), "bad4"), "bcrypt cost above max_bcrypt_cost (12) is rejected at startup")
check(not start_fails(BASEC % (HTTP_P, "basicauth/x", "basicauth/x:\n    htpasswd: {max_bcrypt_cost: 14, inline: 'a:%s'}" % bc("x", 13, b"$2y$"), "basicauth/x"), "ok4"), "max_bcrypt_cost raises the cap")

# ---- health_check, zpages (ours) ----
HC = """
extensions:
  health_check:
    endpoint: 127.0.0.1:%(hc)d
    path: /healthz
    response_body: {healthy: "all good", unhealthy: "sick"}
    check_collector_pipeline: {enabled: true, interval: 3s, exporter_failure_threshold: 2}
  zpages:
    endpoint: 127.0.0.1:%(zp)d
receivers:
  otlp:
    protocols:
      http: {endpoint: "127.0.0.1:%(http)d"}
processors:
  batch: {timeout: 100ms}
exporters:
  otlphttp:
    endpoint: http://127.0.0.1:14679
    retry_on_failure: {enabled: false}
    sending_queue: {enabled: false}
service:
  extensions: [health_check, zpages]
  pipelines:
    logs: {receivers: [otlp], exporters: [otlphttp]}
    traces: {receivers: [otlp], processors: [batch], exporters: [otlphttp]}
""" % {"hc": HC_P, "zp": ZP_P, "http": HTTP_P}


def get(url, hdr=None):
    try:
        r = urllib.request.urlopen(urllib.request.Request(url, headers=hdr or {}), timeout=5)
        return r.status, r.read().decode(), r.headers
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(), e.headers


p = start([OURS], HC, "hc")
try:
    wait_port(HC_P, p)
    wait_port(ZP_P, p)
    s, b, _ = get("http://127.0.0.1:%d/healthz" % HC_P)
    check(s == 200 and b == "all good", "COL-1200 health_check path + healthy response_body: %s %r" % (s, b))
    check(get("http://127.0.0.1:%d/" % HC_P)[0] == 404, "COL-1200 other paths are 404")
    for _ in range(4):
        http_status({})  # the exporter cannot deliver: each request is a failed attempt
    time.sleep(0.4)
    s, b, _ = get("http://127.0.0.1:%d/healthz" % HC_P)
    check(s == 503 and b == "sick", "COL-1201 check_collector_pipeline: 503 + unhealthy body after failures: %s %r" % (s, b))
    ok = False
    for _ in range(30):
        time.sleep(0.5)
        if get("http://127.0.0.1:%d/healthz" % HC_P)[0] == 200:
            ok = True
            break
    check(ok, "COL-1201 healthy again once the failure window has passed")
    s, b, h = get("http://127.0.0.1:%d/debug/pipelinez?format=json" % ZP_P)
    j = json.loads(b)
    ids = [x["id"] for x in j["pipelines"]]
    check(s == 200 and ids == ["logs", "traces"], "COL-1210 pipelinez json pipelines: %s" % ids)
    ex = j["pipelines"][0]["exporters"][0]
    check(ex["id"] == "otlphttp" and ex["failed"] >= 4 and "queue_size" in ex, "COL-1210 pipelinez exporter counters: %s" % ex)
    check(j["pipelines"][0]["receivers"][0]["accepted"] >= 4, "COL-1210 pipelinez receiver counters")
    s, b, h = get("http://127.0.0.1:%d/debug/pipelinez" % ZP_P)
    check(s == 200 and "<table" in b and "text/html" in h["content-type"] and "otlphttp" in b, "COL-1211 pipelinez html")
    s, b, h = get("http://127.0.0.1:%d/debug/servicez" % ZP_P, {"accept": "application/json"})
    j = json.loads(b)
    check(j["version"] and j["uptime_ms"] >= 0 and j["pipelines"] == ["logs", "traces"], "COL-1212 servicez json: %s" % b[:200])
    s, b, h = get("http://127.0.0.1:%d/debug/extensionz?format=json" % ZP_P)
    check(sorted(json.loads(b)["extensions"]) == ["health_check", "zpages"], "COL-1213 extensionz: %s" % b)
    s, b, h = get("http://127.0.0.1:%d/debug/runtime?format=json" % ZP_P)
    j = json.loads(b)
    check(j["rss_bytes"] > 0 and j["open_fds"] > 0, "COL-1214 runtime page (RSS, fds, uptime): %s" % b)
    check(get("http://127.0.0.1:%d/debug/nope" % ZP_P)[0] == 404, "zpages unknown page is 404")
finally:
    stop(p)
print("DIFFERENT" if bad else "IDENTICAL")
sys.exit(1 if bad else 0)
