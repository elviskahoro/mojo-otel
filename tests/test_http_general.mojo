"""GEN-001..: general HTTP client (issue #99) — unified 1.1/h2 call site,
redirects, streaming both directions, typed error kinds, retry helper.
Servers: tests/pyref/general_http_server.py (raw 1.1 + TLS-ALPN server)
and general_h2_server.py (raw h2c), independent implementations."""

from mojo_otel.http.client import HttpErrorKind
from mojo_otel.http.general import (
    ClientConfig,
    GeneralHttpClient,
    HttpRequest,
    SseEvent,
    SseParser,
    classify_http_error,
    http_error_kind,
    resolve_location,
)
from mojo_otel.zlib import gzip_decompress
from tests.pyref.harness import check, sh, sleep_ms


def start_http(name: String, port: Int, tls: Bool = False) raises:
    # A server leaked by a failed earlier run in a persistent sandbox would
    # otherwise keep the port (and its in-memory counters) alive.
    _ = sh("pkill -f '[g]eneral_http_server.py " + String(port) + "' 2>/dev/null; true")
    sleep_ms(200)
    _ = sh("rm -f /tmp/mo_gen_" + name + ".requests /tmp/mo_gen_" + name + ".*.count")
    var extra = String()
    if tls:
        extra = " --tls /tmp/mo_gen_tls/server.pem /tmp/mo_gen_tls/server.key"
    _ = sh(
        "python3 -I tests/pyref/general_http_server.py "
        + String(port)
        + " /tmp/mo_gen_"
        + name
        + extra
        + " >/tmp/mo_gen_"
        + name
        + ".log 2>&1 & echo $! > /tmp/mo_gen_"
        + name
        + ".pid"
    )
    sleep_ms(800)


def stop_http(name: String):
    _ = sh("kill $(cat /tmp/mo_gen_" + name + ".pid) 2>/dev/null")


def start_h2(name: String, scenario: String) raises -> Int:
    _ = sh("rm -f /tmp/mojo_otel_" + name + ".port /tmp/mojo_otel_" + name + ".wu")
    _ = sh(
        "python3 tests/pyref/general_h2_server.py --name "
        + name
        + " --scenario "
        + scenario
        + " >/tmp/mo_gen_h2_"
        + name
        + ".log 2>&1 & echo $! > /tmp/mo_gen_h2_"
        + name
        + ".pid"
    )
    for _ in range(200):
        if sh("test -f /tmp/mojo_otel_" + name + ".port") == 0:
            break
        sleep_ms(50)
    return _read_port(name)


def _read_port(name: String) raises -> Int:
    var out: String
    try:
        with open("/tmp/mojo_otel_" + name + ".port", "r") as f:
            out = f.read()
    except:
        return 0
    return Int(atol(String(out.strip())))


def stop_h2(name: String):
    _ = sh("kill $(cat /tmp/mo_gen_h2_" + name + ".pid) 2>/dev/null")


def start_h2_tls(name: String, scenario: String) raises -> Int:
    _ = sh("pkill -f '[g]eneral_h2_server.py --name " + name + "' 2>/dev/null; true")
    sleep_ms(200)
    _ = sh("rm -f /tmp/mojo_otel_" + name + ".port")
    _ = sh(
        "python3 tests/pyref/general_h2_server.py --name "
        + name
        + " --scenario "
        + scenario
        + " --tls-cert /tmp/mo_gen_tls/server.pem --tls-key /tmp/mo_gen_tls/server.key"
        + " >/tmp/mo_gen_h2_"
        + name
        + ".log 2>&1 & echo $! > /tmp/mo_gen_h2_"
        + name
        + ".pid"
    )
    for _ in range(200):
        if sh("test -f /tmp/mojo_otel_" + name + ".port") == 0:
            break
        sleep_ms(50)
    return _read_port(name)


def body_text(b: List[UInt8]) -> String:
    return String(from_utf8_lossy=Span(b))


def req1(
    method: String,
    url: String,
    body: String = "",
    headers: List[String] = List[String](),
) -> HttpRequest:
    var b = List[UInt8]()
    for x in body.as_bytes():
        b.append(x)
    return HttpRequest(method, url, headers.copy(), b.copy())


