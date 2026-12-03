"""Client side of tests/test_server_http.mojo (SRV-1xx): real Python/curl
clients against our HttpServer. usage: srv_http_client.py PORT TLSPORT CA LIMPORT
Prints `ok SRV-nnn` / `FAIL SRV-nnn: why`; exit code 0 only if all passed."""
import gzip, http.client, os, socket, ssl, subprocess, sys, threading, time, traceback, urllib.request

PORT, TLSPORT, CA, LIMPORT = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
failed = []


def case(name):
    def deco(f):
        try:
            f()
            print("ok", name, flush=True)
        except Exception as e:
            failed.append(name)
            print("FAIL", name, repr(e), flush=True)
            traceback.print_exc()
        return f
    return deco


def mkctx():
    ctx = ssl.create_default_context(cafile=CA)
    ctx.verify_flags &= ~ssl.VERIFY_X509_STRICT  # test CA has no AKI
    return ctx


def raw(port=PORT):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    return s, s.makefile("rb")


def read_resp(fp, head=False):
    line = fp.readline()
    if not line:
        raise EOFError("closed")
    parts = line.decode().rstrip("\r\n").split(" ", 2)
    status = int(parts[1])
    hs = {}
    while True:
        l = fp.readline().decode().rstrip("\r\n")
        if not l:
            break
        k, v = l.split(":", 1)
        hs[k.strip().lower()] = v.strip()
    body = b""
    if head or status in (204, 304) or status < 200:
        pass
    elif "content-length" in hs:
        body = fp.read(int(hs["content-length"]))
    return status, hs, body


def post(conn, path, body, headers=None):
    conn.request("POST", path, body=body, headers=headers or {})
    r = conn.getresponse()
    return r.status, r.read(), r


@case("SRV-100 GET with http.client")
def _():
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    c.request("GET", "/hello")
    r = c.getresponse()
    assert r.status == 200 and r.read() == b"hello" and r.getheader("content-type") == "text/plain"
    c.request("GET", "/nope")
    r = c.getresponse()
    assert r.status == 404 and r.read() == b"not found"
    c.close()


@case("SRV-101 keep-alive reuses one connection")
def _():
    s, fp = raw()
    for i in range(5):
        s.sendall(b"GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
        st, hs, body = read_resp(fp)
        assert st == 200 and body == b"hello" and "connection" not in hs, hs
    s.sendall(b"GET /headers HTTP/1.1\r\nHost: x\r\nX-Thing:   padded value  \r\n\r\n")
    st, hs, body = read_resp(fp)
    assert b"x-thing=padded value\n" in body and b"host=x\n" in body, body
    s.close()


@case("SRV-102 pipelined requests answered in order")
def _():
    s, fp = raw()
    paths = ["/status/201", "/hello", "/status/404", "/echo", "/status/202"]
    msg = b""
    for p in paths:
        if p == "/echo":
            msg += b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\n\r\nbody"
        else:
            msg += ("GET %s HTTP/1.1\r\nHost: x\r\n\r\n" % p).encode()
    s.sendall(msg)
    got = [read_resp(fp) for _ in paths]
    assert [g[0] for g in got] == [201, 200, 404, 200, 202], [g[0] for g in got]
    assert got[1][2] == b"hello" and got[3][2] == b"body"
    s.close()


@case("SRV-103 chunked upload (http.client encode_chunked)")
def _():
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    pieces = [os.urandom(n) for n in (1, 100, 5000, 70000, 3)]
    c.request("POST", "/echo?a=b", body=iter(pieces), headers={"Transfer-Encoding": "chunked"}, encode_chunked=True)
    r = c.getresponse()
    assert r.status == 200 and r.read() == b"".join(pieces)
    assert r.getheader("x-query") == "a=b" and r.getheader("x-method") == "POST"
    c.close()


@case("SRV-104 Content-Length upload 600KB echoed intact")
def _():
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=20)
    data = os.urandom(600000)
    st, body, _r = post(c, "/echo", data, {"Content-Type": "application/octet-stream"})
    assert st == 200 and body == data
    st, body, _r = post(c, "/echo", b"", {})
    assert st == 200 and body == b""
    c.close()


