"""Attack driver for tests/test_sec_server.mojo (SEC-001..SEC-041): hostile clients
against our own mojo-otelcol on localhost. Usage:
  sec_attack.py HTTP_PORT GRPC_PORT FWD_PORT HEALTH_PORT COLLECTOR_PID
Prints `ok SEC-nnn ...` / `FAIL SEC-nnn ...`; exit 1 if anything failed.
Every wait is a bounded poll on the socket (no fixed sleeps)."""
import gzip
import os
import socket
import struct
import sys
import threading
import time
import zlib

HTTP, GRPC, FWD, HEALTH, PID = (int(a) for a in sys.argv[1:6])
FAILS = []
LOCK = threading.Lock()


def ok(tid, msg=""):
    with LOCK:
        print("ok", tid, msg, flush=True)


def fail(tid, msg):
    with LOCK:
        FAILS.append(tid)
        print("FAIL", tid, msg, flush=True)


def check(tid, cond, msg=""):
    (ok if cond else fail)(tid, msg)


def rss_mb():
    try:
        for line in open("/proc/%d/status" % PID):
            if line.startswith("VmRSS:"):
                return int(line.split()[1]) // 1024
    except OSError:
        pass
    return 0


def connect(port, host="127.0.0.1", timeout=8):
    s = socket.create_connection((host, port), timeout=timeout)
    s.settimeout(timeout)
    return s


def recv_all(s, limit=1 << 20, until_close=True):
    """Read until the peer closes, the timeout hits or `limit` bytes arrive."""
    buf = b""
    while len(buf) < limit:
        try:
            d = s.recv(65536)
        except socket.timeout:
            break
        except OSError:
            break
        if not d:
            break
        buf += d
    return buf


def send_quiet(s, data):
    try:
        s.sendall(data)
        return True
    except OSError:
        return False


def raw(port, data, **kw):
    s = connect(port)
    send_quiet(s, data)
    try:
        s.shutdown(socket.SHUT_WR)
    except OSError:
        pass
    out = recv_all(s, **kw)
    s.close()
    return out


def statuses(resp):
    """All HTTP status codes in a (possibly pipelined) response stream."""
    out = []
    i = 0
    while True:
        i = resp.find(b"HTTP/1.1 ", i)
        if i < 0:
            return out
        out.append(int(resp[i + 9:i + 12]))
        i += 9