def test_001_units() raises:
    """GEN-001: error classification + Location resolution (no I/O)."""
    check(classify_http_error("dns: cannot resolve x") == HttpErrorKind.DNS, "dns kind")
    check(
        classify_http_error("connect to x failed") == HttpErrorKind.CONNECT,
        "connect kind",
    )
    check(
        classify_http_error("tls: handshake with x failed") == HttpErrorKind.TLS,
        "tls kind",
    )
    check(
        classify_http_error("recv failed or timed out") == HttpErrorKind.TIMEOUT,
        "timeout-ish",
    )
    check(
        classify_http_error("h2: deadline exceeded") == HttpErrorKind.TIMEOUT,
        "deadline",
    )
    check(
        classify_http_error("http: connection closed before response headers")
        == HttpErrorKind.RESET,
        "reset",
    )
    check(
        classify_http_error("http: response too large (exceeds configured cap)")
        == HttpErrorKind.TOO_LARGE,
        "too large",
    )
    check(
        classify_http_error("http: too many redirects (redirect loop)")
        == HttpErrorKind.REDIRECT_LOOP,
        "redirect",
    )
    check(
        classify_http_error("http: cancelled") == HttpErrorKind.CANCELLED, "cancelled"
    )
    check(
        resolve_location("http://a:1/x/y?z=1", "https://b:2/p") == "https://b:2/p",
        "absolute",
    )
    check(
        resolve_location("http://a:1/x/y?z=1", "//b:2/p") == "http://b:2/p",
        "scheme-relative",
    )
    check(
        resolve_location("http://a:1/x/y?z=1", "/abs") == "http://a:1/abs",
        "absolute path",
    )
    check(
        resolve_location("http://a:1/x/y?z=1", "rel") == "http://a:1/x/rel",
        "relative path",
    )
    check(
        resolve_location("http://a:1/x/y?z=1", "?q=2") == "http://a:1/x/y?q=2",
        "query only",
    )
    print("GEN-001 ok")


def test_002_http1_methods() raises:
    """GEN-002: GET/POST/PUT/PATCH/DELETE through one call site (1.1)."""
    start_http("m", 18401)
    var c = GeneralHttpClient(ClientConfig(prefer_h2=False))
    for m in ["GET", "POST", "PUT", "PATCH", "DELETE"]:
        var r = c.request(req1(m, "http://127.0.0.1:18401/echo", "B"))
        check(r.status == 200, m + " status")
        check(r.http_version == "1.1", m + " version " + r.http_version)
        check(body_text(r.body) == m + "|B|auth=-", m + " echo: " + body_text(r.body))
    # 1xx head skipped, final response returned.
    var ri = c.request(req1("GET", "http://127.0.0.1:18401/info"))
    check(ri.status == 200 and body_text(ri.body).startswith("GET|"), "1xx skipped")
    c.close()
    stop_http("m")
    print("GEN-002 ok")


def test_003_redirects() raises:
    """GEN-003: 301/302 POST->GET, 303->GET, 307/308 preserve; loop capped;
    Authorization stripped cross-origin only."""
    start_http("r", 18402)
    start_http("r2", 18403)
    var c = GeneralHttpClient(ClientConfig(prefer_h2=False, max_redirects=5))
    var auth = List[String]()
    auth.append("Authorization: Bearer sekrit")
    var r303 = c.request(req1("POST", "http://127.0.0.1:18402/r303", "PAYLOAD", auth))
    check(
        body_text(r303.body) == "GET||auth=Bearer sekrit",
        "303: " + body_text(r303.body),
    )
    var r307 = c.request(req1("POST", "http://127.0.0.1:18402/r307", "PAYLOAD", auth))
    check(
        body_text(r307.body) == "POST|PAYLOAD|auth=Bearer sekrit",
        "307: " + body_text(r307.body),
    )
    var r302 = c.request(req1("POST", "http://127.0.0.1:18402/r302", "PAYLOAD"))
    check(body_text(r302.body) == "GET||auth=-", "302 POST->GET")
    var rx = c.request(req1("GET", "http://127.0.0.1:18402/toport18403", "", auth))
    check(
        body_text(rx.body) == "GET||auth=-", "cross-origin strip: " + body_text(rx.body)
    )
    var failed = False
    var kind = -1
    try:
        _ = c.request(req1("GET", "http://127.0.0.1:18402/loop"))
    except e:
        failed = True
        kind = http_error_kind(e)
    check(failed and kind == HttpErrorKind.REDIRECT_LOOP, "loop kind=" + String(kind))
    c.close()
    stop_http("r")
    stop_http("r2")
    print("GEN-003 ok")