@case("SRV-105 oversized body rejected with 413 (length and chunked)")
def _():
    s, fp = raw()
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5000000\r\n\r\n")
    st, hs, body = read_resp(fp)
    assert st == 413 and hs.get("connection") == "close", (st, hs)
    assert fp.read() == b""  # server closed
    s.close()
    s, fp = raw()
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n")
    chunk = b"%x\r\n" % 100000 + b"z" * 100000 + b"\r\n"
    try:
        for _ in range(30):
            s.sendall(chunk)
    except OSError:
        pass
    st, hs, body = read_resp(fp)
    assert st == 413, st
    s.close()


@case("SRV-106 Expect: 100-continue")
def _():
    s, fp = raw()
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\nExpect: 100-continue\r\n\r\n")
    st, hs, _b = read_resp(fp)
    assert st == 100, st
    s.sendall(b"0123456789")
    st, hs, body = read_resp(fp)
    assert st == 200 and body == b"0123456789"
    s.close()
    # too large: final 413 straight away, no 100
    s, fp = raw()
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 9000000\r\nExpect: 100-continue\r\n\r\n")
    st, hs, _b = read_resp(fp)
    assert st == 413, st
    s.close()
    s, fp = raw()
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nExpect: weird\r\n\r\nx")
    st, hs, _b = read_resp(fp)
    assert st == 417, st
    s.close()
    # curl sends Expect for bodies > 1MB: 1.2MB is over our limit => 413
    open("/tmp/mo_srv_http/big2m.bin", "wb").write(b"z" * 2000000)
    p = subprocess.run(["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "-H", "Expect: 100-continue",
                        "--data-binary", "@/tmp/mo_srv_http/big2m.bin", "--max-time", "8",
                        "http://127.0.0.1:%d/echo" % PORT], capture_output=True, text=True)
    assert p.stdout.strip() == "413", (p.stdout, p.stderr)


