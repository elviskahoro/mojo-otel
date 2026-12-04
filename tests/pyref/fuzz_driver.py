#!/usr/bin/env python3
"""FUZZ-200..: chaos driver for a running mojo-otelcol (see tests/test_fuzz_collector.mojo).

    fuzz_driver.py --pid P --grpc 14730 --http 14731 --otap 14732 --health 14733 [--quick] [--only name,...]

Each attack is followed by a settle step that asserts: the process is alive, its
fd count (/proc/<pid>/fd) is back to the baseline, RSS stayed bounded, and valid
OTLP gRPC / HTTP requests still get the right status. Exit status 0 = all ok."""
import argparse, gzip, os, random, socket, struct, sys, time, traceback, urllib.request, zlib

import grpc
from opentelemetry.proto.collector.logs.v1 import logs_service_pb2 as ls
from opentelemetry.proto.collector.trace.v1 import trace_service_pb2 as ts
from opentelemetry.proto.collector.metrics.v1 import metrics_service_pb2 as ms

LOGS = "/opentelemetry.proto.collector.logs.v1.LogsService/Export"
TRACES = "/opentelemetry.proto.collector.trace.v1.TraceService/Export"
METRICS = "/opentelemetry.proto.collector.metrics.v1.MetricsService/Export"
ARROW_LOGS = "/opentelemetry.proto.experimental.arrow.v1.ArrowLogsService/ArrowLogs"
PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
A = None
FAILS = []


# ---------------------------------------------------------------- helpers
import subprocess

PROC = os.path.isdir("/proc/self")  # macOS has no /proc: fall back to lsof / ps