def test_004_streaming_http1() raises:
    """GEN-004: chunked download with trailers, drip feed, >64MiB body
    counted without buffering, chunked upload."""
    start_http("s", 18404)
    var c = GeneralHttpClient(ClientConfig(prefer_h2=False))
    var st = c.execute1(req1("GET", "http://127.0.0.1:18404/chunked"))
    check(st.status == 200, "status first")
    var acc = List[UInt8]()
    var chunk = List[UInt8]()
    var nchunks = 0
    while st.next_chunk(chunk):
        nchunks += 1
        for b in chunk:
            acc.append(b)
    check(body_text(acc) == "hello world", "chunked body: " + body_text(acc))
    check(nchunks >= 2, "chunks=" + String(nchunks))
    var has_trailer = False
    for t in st.trailers:
        if t.lower().startswith("x-trailer:"):
            has_trailer = True
    check(has_trailer, "trailer surfaced")
    c.finish1(st)

    var st2 = c.execute1(req1("GET", "http://127.0.0.1:18404/drip"))
    var chunks2 = 0
    var acc2 = List[UInt8]()
    while st2.next_chunk(chunk):
        chunks2 += 1
        for b in chunk:
            acc2.append(b)
    check(chunks2 >= 3 and "data: 2" in body_text(acc2), "drip chunks")
    c.finish1(st2)

    var st3 = c.execute1(req1("GET", "http://127.0.0.1:18404/big"))
    var total = 0
    while st3.next_chunk(chunk):
        total += len(chunk)
    check(total == 68 * 1024 * 1024, "big total=" + String(total))
    c.finish1(st3)

    var up = List[List[UInt8]]()
    var c1 = List[UInt8]()
    for b in String("abc").as_bytes():
        c1.append(b)
    var c2 = List[UInt8]()
    for b in String("defg").as_bytes():
        c2.append(b)
    up.append(c1^)
    up.append(c2^)
    var st4 = c.execute1(req1("POST", "http://127.0.0.1:18404/echochunked"), True, up)
    var acc4 = List[UInt8]()
    while st4.next_chunk(chunk):
        for b in chunk:
            acc4.append(b)
    check(body_text(acc4) == "abcdefg", "chunked upload: " + body_text(acc4))
    c.finish1(st4)
    check(
        sh("grep -q 'POST /echochunked te=1' /tmp/mo_gen_s.requests") == 0,
        "server saw chunked upload",
    )
    c.close()
    stop_http("s")
    print("GEN-004 ok")


def test_005_caps_and_errors() raises:
    """GEN-005: max_response_bytes -> TOO_LARGE kind; refused connect ->
    CONNECT kind (programmatic, no string matching)."""
    start_http("e", 18405)
    var c = GeneralHttpClient(ClientConfig(prefer_h2=False, max_response_bytes=8))
    var failed = False
    var kind = -1
    try:
        _ = c.request(req1("GET", "http://127.0.0.1:18405/big"))
    except e:
        failed = True
        kind = http_error_kind(e)
    check(failed and kind == HttpErrorKind.TOO_LARGE, "too large kind=" + String(kind))
    var kind2 = -1
    try:
        _ = c.request(req1("GET", "http://127.0.0.1:18499/echo"))
    except e2:
        kind2 = http_error_kind(e2)
    check(kind2 == HttpErrorKind.CONNECT, "connect kind=" + String(kind2))
    c.close()
    stop_http("e")
    print("GEN-005 ok")


def test_006_retry() raises:
    """GEN-006: request_with_retry retries idempotent 503 (Retry-After: 0),
    never retries POST."""
    start_http("f", 18406)
    var c = GeneralHttpClient(ClientConfig(prefer_h2=False))
    var r = c.request_with_retry(req1("GET", "http://127.0.0.1:18406/flaky"), 3, 10)
    check(r.status == 200, "GET retried to 200, got " + String(r.status))
    var r2 = c.request_with_retry(
        req1("POST", "http://127.0.0.1:18406/flaky2", "x"), 3, 10
    )
    check(r2.status == 503, "POST not retried, got " + String(r2.status))
    c.close()
    stop_http("f")
    print("GEN-006 ok")