@case("SRV-107 slowloris and idle connections are cut by timeouts")
def _():
    t0 = time.time()
    s, fp = raw()
    s.sendall(b"GET /hello HTTP/1.1\r\nHost: x\r\n")
    # trickle a byte every 0.4s: idle timer keeps resetting, request timeout must fire
    closed = False
    while time.time() - t0 < 8:
        try:
            s.sendall(b"X-A: b\r\n"[:1])
        except OSError:
            closed = True
            break
        s.settimeout(0.4)
        try:
            d = s.recv(1000)
            closed = True
            assert d == b"" or d.startswith(b"HTTP/1.1 408"), d
            break
        except socket.timeout:
            pass
    assert closed and time.time() - t0 < 6, time.time() - t0
    s.close()
    t0 = time.time()
    s, fp = raw()
    s.settimeout(8)
    d = s.recv(10)
    assert d == b"" and 1.0 < time.time() - t0 < 5, (d, time.time() - t0)
    s.close()
    # keep-alive connection idle after a response is closed too
    s, fp = raw()
    s.sendall(b"GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
    read_resp(fp)
    t0 = time.time()
    s.settimeout(8)
    assert s.recv(10) == b"" and time.time() - t0 < 5
    s.close()


@case("SRV-108 gzip request bodies decoded; bombs and garbage rejected")
def _():
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    data = (b"otlp-bytes-" * 5000)
    st, body, r = post(c, "/echo", gzip.compress(data), {"Content-Encoding": "gzip"})
    assert st == 200 and body == data and r.getheader("x-gzip") == "1"
    st, body, r = post(c, "/echo", b"not gzip at all", {"Content-Encoding": "gzip"})
    assert st == 400, st
    c.close()
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    st, body, r = post(c, "/echo", gzip.compress(b"\0" * 20_000_000), {"Content-Encoding": "gzip"})
    assert st == 413, st
    c.close()
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    st, body, r = post(c, "/echo", b"x", {"Content-Encoding": "br"})
    assert st == 415, st


@case("SRV-109 gzip response only when accepted")
def _():
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    c.request("GET", "/big", headers={"Accept-Encoding": "gzip"})
    r = c.getresponse()
    d = r.read()
    assert r.getheader("content-encoding") == "gzip" and len(d) < 50000
    assert len(gzip.decompress(d)) == 300000
    c.request("GET", "/big")
    r = c.getresponse()
    d = r.read()
    assert r.getheader("content-encoding") is None and len(d) == 300000
    c.close()


@case("SRV-110 HEAD has headers but no body; Connection: close honoured")
def _():
    s, fp = raw()
    s.sendall(b"HEAD /hello HTTP/1.1\r\nHost: x\r\n\r\nGET /close HTTP/1.1\r\nHost: x\r\n\r\n")
    st, hs, body = read_resp(fp, head=True)
    assert st == 200 and hs["content-length"] == "5" and body == b""
    st, hs, body = read_resp(fp)
    assert body == b"bye" and hs.get("connection") == "close"
    assert fp.read() == b""
    s.close()
    s, fp = raw()
    s.sendall(b"GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    st, hs, body = read_resp(fp)
    assert st == 200 and hs.get("connection") == "close" and fp.read() == b""
    s.close()
    s, fp = raw()
    s.sendall(b"GET /hello HTTP/1.0\r\n\r\n")
    st, hs, body = read_resp(fp)
    assert st == 200 and fp.read() == b""  # 1.0 closes by default
    s.close()


@case("SRV-111 malformed requests get 4xx and the connection closes")
def _():
    cases = [
        (b"GARBAGE\r\n\r\n", 400),
        (b"GET /x HTTP/9.9\r\n\r\n", 400),
        (b"GET /x HTTP/1.1\r\nBad Header: x\r\n\r\n", 400),
        (b"GET /x HTTP/1.1\r\nHost: x\r\n folded\r\n\r\n", 400),
        (b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n", 400),
        (b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: abc\r\n\r\n", 400),
        (b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n", 400),
        (b"POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", 400),
        (b"POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n", 501),
        (b"GET /x HTTP/1.1\r\nHost: x\r\nX-Big: " + b"a" * 40000 + b"\r\n\r\n", 431),
    ]
    for req, want in cases:
        s, fp = raw()
        try:
            s.sendall(req)
        except OSError:
            pass
        st, hs, body = read_resp(fp)
        assert st == want, (req[:40], st, want)
        s.close()
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    c.request("GET", "/raise")
    r = c.getresponse()
    assert r.status == 500 and b"boom" in r.read()
    c.close()
    # a server that survived all of it still answers
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    c.request("GET", "/hello")
    assert c.getresponse().read() == b"hello"
    c.close()


@case("SRV-112 chunked request with trailers and extensions")
def _():
    s, fp = raw()
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n"
              b"5;ext=1\r\nhello\r\n6\r\n world\r\n0\r\nX-Trailer: t\r\n\r\n"
              b"GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
    st, hs, body = read_resp(fp)
    assert st == 200 and body == b"hello world"
    st, hs, body = read_resp(fp)
    assert body == b"hello"
    s.close()


@case("SRV-113 byte-at-a-time request is reassembled")
def _():
    s, fp = raw()
    req = b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 6\r\n\r\nabcdef"
    for i in range(len(req)):
        s.sendall(req[i:i + 1])
        time.sleep(0.003)
    st, hs, body = read_resp(fp)
    assert st == 200 and body == b"abcdef"
    s.close()


@case("SRV-114 many concurrent clients (threads)")
def _():
    errs = []
    def worker(k):
        try:
            c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=20)
            for j in range(10):
                d = os.urandom(20000 + k * 1000)
                st, body, _r = post(c, "/echo", d)
                assert st == 200 and body == d
            c.close()
        except Exception as e:
            errs.append(repr(e))
    ts = [threading.Thread(target=worker, args=(k,)) for k in range(20)]
    [t.start() for t in ts]
    [t.join() for t in ts]
    assert not errs, errs[:3]


@case("SRV-115 urllib client")
def _():
    req = urllib.request.Request("http://127.0.0.1:%d/echo" % PORT, data=b"urllib body", method="POST")
    with urllib.request.urlopen(req, timeout=10) as r:
        assert r.status == 200 and r.read() == b"urllib body"


@case("SRV-116 curl: GET, chunked POST, HTTP/1.0")
def _():
    def curl(*a):
        return subprocess.run(["curl", "-s", "--max-time", "10", *a], capture_output=True)
    assert curl("http://127.0.0.1:%d/hello" % PORT).stdout == b"hello"
    p = curl("-H", "Transfer-Encoding: chunked", "-d", "chunky", "http://127.0.0.1:%d/echo" % PORT)
    assert p.stdout == b"chunky", p
    assert curl("--http1.0", "http://127.0.0.1:%d/hello" % PORT).stdout == b"hello"
    p = curl("--data-binary", "@/etc/passwd", "http://127.0.0.1:%d/echo" % PORT)
    assert p.stdout == open("/etc/passwd", "rb").read()


@case("SRV-120 TLS: verified handshake, ALPN picks http/1.1")
def _():
    ctx = mkctx()
    ctx.set_alpn_protocols(["h2", "http/1.1"])
    c = http.client.HTTPSConnection("localhost", TLSPORT, timeout=10, context=ctx)
    c.request("GET", "/hello")
    r = c.getresponse()
    assert r.status == 200 and r.read() == b"hello"
    assert c.sock.selected_alpn_protocol() == "http/1.1", c.sock.selected_alpn_protocol()
    data = os.urandom(700000)
    st, body, _r = post(c, "/echo", data)
    assert st == 200 and body == data
    st, body, _r = post(c, "/echo", b"again")
    assert body == b"again"
    c.close()
    # untrusted CA is refused by the client; plaintext to the TLS port gets no HTTP answer
    try:
        c = http.client.HTTPSConnection("localhost", TLSPORT, timeout=10, context=ssl.create_default_context())
        c.request("GET", "/hello")
        c.getresponse()
        raise AssertionError("expected certificate failure")
    except ssl.SSLError:
        pass
    s = socket.create_connection(("127.0.0.1", TLSPORT), timeout=5)
    s.sendall(b"GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
    try:
        d = s.recv(100)
    except OSError:
        d = b""
    assert not d.startswith(b"HTTP/1.1 200"), d
    s.close()


@case("SRV-121 TLS: curl (h2 offered, http/1.1 negotiated) and many requests")
def _():
    p = subprocess.run(["curl", "-s", "--max-time", "10", "--cacert", CA, "--http2", "-w", " %{http_version}",
                        "https://localhost:%d/hello" % TLSPORT], capture_output=True, text=True)
    assert p.stdout == "hello 1.1", (p.stdout, p.stderr)
    errs = []
    def worker(k):
        try:
            ctx = mkctx()
            c = http.client.HTTPSConnection("localhost", TLSPORT, timeout=20, context=ctx)
            for j in range(5):
                d = os.urandom(30000)
                st, body, _r = post(c, "/echo", d)
                assert st == 200 and body == d
            c.close()
        except Exception as e:
            errs.append(repr(e))
    ts = [threading.Thread(target=worker, args=(k,)) for k in range(8)]
    [t.start() for t in ts]
    [t.join() for t in ts]
    assert not errs, errs[:3]


@case("SRV-130 connection limit: extra connections are refused")
def _():
    held = []
    for i in range(3):
        s, fp = raw(LIMPORT)
        s.sendall(b"GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
        assert read_resp(fp)[0] == 200
        held.append(s)
    s4, fp4 = raw(LIMPORT)
    s4.settimeout(5)
    try:
        s4.sendall(b"GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
        d = s4.recv(100)
    except OSError:
        d = b""
    assert d == b"", d
    s4.close()
    held[0].close()
    time.sleep(0.5)
    s5, fp5 = raw(LIMPORT)
    s5.sendall(b"GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
    assert read_resp(fp5)[0] == 200
    for s in held[1:] + [s5]:
        s.close()


sys.exit(1 if failed else 0)