def _ps(pid, field):
    return subprocess.run(["ps", "-o", field + "=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()


def fd_count(pid):
    if not PROC:
        out = subprocess.run(["lsof", "-n", "-p", str(pid), "-Ffd"], capture_output=True, text=True).stdout
        return sum(1 for l in out.splitlines() if l.startswith("f") and l[1:].isdigit())
    return len(os.listdir("/proc/%d/fd" % pid))


def rss_mb(pid, key="VmRSS"):
    if not PROC:
        f = {"VmRSS": "rss", "VmHWM": "rss", "VmSize": "vsz"}.get(key, "rss")
        v = _ps(pid, f)
        return int(v) / 1024.0 if v else 0.0
    for l in open("/proc/%d/status" % pid):
        if l.startswith(key):
            return int(l.split()[1]) / 1024.0
    return 0.0


def alive(pid):
    if not PROC:
        st = _ps(pid, "stat")
        return st != "" and st[0] not in "ZX"
    try:
        st = open("/proc/%d/stat" % pid).read().rsplit(")", 1)[1].split()[0]
        return st not in ("Z", "X")
    except OSError:
        return False


def conn(port, timeout=5.0):
    s = socket.create_connection(("127.0.0.1", port), timeout)
    s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    return s


def rst_close(s):
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        s.close()
    except OSError:
        pass


def drain(s, secs=2.0, limit=1 << 20):
    """Read until EOF/timeout/error; returns (bytes, closed_by_peer)."""
    s.settimeout(0.3)
    end = time.time() + secs
    out = b""
    while time.time() < end and len(out) < limit:
        try:
            d = s.recv(65536)
        except socket.timeout:
            continue
        except OSError:
            return out, True
        if not d:
            return out, True
        out += d
    return out, False


def logs_req(n=2, body="x"):
    r = ls.ExportLogsServiceRequest()
    sl = r.resource_logs.add().scope_logs.add()
    for i in range(n):
        lr = sl.log_records.add()
        lr.body.string_value = "%s-%d" % (body, i)
        lr.time_unix_nano = 1700000000000000000 + i
        a = lr.attributes.add()
        a.key = "k"
        a.value.string_value = "v"
    return r.SerializeToString()


def traces_req():
    r = ts.ExportTraceServiceRequest()
    sp = r.resource_spans.add().scope_spans.add().spans.add()
    sp.trace_id = b"\x01" * 16
    sp.span_id = b"\x02" * 8
    sp.name = "s"
    return r.SerializeToString()


def metrics_req():
    r = ms.ExportMetricsServiceRequest()
    m = r.resource_metrics.add().scope_metrics.add().metrics.add()
    m.name = "g"
    p = m.gauge.data_points.add()
    p.as_double = 1.5
    return r.SerializeToString()


def http_post(port, path, body, ctype="application/x-protobuf", headers=None, timeout=10):
    req = urllib.request.Request("http://127.0.0.1:%d%s" % (port, path), data=body, method="POST")
    req.add_header("Content-Type", ctype)
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    try:
        r = urllib.request.urlopen(req, timeout=timeout)
        return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


LAST_GRPC_DETAIL = [""]


def grpc_call(port, method, payload, timeout=10, compression=None):
    ch = grpc.insecure_channel("127.0.0.1:%d" % port)
    try:
        call = ch.unary_unary(method, request_serializer=None, response_deserializer=None)
        call(payload, timeout=timeout, compression=compression)
        return grpc.StatusCode.OK
    except grpc.RpcError as e:
        LAST_GRPC_DETAIL[0] = "%s %s" % (e.code(), e.details())
        return e.code()
    finally:
        ch.close()


def check_valid(tag, attempts=3):
    """Valid requests still work and produce the right status codes. A bounded
    retry with backoff (0.5 s, 1 s) tolerates one transient connect failure on
    a loaded runner, but never hides it: a retried success is printed as a
    WARN with the first errors, and a persistent failure reports every attempt."""
    history = []
    for attempt in range(attempts):
        errs = _check_valid_once()
        if not errs:
            if history:
                print("WARN valid requests after %s needed %d attempts; earlier errors: %s"
                      % (tag, attempt + 1, " | ".join("; ".join(e) for e in history)), flush=True)
            return
        history.append(errs)
        if attempt + 1 < attempts:
            time.sleep(0.5 * (2 ** attempt))
    raise AssertionError("valid requests after %s (failed %d attempts): %s"
                         % (tag, attempts, " || ".join("; ".join(e) for e in history)))


def _check_valid_once():
    errs = []
    st, _ = http_post(A.http, "/v1/logs", logs_req())
    if st != 200:
        errs.append("http logs %d" % st)
    st, _ = http_post(A.http, "/v1/traces", traces_req())
    if st != 200:
        errs.append("http traces %d" % st)
    st, _ = http_post(A.http, "/v1/metrics", metrics_req(), headers={"Content-Encoding": "gzip"} if False else None)
    if st != 200:
        errs.append("http metrics %d" % st)
    st, _ = http_post(A.http, "/v1/logs", gzip.compress(logs_req()), headers={"Content-Encoding": "gzip"})
    if st != 200:
        errs.append("http gzip %d" % st)
    st, _ = http_post(A.http, "/v1/logs", b'{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"body":{"stringValue":"j"}}]}]}]}',
                      ctype="application/json")
    if st != 200:
        errs.append("http json %d" % st)
    st, _ = http_post(A.http, "/v1/logs", b"\xff\xff\xff\xff\xff")
    if st != 400:
        errs.append("http garbage want 400 got %d" % st)
    st, _ = http_post(A.http, "/v1/logs", logs_req(), ctype="text/plain")
    if st != 415:
        errs.append("http ctype want 415 got %d" % st)
    st, _ = http_post(A.http, "/v1/nope", logs_req())
    if st != 404:
        errs.append("http path want 404 got %d" % st)
    for method, payload, port in ((LOGS, logs_req(), A.grpc), (TRACES, traces_req(), A.grpc),
                                  (METRICS, metrics_req(), A.grpc), (LOGS, logs_req(), A.otap)):
        c = grpc_call(port, method, payload)
        if c != grpc.StatusCode.OK:
            errs.append("grpc %s on %d -> %s (%s)" % (method.split("/")[-2], port, c, LAST_GRPC_DETAIL[0]))
    c = grpc_call(A.grpc, LOGS, logs_req(), compression=grpc.Compression.Gzip)
    if c != grpc.StatusCode.OK:
        errs.append("grpc gzip -> %s" % c)
    c = grpc_call(A.grpc, LOGS, b"\xff\xff\xff\xff\xff")
    if c != grpc.StatusCode.INVALID_ARGUMENT:
        errs.append("grpc garbage want INVALID_ARGUMENT got %s" % c)
    c = grpc_call(A.grpc, "/no.such.Service/Method", logs_req())
    if c != grpc.StatusCode.UNIMPLEMENTED:
        errs.append("grpc unknown method want UNIMPLEMENTED got %s" % c)
    try:
        h = urllib.request.urlopen("http://127.0.0.1:%d/" % A.health, timeout=5).status
        if h != 200:
            errs.append("health %d" % h)
    except Exception as e:
        errs.append("health %s" % e)
    return errs


def settle(tag, base_fds, base_rss):
    if not alive(A.pid):
        raise AssertionError("collector died during %s" % tag)
    end = time.time() + 25
    while fd_count(A.pid) > base_fds + 2 and time.time() < end:
        time.sleep(0.5)
    fds = fd_count(A.pid)
    if fds > base_fds + 2:
        raise AssertionError("fd leak after %s: %d -> %d" % (tag, base_fds, fds))
    check_valid(tag)
    r = rss_mb(A.pid)
    if r > base_rss + A.rss_budget_mb:
        raise AssertionError("RSS after %s: %.0f MB (baseline %.0f, budget +%d)" % (tag, r, base_rss, A.rss_budget_mb))
    return fds, r


# ---------------------------------------------------------------- h2 raw helpers
def frame(ftype, flags, sid, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([ftype, flags]) + struct.pack(">I", sid & 0x7FFFFFFF) + payload


def hint(v, prefix, first=0):
    mx = (1 << prefix) - 1
    if v < mx:
        return bytes([first | v])
    out = bytearray([first | mx])
    v -= mx
    while v >= 128:
        out.append((v & 127) | 128)
        v >>= 7
    out.append(v)
    return bytes(out)


def hstr(s):
    if isinstance(s, str):
        s = s.encode()
    return hint(len(s), 7) + s


def literal(n, v, incr=False):
    return (b"\x40" if incr else b"\x00") + hstr(n) + hstr(v)


def grpc_headers(path=LOGS, extra=b"", enc=None):
    b = literal(":method", "POST") + literal(":scheme", "http") + literal(":path", path) + \
        literal(":authority", "x") + literal("content-type", "application/grpc") + literal("te", "trailers")
    if enc:
        b += literal("grpc-encoding", enc)
    return b + extra


def grpc_msg(payload, flag=0):
    return bytes([flag]) + struct.pack(">I", len(payload)) + payload


def h2_open(port):
    s = conn(port)
    s.sendall(PREFACE + frame(4, 0, 0))
    return s


# ---------------------------------------------------------------- attacks
def a_random_bytes():
    rnd = random.Random(1)
    for port in (A.http, A.grpc, A.otap):
        for i in range(150):
            s = conn(port)
            n = rnd.choice([1, 2, 9, 24, 100, 1000, 4096, 65536])
            data = bytes(rnd.getrandbits(8) for _ in range(min(n, 4096))) * max(1, n // 4096)
            if i % 3 == 0:
                data = PREFACE + data
            elif i % 3 == 1:
                data = b"POST /v1/logs HTTP/1.1\r\nHost: x\r\n" + data
            try:
                s.sendall(data)
            except OSError:
                pass
            if i % 2:
                rst_close(s)
            else:
                drain(s, 0.05)
                s.close()


def a_truncated():
    body = logs_req(5)
    req = b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-protobuf\r\nContent-Length: %d\r\n\r\n" % len(body) + body
    for cut in list(range(1, len(req), max(1, len(req) // 60))):
        s = conn(A.http)
        s.sendall(req[:cut])
        s.close()
    g = PREFACE + frame(4, 0, 0) + frame(1, 4, 1, grpc_headers()) + frame(0, 1, 1, grpc_msg(logs_req(5)))
    for cut in range(1, len(g), max(1, len(g) // 80)):
        for port in (A.grpc, A.otap):
            s = conn(port)
            s.sendall(g[:cut])
            s.close()
    # complete frames but the gRPC message is cut short, stream ended
    for port in (A.grpc, A.otap):
        s = h2_open(port)
        s.sendall(frame(1, 4, 1, grpc_headers()) + frame(0, 1, 1, grpc_msg(logs_req(5))[:-3]))
        drain(s, 1.0)
        s.close()


def a_http_malformed():
    big = b"A" * 70000
    cases = {
        "huge-cl": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-protobuf\r\nContent-Length: 4611686018427387904\r\n\r\nabc",
        "neg-cl": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-protobuf\r\nContent-Length: -5\r\n\r\nabc",
        "nan-cl": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Length: abc\r\n\r\n",
        "dup-cl": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\nContent-Length: 5\r\n\r\nabcde",
        "cl+te": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        "chunk-ffffffff": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-protobuf\r\nTransfer-Encoding: chunked\r\n\r\nffffffff\r\nabc\r\n0\r\n\r\n",
        "chunk-overflow": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" + b"f" * 40 + b"\r\nabc\r\n",
        "chunk-bad": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\nabc\r\n0\r\n\r\n",
        "chunk-ext": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n3;" + b"e" * 70000 + b"\r\nabc\r\n0\r\n\r\n",
        "long-line": b"POST /" + big + b" HTTP/1.1\r\nHost: x\r\n\r\n",
        "long-header": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nX-Big: " + b"B" * (1 << 20) + b"\r\n\r\n",
        "many-headers": b"POST /v1/logs HTTP/1.1\r\n" + b"".join(b"X-%d: v\r\n" % i for i in range(100000)) + b"\r\n",
        "nul-header": b"POST /v1/logs HTTP/1.1\r\nHost: x\x00y\r\nContent-Length: 0\r\n\r\n",
        "bad-utf8": b"POST /v1/\xff\xfe\xc3\x28 HTTP/1.1\r\nHost: \xff\xfe\r\nX: \xc3\x28\r\nContent-Length: 0\r\n\r\n",
        "no-version": b"POST /v1/logs\r\n\r\n",
        "http09": b"GET /\r\n",
        "bad-method": b"\x00\x01\x02 /v1/logs HTTP/1.1\r\n\r\n",
        "obs-fold": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\n  folded\r\nContent-Length: 0\r\n\r\n",
        "bare-lf": b"POST /v1/logs HTTP/1.1\nHost: x\nContent-Length: 0\n\n",
        "expect-100": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Type: application/x-protobuf\r\nContent-Length: 1000\r\n\r\n",
        "bad-gzip": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-protobuf\r\nContent-Encoding: gzip\r\nContent-Length: 20\r\n\r\n" + b"\x1f\x8b\x08" + b"z" * 17,
        "unknown-ce": b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-protobuf\r\nContent-Encoding: br\r\nContent-Length: 3\r\n\r\nabc",
        "h2c-upgrade": b"GET / HTTP/1.1\r\nHost: x\r\nUpgrade: h2c\r\nConnection: Upgrade, HTTP2-Settings\r\nHTTP2-Settings: AAMAAABkAAQAAP__\r\n\r\n",
    }
    for name, data in cases.items():
        s = conn(A.http)
        try:
            s.sendall(data)
        except OSError:
            pass
        resp, closed = drain(s, 1.5)
        if resp and not resp.startswith(b"HTTP/1."):
            raise AssertionError("%s: garbage reply %r" % (name, resp[:40]))
        if resp:
            code = int(resp.split(b" ", 2)[1])
            if code == 200 and name not in ("obs-fold", "bare-lf", "h2c-upgrade"):
                raise AssertionError("%s: malformed request answered 200" % name)
        s.close()
    # pipelining flood without reading the answers
    s = conn(A.http)
    one = b"GET /nope HTTP/1.1\r\nHost: x\r\n\r\n"
    try:
        for _ in range(200):
            s.sendall(one * 500)
    except OSError:
        pass
    rst_close(s)
    # decompression bomb: 512 MiB of zeros in 0.5 MB of gzip
    z = zlib.compressobj(9, zlib.DEFLATED, 31)
    chunk = b"\0" * (1 << 20)
    bomb = b"".join(z.compress(chunk) for _ in range(512)) + z.flush()
    st, _ = http_post(A.http, "/v1/logs", bomb, headers={"Content-Encoding": "gzip"}, timeout=60)
    if st not in (400, 413):
        raise AssertionError("gzip bomb answered %d" % st)


def a_slowloris():
    socks = []
    for i in range(400):
        s = conn(A.http)
        s.sendall(b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-protobuf\r\nContent-Length: 100000\r\n")
        socks.append(s)
    end = time.time() + 8
    n = 0
    while time.time() < end:
        for s in socks:
            try:
                s.sendall(b"X-Slow: %d\r\n" % n)
            except OSError:
                pass
        n += 1
        time.sleep(1.0)
        check_valid("slowloris (during)")
    for s in socks:
        s.close()


def a_half_open():
    socks = []
    for port in (A.http, A.grpc, A.otap):
        for i in range(200):
            s = conn(port)
            if i % 4 == 1:
                s.shutdown(socket.SHUT_WR)
            elif i % 4 == 2:
                s.sendall(PREFACE[:10])
                s.shutdown(socket.SHUT_WR)
            elif i % 4 == 3:
                s.sendall(b"POST /v1/logs HTT")
                s.shutdown(socket.SHUT_WR)
            socks.append(s)
    check_valid("half-open (during)")
    time.sleep(1)
    for s in socks:
        s.close()
    # an HTTP/2 port must drop a connection that never sends the preface (FUZZ-123)
    s = conn(A.grpc)
    t0 = time.time()
    data, closed = drain(s, 18.0)
    if not closed:
        raise AssertionError("grpc port kept a preface-less connection for 18 s")
    s.close()


def a_many_conns():
    for port in (A.http, A.grpc, A.otap):
        socks = []
        for i in range(3000):
            try:
                socks.append(conn(port, 5))
            except OSError:
                break
        if len(socks) < 1500:
            raise AssertionError("could only open %d connections to %d" % (len(socks), port))
        time.sleep(1.5)
        if not alive(A.pid):
            raise AssertionError("collector died with %d connections open" % len(socks))
        fds = fd_count(A.pid)
        if fds > 1200:
            raise AssertionError("collector holds %d fds (max_conns not enforced)" % fds)
        for s in socks:
            s.close()


def a_abrupt():
    body = logs_req(50)
    for i in range(300):
        s = conn(A.http)
        s.sendall(b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-protobuf\r\nContent-Length: %d\r\n\r\n" % len(body) + body[: len(body) // 2])
        rst_close(s)
    for i in range(300):
        for port in (A.grpc, A.otap):
            s = h2_open(port)
            s.sendall(frame(1, 4, 1, grpc_headers()) + frame(0, 0, 1, grpc_msg(logs_req(50))[:200]))
            if i % 2:
                rst_close(s)
            else:
                s.close()
    # mid-stream on the OTAP bidi stream
    for i in range(100):
        s = h2_open(A.otap)
        s.sendall(frame(1, 4, 1, grpc_headers(ARROW_LOGS)) + frame(0, 0, 1, grpc_msg(b"\x08\x01\x12\x04abcd")))
        time.sleep(0.005)
        rst_close(s)


def a_h2_attacks():
    # HPACK bomb: one 4000-byte entry, then 16000 one-byte references to it
    for port in (A.grpc, A.otap):
        blk = literal("x-bomb", "v" * 4000, incr=True) + b"\xbe" * 16000   # 0xbe = index 62
        s = h2_open(port)
        s.sendall(frame(1, 4, 1, grpc_headers(extra=blk)))
        resp, closed = drain(s, 2.0)
        s.close()
    # giant header value and CONTINUATION flood
    for port in (A.grpc, A.otap):
        s = h2_open(port)
        first = grpc_headers(extra=literal("x-big", "b" * 12000))
        s.sendall(frame(1, 0, 1, first))
        try:
            for _ in range(200):
                s.sendall(frame(9, 0, 1, literal("x-c", "c" * 15000)))
        except OSError:
            pass
        drain(s, 1.0)
        s.close()
    # invalid HPACK: overflowing integer, bad index, EOS in Huffman, table-size update too big
    bad_blocks = [
        b"\x7f" + b"\xff" * 12 + b"\x01",
        b"\xff" + b"\xff" * 9 + b"\x7f",
        b"\xfe\xff\xff\xff\x7f",
        b"\x3f\xe1\xff\xff\xff\xff\x0f",
        b"\x40\x85" + b"\xff\xff\xff\xff\xff",
        b"\x00\x83\xff\xff\xff\x00",
        b"\x00" + hint(1 << 30, 7, 0x80) + b"abc",
    ]
    for port in (A.grpc, A.otap):
        for b in bad_blocks:
            s = h2_open(port)
            s.sendall(frame(1, 4, 1, b))
            drain(s, 0.2)
            s.close()
    # PING / SETTINGS flood, never reading the acks: the server must cut the
    # connection once ~16 MiB of replies are queued (FUZZ-122), not keep growing
    for port in (A.grpc, A.otap):
        s = h2_open(port)
        ping = frame(6, 0, 0, b"12345678")
        sett = frame(4, 0, 0)
        fds0 = fd_count(A.pid)
        sent = 0
        try:
            for _ in range(4000):
                s.sendall((ping + sett) * 1000)
                sent += 1
        except OSError:
            pass
        time.sleep(1.0)
        if fd_count(A.pid) >= fds0 and sent == 4000:
            raise AssertionError("PING flood: server still holds the connection after ~100 MB of pings")
        if rss_mb(A.pid) > A.base_rss + 150:
            raise AssertionError("PING flood grew RSS to %.0f MB" % rss_mb(A.pid))
        rst_close(s)
    # stream floods: many streams without END_STREAM; rapid reset
    for port in (A.grpc, A.otap):
        s = h2_open(port)
        h = grpc_headers()
        try:
            for sid in range(1, 20000, 2):
                s.sendall(frame(1, 4, sid, h))
        except OSError:
            pass
        rst_close(s)
        s = h2_open(port)
        rr = b""
        for sid in range(1, 60000, 2):
            rr += frame(1, 4, sid, h) + frame(3, 0, sid, struct.pack(">I", 8))
            if len(rr) > 1 << 20:
                try:
                    s.sendall(rr)
                except OSError:
                    break
                rr = b""
        rst_close(s)
    # protocol violations
    odd = [
        frame(0, 0, 0, b"abc"),                    # DATA on stream 0
        frame(8, 0, 1, struct.pack(">I", 0)),       # WINDOW_UPDATE 0 on a stream
        frame(8, 0, 0, struct.pack(">I", 0)),       # WINDOW_UPDATE 0 on the connection
        frame(8, 0, 0, struct.pack(">I", 0x7FFFFFFF)) * 3,  # window overflow
        b"\xff\xff\xff\x00\x00\x00\x00\x00\x01",    # 16 MiB frame length
        frame(1, 4, 2, grpc_headers()),             # even stream id
        frame(1, 4, 3, grpc_headers()) + frame(1, 4, 1, grpc_headers()),  # decreasing ids
        frame(5, 4, 1, b"\0\0\0\2"),                # PUSH_PROMISE
        frame(2, 0, 1, struct.pack(">IB", 1, 1)),   # PRIORITY depends on itself
        frame(4, 0, 0, struct.pack(">HI", 4, 0x80000000)),  # initial window > 2^31-1
        frame(4, 0, 0, struct.pack(">HI", 5, 100)),  # max frame size too small
        frame(4, 0, 0, b"abc"),                     # bad SETTINGS length
        frame(7, 0, 0, b"\0" * 8) * 100,            # GOAWAY flood
        frame(0xFA, 0xFF, 1, b"unknown"),           # unknown frame type
        frame(1, 0xFF, 1, b"\xff" * 300),           # all flags (PADDED+PRIORITY)
        frame(9, 4, 1, b"x"),                       # CONTINUATION without HEADERS
        frame(1, 1, 1, grpc_headers()) + frame(0, 0, 1, b"late"),  # DATA after END_STREAM
    ]
    for port in (A.grpc, A.otap):
        for blob in odd:
            s = h2_open(port)
            try:
                s.sendall(blob)
            except OSError:
                pass
            drain(s, 0.15)
            s.close()
        s = conn(port)  # bad preface
        s.sendall(b"PRI * HTTP/2.0\r\n\r\nSX\r\n\r\n" + frame(4, 0, 0))
        drain(s, 0.3)
        s.close()


def a_grpc_messages():
    zbomb = zlib.compressobj(9, zlib.DEFLATED, 31)
    chunk = b"\0" * (1 << 20)
    gz = b"".join(zbomb.compress(chunk) for _ in range(300)) + zbomb.flush()
    try:
        import zstandard
        zs = zstandard.ZstdCompressor(level=19).compress(b"\0" * (300 << 20))
    except Exception:
        zs = None
    cases = [
        ("len-4G", grpc_headers(), grpc_msg(b"x")[:1] + b"\xff\xff\xff\xff" + b"abc"),
        ("len-max", grpc_headers(), grpc_msg(b"x")[:1] + b"\x7f\xff\xff\xff"),
        ("bad-flag", grpc_headers(), grpc_msg(b"abc", flag=7)),
        ("flag1-noenc", grpc_headers(), grpc_msg(b"abc", flag=1)),
        ("gzip-garbage", grpc_headers(enc="gzip"), grpc_msg(b"not gzip at all", flag=1)),
        ("gzip-bomb", grpc_headers(enc="gzip"), grpc_msg(gz, flag=1)),
        ("zstd-garbage", grpc_headers(enc="zstd"), grpc_msg(b"\x28\xb5\x2f\xfd" + b"\xff" * 20, flag=1)),
        ("zstdarrow-garbage", grpc_headers(enc="zstdarrow5"), grpc_msg(b"\x00" * 30, flag=1)),
        ("unknown-enc", grpc_headers(enc="snappy"), grpc_msg(logs_req(), flag=1)),
        ("bad-timeout", grpc_headers(extra=literal("grpc-timeout", "99999999999H")), grpc_msg(logs_req())),
        ("zero-timeout", grpc_headers(extra=literal("grpc-timeout", "0n")), grpc_msg(logs_req())),
        ("many-empty-msgs", grpc_headers(), grpc_msg(b"") * 200000),
        ("get-method", b"\x00\x07:method\x03GET" + b"\x00\x05:path\x01/", b""),
    ]
    if zs:
        cases.append(("zstd-bomb", grpc_headers(enc="zstd"), grpc_msg(zs, flag=1)))
    for port in (A.grpc, A.otap):
        for name, hb, data in cases:
            s = h2_open(port)
            try:
                s.sendall(frame(1, 4, 1, hb))
                for i in range(0, len(data), 16384):
                    s.sendall(frame(0, 0, 1, data[i:i + 16384]))
                s.sendall(frame(0, 1, 1, b""))
            except OSError:
                pass
            resp, closed = drain(s, 0.8)
            rst_close(s)


def nested_pb(depth):
    """ExportLogsServiceRequest with one attribute whose AnyValue nests
    `depth` ArrayValues (built outside-in in linear time)."""
    inner = b"\x0a\x01x"
    out_len = [len(inner)]
    arr_len = []
    for k in range(depth):
        al = 1 + len(hint(out_len[k], 7)) + out_len[k]
        arr_len.append(al)
        out_len.append(1 + len(hint(al, 7)) + al)
    parts = []
    for k in range(depth - 1, -1, -1):
        parts.append(b"\x2a" + hint(arr_len[k], 7) + b"\x0a" + hint(out_len[k], 7))
    parts.append(inner)
    out = b"".join(parts)
    kv = b"\x0a\x01k\x12" + hint(len(out), 7) + out
    lr = b"\x32" + hint(len(kv), 7) + kv
    sl = b"\x12" + hint(len(lr), 7) + lr
    rl = b"\x12" + hint(len(sl), 7) + sl
    return b"\x0a" + hint(len(rl), 7) + rl


def a_nested():
    for depth in (50, 101, 1000, 20000, 200000):
        body = nested_pb(depth)
        st, _ = http_post(A.http, "/v1/logs", body, timeout=60)
        if depth > 101 and st != 400:
            raise AssertionError("depth %d protobuf answered %d, want 400" % (depth, st))
        c = grpc_call(A.grpc, LOGS, body, timeout=60)
        if depth > 101 and c != grpc.StatusCode.INVALID_ARGUMENT:
            raise AssertionError("depth %d gRPC answered %s" % (depth, c))
    for depth in (100, 1000, 1001, 5000, 100000, 1000000):
        v = '{"arrayValue":{"values":[' * depth + '{"stringValue":"x"}' + ']}}' * depth
        doc = ('{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"attributes":[{"key":"k","value":' + v + "}]}]}]}]}").encode()
        if len(doc) > 4_000_000:
            doc = doc[:4_000_000]
        st, _ = http_post(A.http, "/v1/logs", doc, ctype="application/json", timeout=60)
        if depth >= 5000 and st != 400:
            raise AssertionError("JSON depth %d answered %d, want 400" % (depth, st))
    for depth in (1000, 100000, 1000000):
        doc = (b"[" * depth)[:4_000_000]
        st, _ = http_post(A.http, "/v1/logs", doc, ctype="application/json", timeout=60)
        if st != 400:
            raise AssertionError("bracket bomb depth %d answered %d" % (depth, st))
        st, _ = http_post(A.http, "/v1/logs", b"[1}" + b"x" * 10, ctype="application/json", timeout=20)
        if st != 400:
            raise AssertionError("`[1}` answered %d, want 400" % st)


def a_utf8():
    bad = b"\xff\xfe\xc3\x28\xed\xa0\x80"
    def lr_with(body=None, key=None, sev=None):
        lr = b""
        if sev is not None:
            lr += b"\x1a" + hint(len(sev), 7) + sev
        if body is not None:
            av = b"\x0a" + hint(len(body), 7) + body
            lr += b"\x2a" + hint(len(av), 7) + av
        if key is not None:
            kv = b"\x0a" + hint(len(key), 7) + key + b"\x12\x02\x0a\x00"
            lr += b"\x32" + hint(len(kv), 7) + kv
        sl = b"\x12" + hint(len(lr), 7) + lr
        rl = b"\x12" + hint(len(sl), 7) + sl
        return b"\x0a" + hint(len(rl), 7) + rl
    for kw in ({"body": bad}, {"key": bad}, {"sev": bad}):
        st, _ = http_post(A.http, "/v1/logs", lr_with(**kw))
        if st not in (200, 400):
            raise AssertionError("invalid UTF-8 protobuf %s answered %d" % (list(kw), st))
        c = grpc_call(A.grpc, LOGS, lr_with(**kw))
        if c not in (grpc.StatusCode.OK, grpc.StatusCode.INVALID_ARGUMENT):
            raise AssertionError("invalid UTF-8 gRPC answered %s" % c)
    doc = b'{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"body":{"stringValue":"' + bad + b'"},"attributes":[{"key":"' + bad + b'","value":{"stringValue":"' + bad + b'"}}]}]}]}]}'
    st, _ = http_post(A.http, "/v1/logs", doc, ctype="application/json")
    if st not in (200, 400):
        raise AssertionError("invalid UTF-8 JSON answered %d" % st)
    doc = b'{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"body":{"stringValue":"\\ud800\\udc00\\ud800x\\udfff"}}]}]}]}'
    st, _ = http_post(A.http, "/v1/logs", doc, ctype="application/json")
    if st not in (200, 400):
        raise AssertionError("lone surrogates answered %d" % st)
    # header values with invalid UTF-8 over HTTP/2
    s = h2_open(A.grpc)
    s.sendall(frame(1, 4, 1, grpc_headers(extra=literal("x-bad", bad))))
    drain(s, 0.3)
    s.close()
    s = h2_open(A.grpc)
    s.sendall(frame(1, 4, 1, grpc_headers(path="/\xff\xfe".encode("latin1").decode("latin1"))))
    drain(s, 0.3)
    s.close()


def a_otap_invalid():
    rnd = random.Random(7)

    def batch(payloads, bid=1, headers=b""):
        out = b"\x08" + hint(bid, 7)
        for sid, typ, rec in payloads:
            p = b"\x0a" + hint(len(sid), 7) + sid + b"\x10" + hint(typ, 7) + b"\x1a" + hint(len(rec), 7) + rec
            out += b"\x12" + hint(len(p), 7) + p
        return out
    try:
        import pyarrow as pa
        sink = pa.BufferOutputStream()
        t = pa.table({"id": pa.array([0, 1], pa.uint16()), "body": pa.array(["a", "b"])})
        with pa.ipc.new_stream(sink, t.schema) as w:
            w.write_table(t)
        ipc = sink.getvalue().to_pybytes()
    except Exception:
        ipc = b""
    msgs = [b"", b"\x00", b"\xff" * 100, bytes(rnd.getrandbits(8) for _ in range(500))]
    for typ in (0, 1, 2, 3, 10, 20, 30, 31, 32, 39, 40, 200):
        for rec in (b"", b"\xff\xff\xff\xff\x00\x00\x00\x00", bytes(rnd.getrandbits(8) for _ in range(300)), ipc, ipc[: len(ipc) // 2], ipc[:7]):
            msgs.append(batch([(b"s1", typ, rec)]))
    msgs.append(batch([(b"s1", 30, ipc)] * 50, bid=2))
    msgs.append(batch([(b"s" * 100000, 30, ipc)], bid=3))
    msgs.append(batch([(b"s1", 30, ipc)], bid=(1 << 62)))
    for path in (ARROW_LOGS, "/opentelemetry.proto.experimental.arrow.v1.ArrowTracesService/ArrowTraces",
                 "/opentelemetry.proto.experimental.arrow.v1.ArrowMetricsService/ArrowMetrics"):
        s = h2_open(A.otap)
        s.sendall(frame(1, 4, 1, grpc_headers(path)))
        try:
            for m in msgs:
                s.sendall(frame(0, 0, 1, grpc_msg(m)))
            s.sendall(frame(0, 1, 1, b""))
        except OSError:
            pass
        drain(s, 1.5)
        s.close()
    # the same stream keeps working after rejected batches? (status INVALID, stream stays open)
    for i in range(60):
        s = h2_open(A.otap)
        s.sendall(frame(1, 4, 1, grpc_headers(ARROW_LOGS)) + frame(0, 0, 1, grpc_msg(rnd.choice(msgs))))
        drain(s, 0.05)
        rst_close(s)


ATTACKS = [
    ("random-bytes", a_random_bytes), ("truncated", a_truncated), ("http-malformed", a_http_malformed),
    ("slowloris", a_slowloris), ("half-open", a_half_open), ("many-conns", a_many_conns),
    ("abrupt-disconnect", a_abrupt), ("h2-attacks", a_h2_attacks), ("grpc-messages", a_grpc_messages),
    ("nested-depth", a_nested), ("invalid-utf8", a_utf8), ("otap-invalid", a_otap_invalid),
]


def main():
    global A
    ap = argparse.ArgumentParser()
    ap.add_argument("--pid", type=int, required=True)
    ap.add_argument("--grpc", type=int, required=True)
    ap.add_argument("--http", type=int, required=True)
    ap.add_argument("--otap", type=int, required=True)
    ap.add_argument("--health", type=int, required=True)
    ap.add_argument("--only", default="")
    ap.add_argument("--rss-budget-mb", type=int, default=400)
    A = ap.parse_args()
    import resource
    resource.setrlimit(resource.RLIMIT_NOFILE, (min(20000, resource.getrlimit(resource.RLIMIT_NOFILE)[1]),) * 2)
    check_valid("startup")
    base_fds = fd_count(A.pid)
    A.base_rss = rss_mb(A.pid)
    print("baseline: %d fds, %.0f MB RSS" % (base_fds, A.base_rss), flush=True)
    only = set(x for x in A.only.split(",") if x)
    for i, (name, fn) in enumerate(ATTACKS):
        if only and name not in only:
            continue
        t0 = time.time()
        try:
            fn()
            fds, r = settle(name, base_fds, A.base_rss)
            print("FUZZ-%d %s ok (%.1fs, fds %d, RSS %.0f MB, HWM %.0f MB)" % (200 + i, name, time.time() - t0, fds, r, rss_mb(A.pid, "VmHWM")), flush=True)
        except Exception as e:
            FAILS.append(name)
            print("FUZZ-%d %s FAIL: %s" % (200 + i, name, e), flush=True)
            traceback.print_exc()
            if not alive(A.pid):
                break
    if rss_mb(A.pid, "VmHWM") > 3000:
        FAILS.append("hwm")
        print("peak RSS %.0f MB exceeds 3000 MB" % rss_mb(A.pid, "VmHWM"))
    print("fuzz driver: %s" % ("FAILED " + ",".join(FAILS) if FAILS else "all ok"), flush=True)
    sys.exit(1 if FAILS else 0)


if __name__ == "__main__":
    main()