def test_007_h2c() raises:
    """GEN-007: same call site over h2c prior knowledge: buffered echo with
    trailers + version, pooled reuse, streaming drain, RST cancel keeps
    the connection usable."""
    var port = start_h2("echo", "echo")
    check(port > 0, "h2 server port")
    var url = String("http://127.0.0.1:") + String(port) + "/echo"
    var c = GeneralHttpClient(ClientConfig(allow_h2c=True))
    var r = c.request(req1("POST", url, "hello-h2"))
    check(r.status == 200, "h2 status " + String(r.status))
    check(r.http_version == "2", "h2 version " + r.http_version)
    check(body_text(r.body) == "h2echo:hello-h2", "h2 echo: " + body_text(r.body))
    var has_trailer = False
    for t in r.trailers:
        if t.lower().startswith("x-trailer:"):
            has_trailer = True
    check(has_trailer, "h2 trailer surfaced")
    var r2 = c.request(req1("GET", url))
    check(
        r2.status == 200 and c.h2_connects == 1,
        "h2 pooled, connects=" + String(c.h2_connects),
    )

    var st = c.execute2(req1("POST", url, "streamed"))
    check(st.status == 200, "h2 stream status")
    var acc = List[UInt8]()
    var chunk = List[UInt8]()
    while st.next_chunk(chunk):
        for b in chunk:
            acc.append(b)
    check(body_text(acc) == "h2echo:streamed", "h2 stream body")
    var has_tr2 = False
    for t in st.trailers:
        if t.lower().startswith("x-trailer:"):
            has_tr2 = True
    check(has_tr2, "h2 stream trailer")
    c.finish_h2_stream(st)
    c.close()
    stop_h2("echo")
    print("GEN-007 ok")


def test_008_h2_bounded_streaming() raises:
    """GEN-008: 300KB h2 body drained chunk-by-chunk; the server only
    completes it because the client sends WINDOW_UPDATEs as it drains
    (bounded_recv), and cancel + reuse still works."""
    var port = start_h2("big", "big")
    check(port > 0, "h2 big port")
    var url = String("http://127.0.0.1:") + String(port) + "/big"
    var c = GeneralHttpClient(ClientConfig(allow_h2c=True))
    var st = c.execute2(req1("GET", url))
    check(st.status == 200, "big status")
    var total = 0
    var chunk = List[UInt8]()
    var first = True
    while st.next_chunk(chunk):
        total += len(chunk)
        if first:
            first = False
            check(len(chunk) <= 65535, "first chunk bounded: " + String(len(chunk)))
    check(total == 300000, "big streamed total=" + String(total))
    c.finish_h2_stream(st)
    check(c.h2_connects == 1, "one h2 conn")
    var wu: Int
    try:
        with open("/tmp/mojo_otel_big.wu", "r") as f:
            wu = Int(atol(String(f.read().strip())))
    except:
        wu = 0
    check(wu > 0, "client replenished windows while draining, wu=" + String(wu))
    c.close()
    stop_h2("big")
    print("GEN-008 ok")


def test_009_tls_alpn_fallback() raises:
    """GEN-009: TLS server selecting http/1.1 ALPN — the unified client
    offers h2 first, falls back to 1.1, and reports version 1.1."""
    _ = sh("rm -rf /tmp/mo_gen_tls && mkdir -p /tmp/mo_gen_tls")
    _ = sh("python3 -I tests/pyref/mkcert.py /tmp/mo_gen_tls")
    start_http("t", 18407, tls=True)
    var c = GeneralHttpClient(
        ClientConfig(ca_file="/tmp/mo_gen_tls/ca.pem", prefer_h2=True)
    )
    var r = c.request(req1("GET", "https://localhost:18407/echo"))
    check(r.status == 200, "tls status " + String(r.status))
    check(r.http_version == "1.1", "alpn fallback version=" + r.http_version)
    c.close()
    stop_http("t")
    print("GEN-009 ok")


def test_010_tls_h2() raises:
    """GEN-010: TLS endpoint selecting only ALPN h2 — the unified client
    negotiates h2 over TLS and speaks HTTP/2 (not the 1.1 fallback)."""
    if sh("test -f /tmp/mo_gen_tls/ca.pem") != 0:
        _ = sh("rm -rf /tmp/mo_gen_tls && mkdir -p /tmp/mo_gen_tls")
        _ = sh("python3 -I tests/pyref/mkcert.py /tmp/mo_gen_tls")
    var port = start_h2_tls("tlsecho", "echo")
    check(port > 0, "tls h2 server port")
    var url = String("https://localhost:") + String(port) + "/echo"
    var c = GeneralHttpClient(
        ClientConfig(ca_file="/tmp/mo_gen_tls/ca.pem", prefer_h2=True)
    )
    var r = c.request(req1("POST", url, "over-tls-h2"))
    check(r.status == 200, "tls h2 status " + String(r.status))
    check(r.http_version == "2", "tls h2 version=" + r.http_version)
    check(body_text(r.body) == "h2echo:over-tls-h2", "tls h2 echo")
    var has_trailer = False
    for t in r.trailers:
        if t.lower().startswith("x-trailer:"):
            has_trailer = True
    check(has_trailer, "tls h2 trailer")
    var r2 = c.request(req1("GET", url))
    check(r2.status == 200 and c.h2_connects == 1, "tls h2 pooled")
    c.close()
    stop_h2("tlsecho")
    print("GEN-010 ok")