def http_alive():
    r = raw(HEALTH, b"GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    return b" 200 " in r.split(b"\r\n")[0]


H = b"POST /nope HTTP/1.1\r\nHost: x\r\n"


# ---- 1. HTTP/1.1 request smuggling and parser hygiene ------------------------
def http1_cases():
    bad = {
        "SEC-001a bare CR in header value": H + b"x-a: b\rTransfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n",
        "SEC-001b bare LF in header value": H + b"x-a: b\nTransfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n",
        "SEC-001c NUL in header value": H + b"x-a: b\x00c\r\nContent-Length: 0\r\n\r\n",
        "SEC-001d bare LF line ending": b"POST /nope HTTP/1.1\nHost: x\nContent-Length: 0\n\n",
        "SEC-002a CL and TE": H + b"Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
        "SEC-002b conflicting CL": H + b"Content-Length: 5\r\nContent-Length: 6\r\n\r\nhello!",
        "SEC-002c duplicate TE": H + b"Transfer-Encoding: chunked\r\nTransfer-Encoding: identity\r\n\r\n0\r\n\r\n",
        "SEC-002d TE with space before colon": H + b"Transfer-Encoding : chunked\r\n\r\n0\r\n\r\n",
        "SEC-002e obs-fold": H + b"X-A: b\r\n Transfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n",
        "SEC-002f CL plus sign": H + b"Content-Length: +5\r\n\r\nhello",
        "SEC-002g CL hex": H + b"Content-Length: 0x5\r\n\r\nhello",
        "SEC-002h CL list": H + b"Content-Length: 5, 5\r\n\r\nhello",
        "SEC-002i CL negative": H + b"Content-Length: -1\r\n\r\n",
        "SEC-002j chunk size overflow": H + b"Transfer-Encoding: chunked\r\n\r\nFFFFFFFFFFFFFFFFFF\r\nx\r\n0\r\n\r\n",
        "SEC-002k chunk size junk": H + b"Transfer-Encoding: chunked\r\n\r\nzz\r\nx\r\n0\r\n\r\n",
        "SEC-002l chunk missing CRLF": H + b"Transfer-Encoding: chunked\r\n\r\n5\r\nhelloXX0\r\n\r\n",
        "SEC-002m huge CL": H + b"Content-Length: 99999999999\r\n\r\n",
        "SEC-002n huge chunk": H + b"Transfer-Encoding: chunked\r\n\r\n7FFFFFFF\r\nx",
        "SEC-002o TE gzip,chunked": H + b"Transfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n",
        "SEC-002p space in method line": b"GET /a b HTTP/1.1\r\nHost: x\r\n\r\n",
        "SEC-002q HTTP/9": b"GET / HTTP/9.9\r\nHost: x\r\n\r\n",
        "SEC-002r no colon": H + b"BadHeader\r\n\r\n",
        "SEC-002s space in header name": H + b"Bad Name: v\r\n\r\n",
    }
    res = {}

    def one(name, data):
        res[name] = raw(HTTP, data, limit=65536)

    ts = [threading.Thread(target=one, args=(n, d)) for n, d in bad.items()]
    [t.start() for t in ts]
    [t.join() for t in ts]
    for name, resp in sorted(res.items()):
        st = statuses(resp)
        # every one must be rejected (4xx/5xx) and must NOT yield a second
        # response (a smuggled request would be answered separately)
        # (no head terminator at all, SEC-001d: closing silently is also safe)
        strict = name.startswith("SEC-001") and not name.startswith("SEC-001d")  # must be a protocol 400
        check(name.split()[0], (len(st) == 1 and (st[0] == 400 if strict else st[0] >= 400)) or (name.startswith("SEC-001d") and not st), "%s -> %r" % (name, resp[:60]))

    # chunk extension is legal and parsed without desync; trailers are fine
    r = raw(HTTP, H + b"Transfer-Encoding: chunked\r\n\r\n5;ext=1\r\nhello\r\n0\r\nX-T: 1\r\n\r\n")
    check("SEC-002t", statuses(r) == [404], "chunk ext + trailer: %r" % r[:60])

    # pipelining: exactly one response per request, in order, no body bleed
    two = (b"POST /nope HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhello"
           b"GET /zzz HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    check("SEC-004a", statuses(raw(HTTP, two)) == [404, 404], "pipelined pair")
    # a body that LOOKS like a request must not be executed as one
    inner = b"GET /smuggled HTTP/1.1\r\nHost: x\r\n\r\n"
    body = b"POST /nope HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(inner) + inner
    check("SEC-004b", len(statuses(raw(HTTP, body))) == 1, "request-in-body not re-parsed")

    # SEC-003 trailer flood: the server must cut the connection, not read forever
    s = connect(HTTP)
    send_quiet(s, H + b"Transfer-Encoding: chunked\r\n\r\n0\r\n")
    sent = 0
    line = b"X-Trailer-Aaaaaaaaaaaaaaaaaaaaaaaaaa: bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\r\n"
    for _ in range(20000):  # ~1.5 MB of trailers
        if not send_quiet(s, line):
            break
        sent += len(line)
    resp = recv_all(s, limit=4096)
    s.close()
    check("SEC-003", b" 431 " in resp or (sent < 1_400_000), "trailer flood not cut (sent %d) %r" % (sent, resp[:40]))

    # header limits
    r = raw(HTTP, H + b"X-Big: " + b"a" * 100000 + b"\r\n\r\n")
    check("SEC-005a", statuses(r) == [431], "oversized header block: %r" % r[:40])
    r = raw(HTTP, b"GET /" + b"a" * 100000 + b" HTTP/1.1\r\nHost: x\r\n\r\n")
    check("SEC-005b", statuses(r) == [431], "oversized request line: %r" % r[:40])
    many = b"".join(b"X-%d: v\r\n" % i for i in range(20000))
    r = raw(HTTP, H + many + b"\r\n")
    check("SEC-005c", statuses(r) == [431], "20000 headers: %r" % r[:40])

    # method / target forms
    r = raw(HTTP, b"TRACE /nope HTTP/1.1\r\nHost: x\r\nX-Secret: s3cr3t\r\nConnection: close\r\n\r\n")
    check("SEC-006a", b"s3cr3t" not in r, "TRACE must not reflect the request")
    r = raw(HTTP, b"HEAD /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    check("SEC-006b", r.endswith(b"\r\n\r\n"), "HEAD response has no body: %r" % r[-30:])
    r = raw(HTTP, b"GET /%0d%0aX-Injected:%20y HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    check("SEC-007", b"\r\nX-Injected" not in r and b"\r\nx-injected" not in r, "response splitting via path")
    r = raw(HTTP, b"POST /nope HTTP/1.1\r\nHost: x\r\nExpect: 200-ok\r\nContent-Length: 0\r\n\r\n")
    check("SEC-006c", statuses(r) == [417], "unknown Expect: %r" % r[:40])
    r = raw(HTTP, b"GET http://evil.example/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    check("SEC-006d", len(statuses(r)) == 1, "absolute-form target handled once")

    # gzip bomb on a request body: 200 MB of zeros in ~200 KB
    z = zlib.compressobj(9, zlib.DEFLATED, 31)
    bomb = b""
    chunk = b"\0" * (1 << 20)
    for _ in range(200):
        bomb += z.compress(chunk)
    bomb += z.flush()
    before = rss_mb()
    r = raw(HTTP, b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Encoding: gzip\r\nContent-Type: application/x-protobuf\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(bomb) + bomb)
    st = statuses(r)
    check("SEC-010a", len(st) == 1 and st[0] in (400, 413, 429), "gzip bomb (%d bytes) -> %r" % (len(bomb), r[:40]))
    after = rss_mb()
    check("SEC-010b", before == 0 or after - before < 400, "RSS grew %d -> %d MB" % (before, after))


def budget_cases():
    """SEC-100: the collector runs with MOJO_OTELCOL_MAX_INFLIGHT_DECODED_MIB=2, so
    a message that would inflate past the server-wide budget is refused (429 /
    RESOURCE_EXHAUSTED naming the budget) even though it is under every per-request cap."""
    z = zlib.compressobj(9, zlib.DEFLATED, 31)
    bomb = z.compress(b"\0" * (40 << 20)) + z.flush()  # 40 MiB < max_decoded (64 MiB)
    r = raw(HTTP, b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Encoding: gzip\r\nContent-Type: application/x-protobuf\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(bomb) + bomb)
    check("SEC-100a", statuses(r) == [429] and b"budget" in r, "http gzip over the budget -> %r" % r[:60])
    plain = b"\0" * (3 << 20)  # identity body larger than the budget
    r = raw(HTTP, b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-protobuf\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(plain) + plain)
    check("SEC-100b", statuses(r) == [429], "http identity body over the budget -> %r" % r[:60])
    small = b'{"resourceLogs":[]}'
    r = raw(HTTP, b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(small) + small)
    check("SEC-100c", statuses(r) == [200], "a small request still passes: %r" % r[:60])
    try:
        import grpc
    except ImportError:
        print("skip SEC-100d (grpcio missing)")
        return
    path = "/opentelemetry.proto.collector.logs.v1.LogsService/Export"
    ch = grpc.insecure_channel("127.0.0.1:%d" % GRPC, options=[("grpc.max_send_message_length", -1), ("grpc.max_receive_message_length", -1)])
    call = ch.unary_unary(path, request_serializer=lambda b: b, response_deserializer=lambda b: b)
    try:
        call(b"\0" * (3 << 20), timeout=30, compression=grpc.Compression.Gzip)  # 3 MiB < 4 MiB message cap
        fail("SEC-100d", "gzip message over the budget was accepted")
    except grpc.RpcError as e:
        check("SEC-100d", e.code() == grpc.StatusCode.RESOURCE_EXHAUSTED and "budget" in (e.details() or ""), "status %s %s" % (e.code(), e.details()))
    ch.close()
    check("SEC-100e", http_alive() and h2_alive(), "alive after budget rejections")


def deep_nesting():
    """SEC-030: pathologically nested JSON / protobuf must be refused, not recursed."""
    js = b'{"resourceLogs":' + b"[" * 1_000_000
    r = raw(HTTP, b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(js) + js)
    st = statuses(r)
    check("SEC-030a", len(st) == 1 and 400 <= st[0] < 500, "deep JSON -> %r" % r[:40])

    def ld(tag, inner):
        n = len(inner)
        v = b""
        while True:
            b = n & 0x7F
            n >>= 7
            v += bytes([b | (0x80 if n else 0)])
            if not n:
                break
        return bytes([tag]) + v + inner

    inner = b"\x10\x01"  # AnyValue.int_value = 1
    for _ in range(100000):
        inner = ld(0x2A, ld(0x0A, inner))  # AnyValue{array_value{values[inner]}} (5, 1)
        if len(inner) > 3_000_000:
            break
    body = ld(0x0A, ld(0x12, ld(0x12, ld(0x2A, inner))))  # ResourceLogs.scope_logs.log_records.body
    r = raw(HTTP, b"POST /v1/logs HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-protobuf\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(body) + body)
    st = statuses(r)
    check("SEC-030b", len(st) == 1 and 400 <= st[0] < 500 or st == [200], "deep protobuf -> %r" % r[:40])
    check("SEC-030c", http_alive(), "alive after deep nesting")


# ---- 2. HTTP/2 + gRPC ----------------------------------------------------------
PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"


def frame(t, flags, sid, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([t, flags]) + struct.pack(">I", sid) + payload


def lit(name, value):
    n, v = name.encode(), value.encode() if isinstance(value, str) else value
    return b"\x00" + bytes([len(n)]) + n + bytes([len(v)]) + v


def grpc_headers(path="/opentelemetry.proto.collector.logs.v1.LogsService/Export"):
    return (b"\x83\x86" + lit(":path", path) + lit(":authority", "x")
            + lit("content-type", "application/grpc") + lit("te", "trailers"))


def h2_open(port=GRPC):
    s = connect(port)
    s.sendall(PREFACE + frame(4, 0, 0))
    return s


def read_frames(s, limit=1 << 20):
    buf = recv_all(s, limit=limit)
    out = []
    i = 0
    while i + 9 <= len(buf):
        ln = int.from_bytes(buf[i:i + 3], "big")
        if i + 9 + ln > len(buf):
            break
        out.append((buf[i + 3], buf[i + 4], int.from_bytes(buf[i + 5:i + 9], "big") & 0x7FFFFFFF, buf[i + 9:i + 9 + ln]))
        i += 9 + ln
    return out


def goaway_code(frames):
    for t, f, sid, p in frames:
        if t == 7 and len(p) >= 8:
            return int.from_bytes(p[4:8], "big")
    return None


def h2_alive():
    s = h2_open()
    s.settimeout(5)
    try:
        d = s.recv(4096)
    except OSError:
        d = b""
    s.close()
    return len(d) >= 9 and d[3] == 4


def flood(tid, name, payload_fn, count, want_closed=True):
    s = h2_open()
    s.settimeout(8)
    batch = b"".join(payload_fn(i) for i in range(count))
    send_quiet(s, batch)
    fr = read_frames(s)
    s.close()
    code = goaway_code(fr)
    check(tid, code == 11 or (want_closed and code is not None), "%s: GOAWAY code %r" % (name, code))
    check(tid + "-alive", h2_alive() and http_alive(), "%s: server still serving" % name)


def h2_cases():
    sid = [1]

    def rst_pair(i):
        s_ = 1 + 2 * i
        return frame(1, 4, s_, grpc_headers()) + frame(3, 0, s_, struct.pack(">I", 8))

    flood("SEC-020a", "Rapid Reset (CVE-2023-44487)", rst_pair, 3000)
    flood("SEC-020b", "PING flood", lambda i: frame(6, 0, 0, b"12345678"), 20000)
    flood("SEC-020c", "SETTINGS flood", lambda i: frame(4, 0, 0), 20000)
    flood("SEC-020d", "WINDOW_UPDATE flood", lambda i: frame(8, 0, 0, struct.pack(">I", 1)), 20000)
    flood("SEC-020e", "empty DATA flood", lambda i: frame(0, 0, 1) if i else frame(1, 4, 1, grpc_headers()) + frame(0, 0, 1), 20000)
    flood("SEC-020f", "PRIORITY flood", lambda i: frame(2, 0, 1, b"\0\0\0\0\x10"), 20000)
    flood("SEC-020g", "refused-stream flood (streams over the limit, never reset by the client)",
          lambda i: frame(1, 4, 1 + 2 * i, grpc_headers()), 3000)

    # CONTINUATION flood (CVE-2024-27983 class): unbounded header block
    s = h2_open()
    send_quiet(s, frame(1, 0, 1, grpc_headers()))
    junk = lit("x-pad", "a" * 200)
    for _ in range(4000):  # ~ 800 KB of header block with no END_HEADERS
        if not send_quiet(s, frame(9, 0, 1, junk * 60)):
            break
    fr = read_frames(s)
    s.close()
    check("SEC-021a", goaway_code(fr) in (11, 9), "CONTINUATION flood: GOAWAY %r" % goaway_code(fr))
    # tiny CONTINUATION frames
    s = h2_open()
    send_quiet(s, frame(1, 0, 1, grpc_headers()))
    send_quiet(s, b"".join(frame(9, 0, 1, b"\x00") for _ in range(100000)))
    fr = read_frames(s)
    s.close()
    check("SEC-021b", goaway_code(fr) is not None, "1-byte CONTINUATION frames: %r" % goaway_code(fr))
    check("SEC-021c", h2_alive(), "alive after CONTINUATION attacks")

    # oversized frame
    s = h2_open()
    send_quiet(s, frame(0, 0, 1, b"x" * 20000))
    check("SEC-022a", goaway_code(read_frames(s)) == 6, "frame > max size: FRAME_SIZE_ERROR")
    s.close()
    # PUSH_PROMISE from a client, even stream ids, stream 0 HEADERS
    for tid, fr_ in (("SEC-022b", frame(5, 4, 1, b"\0\0\0\2")), ("SEC-022c", frame(1, 4, 2, grpc_headers())), ("SEC-022d", frame(1, 4, 0, grpc_headers()))):
        s = h2_open()
        send_quiet(s, fr_)
        check(tid, goaway_code(read_frames(s)) is not None, "protocol violation %s closes the connection" % tid)
        s.close()

    # HPACK bomb: one 4000-byte dynamic-table entry referenced thousands of times
    before = rss_mb()
    s = h2_open()
    entry = b"\x40\x01x" + bytes([0x7F, 0xA1, 0x1E]) + b"a" * (4000 - 0)  # len 4000 via 7-bit prefix
    # value length 4000 = 127 + 3873 -> 0x7F then 3873 as varint (0xA1 0x1E)
    pad_block = grpc_headers() + entry + b"\xbe" * 12000
    send_quiet(s, frame(1, 0, 1, pad_block[:16000]))
    rest = pad_block[16000:] + b"\xbe" * 40000
    off = 0
    while off < len(rest):
        send_quiet(s, frame(9, 0, 1, rest[off:off + 16000]))
        off += 16000
    send_quiet(s, frame(9, 4, 1, b"\xbe"))
    fr = read_frames(s)
    s.close()
    after = rss_mb()
    code = goaway_code(fr)
    rst = [p for t, f, sid_, p in fr if t == 3]
    check("SEC-023a", code is not None or rst, "HPACK bomb rejected (GOAWAY %r, RST %d)" % (code, len(rst)))
    check("SEC-023b", before == 0 or after - before < 200, "HPACK bomb RSS %d -> %d MB" % (before, after))
    # dynamic table size update beyond our limit
    s = h2_open()
    send_quiet(s, frame(1, 4, 1, b"\x3f\xe1\xff\xff\xff\x0f" + grpc_headers()))  # table size update 4 GB
    fr = read_frames(s)
    s.close()
    check("SEC-023c", goaway_code(fr) is not None, "table size update > SETTINGS limit rejected")
    check("SEC-023d", h2_alive(), "alive after HPACK attacks")

    # too many concurrent streams: beyond the limit they are refused, not queued
    s = h2_open()
    send_quiet(s, b"".join(frame(1, 4, 1 + 2 * i, grpc_headers()) for i in range(300)))
    fr = read_frames(s, limit=1 << 18)
    refused = sum(1 for t, f, sid_, p in fr if t == 3 and p[-1:] == b"\x07")
    s.close()
    check("SEC-024", refused >= 150 or goaway_code(fr) is not None, "300 concurrent streams: %d refused" % refused)

    # absurd gRPC length prefix: must not be buffered/allocated
    before = rss_mb()
    s = h2_open()
    send_quiet(s, frame(1, 4, 1, grpc_headers()))
    send_quiet(s, frame(0, 0, 1, b"\x00\xff\xff\xff\xf0" + b"a" * 1000))
    fr = read_frames(s, limit=4096)
    s.close()
    check("SEC-025", rss_mb() - before < 200 and h2_alive(), "4 GB grpc length prefix")

    # zstd bomb in a gRPC message: ~2.4 KB expanding to ~78 MB (RLE blocks)
    zst = b"\x28\xb5\x2f\xfd" + b"\x00" + b"\x58"
    for i in range(600):
        zst += struct.pack("<I", ((128 * 1024) << 3) | (1 << 1) | (1 if i == 599 else 0))[:3] + b"\0"
    msg = b"\x01" + struct.pack(">I", len(zst)) + zst
    before = rss_mb()
    s = h2_open()
    hdr = grpc_headers() + lit("grpc-encoding", "zstd")
    send_quiet(s, frame(1, 4, 1, hdr))
    send_quiet(s, frame(0, 1, 1, msg))
    fr = read_frames(s, limit=8192)
    s.close()
    after = rss_mb()
    check("SEC-010c", before == 0 or after - before < 200, "grpc zstd bomb RSS %d -> %d MB" % (before, after))
    check("SEC-010d", h2_alive(), "alive after grpc zstd bomb")

    # gzip bomb + oversized message via a real grpc client (exact error codes)
    try:
        import grpc
    except ImportError:
        print("skip SEC-010e/f (grpcio missing)")
        return
    path = "/opentelemetry.proto.collector.logs.v1.LogsService/Export"
    ch = grpc.insecure_channel("127.0.0.1:%d" % GRPC, options=[("grpc.max_send_message_length", -1), ("grpc.max_receive_message_length", -1)])
    call = ch.unary_unary(path, request_serializer=lambda b: b, response_deserializer=lambda b: b)
    before = rss_mb()
    try:
        call(b"\0" * (60 << 20), timeout=30, compression=grpc.Compression.Gzip)
        fail("SEC-010e", "gzip bomb (60 MB of zeros) was accepted")
    except grpc.RpcError as e:
        check("SEC-010e", e.code() in (grpc.StatusCode.RESOURCE_EXHAUSTED, grpc.StatusCode.INVALID_ARGUMENT, grpc.StatusCode.INTERNAL), "gzip bomb status %s" % e.code())
    check("SEC-010f", rss_mb() - before < 200, "grpc gzip bomb RSS growth")
    try:
        call(os.urandom(10 << 20), timeout=30)
        fail("SEC-025b", "10 MB message accepted")
    except grpc.RpcError as e:
        check("SEC-025b", e.code() == grpc.StatusCode.RESOURCE_EXHAUSTED, "oversized message status %s" % e.code())
    ch.close()


# ---- 3. slowloris -------------------------------------------------------------
def slowloris():
    """A client that dribbles a request head must be dropped by request_timeout (30 s)."""
    s = connect(HTTP, timeout=50)
    send_quiet(s, b"POST /nope HTTP/1.1\r\nHost: x\r\nX-Slow: ")
    t0 = time.time()
    closed = False
    while time.time() - t0 < 45:
        try:
            if not send_quiet(s, b"a"):
                closed = True
                break
            s.settimeout(1)
            d = s.recv(4096)
            if d == b"" or b" 408 " in d or b" 4" in d[:12]:
                closed = True
                break
        except socket.timeout:
            continue
        except OSError:
            closed = True
            break
    s.close()
    check("SEC-008", closed, "slowloris connection survived %ds" % (time.time() - t0))


# ---- 4. http_forwarder as an open relay / request injection --------------------
def forwarder():
    for tid, tgt in (("SEC-041a", b"@127.0.0.1:%d/x" % HEALTH), ("SEC-041b", b"//127.0.0.1:%d/x" % HEALTH),
                     ("SEC-041c", b"http://127.0.0.1:%d/" % HEALTH), ("SEC-041d", b"*")):
        r = raw(FWD, b"GET " + tgt + b" HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        st = statuses(r)
        check(tid, st == [400] and b"Server available" not in r, "forwarder target %r -> %r" % (tgt, r[:50]))
    # a forwarded request must not let a client inject headers through the path
    r = raw(FWD, b"GET /%0d%0aX-Evil:%201 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    check("SEC-041e", b"\r\nX-Evil" not in r and b"\r\nx-evil" not in r, "path injection through forwarder")


# ---- 5. default bind ------------------------------------------------------------
def default_bind():
    """SEC-080: a health_check with no endpoint binds loopback only (port 13133)."""
    ip = None
    try:
        u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        u.connect(("192.0.2.1", 9))
        ip = u.getsockname()[0]
        u.close()
    except OSError:
        pass
    if not ip or ip.startswith("127."):
        print("skip SEC-080 (no non-loopback interface)")
        return
    try:
        c = socket.create_connection((ip, 13133), timeout=3)
        c.close()
        fail("SEC-080", "default health_check reachable on %s:13133" % ip)
    except OSError:
        ok("SEC-080", "default health_check not reachable on %s" % ip)
    try:
        c = socket.create_connection(("127.0.0.1", 13133), timeout=3)
        c.close()
        ok("SEC-080b", "default health_check reachable on loopback")
    except OSError as e:
        fail("SEC-080b", "default health_check not on loopback: %s" % e)


if __name__ == "__main__":
    t = threading.Thread(target=slowloris)
    t.start()
    for fn in (http1_cases, budget_cases, deep_nesting, h2_cases, forwarder, default_bind):
        try:
            fn()
        except Exception as e:  # noqa: BLE001
            fail("SEC-EXC", "%s raised %r" % (fn.__name__, e))
    t.join()
    check("SEC-009", http_alive() and h2_alive(), "collector alive after every attack")
    sys.exit(1 if FAILS else 0)