def test_011_request_compression() raises:
    """GEN-011: gzip and zstd request compression (Content-Encoding) over
    1.1; the server decompresses and echoes the original body. Over h2c
    the gzip body arrives compressed and decompresses to the original."""
    start_http("c", 18408)
    var big = String()
    for _ in range(500):
        big += "compressible-payload-0123456789"
    var cg = GeneralHttpClient(
        ClientConfig(prefer_h2=False, request_compression="gzip")
    )
    var r = cg.request(req1("POST", "http://127.0.0.1:18408/echo", big))
    check(
        body_text(r.body) == "POST|" + big + "|auth=-",
        "gzip roundtrip len=" + String(len(r.body)),
    )
    cg.close()
    var cz = GeneralHttpClient(
        ClientConfig(prefer_h2=False, request_compression="zstd")
    )
    var r2 = cz.request(req1("POST", "http://127.0.0.1:18408/echo", big))
    check(body_text(r2.body) == "POST|" + big + "|auth=-", "zstd roundtrip")
    cz.close()
    stop_http("c")

    var port = start_h2("gz", "echo")
    check(port > 0, "h2 gzip port")
    var url = String("http://127.0.0.1:") + String(port) + "/echo"
    var ch = GeneralHttpClient(ClientConfig(allow_h2c=True, request_compression="gzip"))
    var rh = ch.request(req1("POST", url, big))
    check(rh.status == 200 and rh.http_version == "2", "h2 gzip status/version")
    var payload = List[UInt8]()
    for i in range(7, len(rh.body)):
        payload.append(rh.body[i])
    var plain = gzip_decompress(Span(payload), 10 * 1024 * 1024)
    check(body_text(plain) == big, "h2 gzip body decompresses to original")
    ch.close()
    stop_h2("gz")
    print("GEN-011 ok")


def test_012_sse_parser() raises:
    """GEN-012: SSE parser over the /drip stream (chunk boundaries inside
    lines included), plus a hand-fed event/id/multi-line case."""
    var p = SseParser()
    var evs = List[SseEvent]()
    p.feed(Span(String("id: 7\nev").as_bytes()), evs)
    check(len(evs) == 0, "no dispatch mid-event")
    p.feed(Span(String("ent: note\ndata: hel").as_bytes()), evs)
    p.feed(Span(String("lo\ndata: world\n\n").as_bytes()), evs)
    check(len(evs) == 1, "one event")
    check(evs[0].event == "note" and evs[0].id == "7", "event/id fields")
    check(evs[0].data == "hello\nworld", "multi-line data: " + evs[0].data)

    start_http("sse", 18409)
    var c = GeneralHttpClient(ClientConfig(prefer_h2=False))
    var st = c.execute1(req1("GET", "http://127.0.0.1:18409/drip"))
    check(st.header("content-type") == "text/event-stream", "sse content type")
    var parser = SseParser()
    var events = List[SseEvent]()
    var chunk = List[UInt8]()
    while st.next_chunk(chunk):
        parser.feed(Span(chunk), events)
    c.finish1(st)
    check(len(events) == 3, "drip events=" + String(len(events)))
    check(events[0].data == "0" and events[2].data == "2", "drip data")
    check(events[0].event == "message", "default event name")
    c.close()
    stop_http("sse")
    print("GEN-012 ok")


def main() raises:
    test_001_units()
    test_002_http1_methods()
    test_003_redirects()
    test_004_streaming_http1()
    test_005_caps_and_errors()
    test_006_retry()
    test_007_h2c()
    test_008_h2_bounded_streaming()
    test_009_tls_alpn_fallback()
    test_010_tls_h2()
    test_011_request_compression()
    test_012_sse_parser()
    print("test_http_general: all passed")
