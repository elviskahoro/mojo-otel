"""Client side of tests/test_server_grpc.mojo (SRV-3xx): grpcio and curl
against our GrpcServer. usage: srv_grpc_client.py PORT TLSPORT CA"""
import os, queue, subprocess, sys, threading, time, traceback
import grpc

open("/tmp/mo_srv_grpc/zero5.bin", "wb").write(b"\0" * 5)
PORT, TLSPORT, CA = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
failed = []
I = lambda b: b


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


ch = grpc.insecure_channel("127.0.0.1:%d" % PORT, options=[("grpc.max_receive_message_length", 64 << 20)])
def uu(path, c=ch): return c.unary_unary(path, request_serializer=I, response_deserializer=I)
def ss(path, c=ch): return c.stream_stream(path, request_serializer=I, response_deserializer=I)
def us(path, c=ch): return c.unary_stream(path, request_serializer=I, response_deserializer=I)
def su(path, c=ch): return c.stream_unary(path, request_serializer=I, response_deserializer=I)


@case("SRV-300 unary echo, empty and large messages")
def _():
    f = uu("/t.E/Unary")
    assert f(b"hello", timeout=5) == b"hello"
    assert f(b"", timeout=5) == b""
    big = os.urandom(3_000_000)
    assert f(big, timeout=20) == big


@case("SRV-301 bidi streaming with >64KB payloads")
def _():
    msgs = [os.urandom(n) for n in (10, 70000, 200000, 1, 1_000_000, 65535, 65536)]
    out = list(ss("/t.E/Bidi")(iter(msgs), timeout=30))
    assert out == msgs


@case("SRV-302 client streaming and server streaming")
def _():
    msgs = [b"a" * 100000, b"b" * 5, b"c" * 70000]
    assert su("/t.E/ClientStream")(iter(msgs), timeout=10) == str(sum(map(len, msgs))).encode()
    out = list(us("/t.E/ServerStream")(b"250", timeout=10))
    assert len(out) == 250 and all(m == bytes([k & 255]) * 1000 for k, m in enumerate(out))


@case("SRV-303 error status and message (percent-encoded)")
def _():
    try:
        uu("/t.E/Fail")(b"x", timeout=5)
        raise AssertionError("no error")
    except grpc.RpcError as e:
        assert e.code() == grpc.StatusCode.NOT_FOUND and e.details() == "missing thing 100%", (e.code(), e.details())
    try:
        uu("/t.E/Nope")(b"x", timeout=5)
        raise AssertionError("no error")
    except grpc.RpcError as e:
        assert e.code() == grpc.StatusCode.UNIMPLEMENTED, e.code()
    assert uu("/t.E/Unary")(b"still alive", timeout=5) == b"still alive"


@case("SRV-304 server-side deadline (grpc-timeout) and cancellation")
def _():
    t0 = time.time()
    q = queue.Queue()
    def gen():
        yield b"hold"
        time.sleep(3)
    try:
        list(ss("/t.E/Slow")(gen(), timeout=0.6))
        raise AssertionError("no error")
    except grpc.RpcError as e:
        assert e.code() == grpc.StatusCode.DEADLINE_EXCEEDED, e.code()
    assert time.time() - t0 < 3
    # cancel from the client
    call = ss("/t.E/Slow")(gen(), timeout=20)
    time.sleep(0.2)
    call.cancel()
    time.sleep(0.2)


@case("SRV-305 gzip compressed requests and replies")
def _():
    f = uu("/t.E/Unary")
    data = (b"compressible " * 50000)
    r = f(data, timeout=10, compression=grpc.Compression.Gzip)
    assert r == data
    out = list(ss("/t.E/Bidi")(iter([data, b"x" * 1000]), timeout=10, compression=grpc.Compression.Gzip))
    assert out == [data, b"x" * 1000]
    c2 = grpc.insecure_channel("127.0.0.1:%d" % PORT, compression=grpc.Compression.Gzip)
    assert uu("/t.E/Unary", c2)(b"chan gzip", timeout=5) == b"chan gzip"


@case("SRV-306 max message size enforced both ways")
def _():
    f = uu("/t.E/Unary")
    try:
        f(os.urandom(5_000_000), timeout=20)
        raise AssertionError("no error")
    except grpc.RpcError as e:
        assert e.code() == grpc.StatusCode.RESOURCE_EXHAUSTED, e.code()
    big = uu("/t.E/Big")(b"x", timeout=20)
    assert len(big) == 3000000
    assert uu("/t.E/Unary")(b"ok", timeout=5) == b"ok"


@case("SRV-307 concurrent streams and calls on one connection")
def _():
    errs = []
    def worker(k):
        try:
            msgs = [os.urandom(30000 + k) for _ in range(6)]
            out = list(ss("/t.E/Bidi")(iter(msgs), timeout=30))
            assert out == msgs
            d = os.urandom(150000)
            assert uu("/t.E/Unary")(d, timeout=30) == d
        except Exception as e:
            errs.append(repr(e))
    ts = [threading.Thread(target=worker, args=(k,)) for k in range(30)]
    [t.start() for t in ts]
    [t.join() for t in ts]
    assert not errs, errs[:3]


@case("SRV-308 curl h2c prior knowledge (non-gRPC request rejected cleanly)")
def _():
    p = subprocess.run(["curl", "-s", "--max-time", "5", "--http2-prior-knowledge", "-o", "/dev/null",
                        "-w", "%{http_code} %{http_version}", "-H", "content-type: text/plain", "-d", "x",
                        "http://127.0.0.1:%d/t.E/Unary" % PORT], capture_output=True, text=True)
    assert p.stdout == "415 2", (p.stdout, p.stderr)
    p = subprocess.run(["curl", "-s", "--max-time", "5", "--http2-prior-knowledge", "-o", "/dev/null",
                        "-w", "%{http_code}", "-H", "content-type: application/grpc", "--data-binary", "@/tmp/mo_srv_grpc/zero5.bin",
                        "http://127.0.0.1:%d/t.E/Unary" % PORT], capture_output=True, text=True)
    assert p.stdout == "200", (p.stdout, p.stderr)


@case("SRV-309 many sequential calls (HPACK dynamic table reuse, window updates)")
def _():
    f = uu("/t.E/Unary")
    for i in range(300):
        d = os.urandom(5000)
        assert f(d, timeout=5) == d


@case("SRV-320 TLS with ALPN h2 (verified), 400KB bidi")
def _():
    creds = grpc.ssl_channel_credentials(open(CA, "rb").read())
    c = grpc.secure_channel("localhost:%d" % TLSPORT, creds)
    msgs = [os.urandom(n) for n in (10, 400000, 70000)]
    assert list(ss("/t.E/Bidi", c)(iter(msgs), timeout=20)) == msgs
    try:
        uu("/t.E/Fail", c)(b"x", timeout=5)
    except grpc.RpcError as e:
        assert e.code() == grpc.StatusCode.NOT_FOUND
    # wrong CA is rejected
    bad = grpc.secure_channel("localhost:%d" % TLSPORT, grpc.ssl_channel_credentials())
    try:
        uu("/t.E/Unary", bad)(b"x", timeout=5)
        raise AssertionError("expected failure")
    except grpc.RpcError as e:
        assert e.code() == grpc.StatusCode.UNAVAILABLE, e.code()


@case("SRV-321 TLS via curl negotiates h2 by ALPN")
def _():
    p = subprocess.run(["curl", "-s", "--max-time", "5", "--cacert", CA, "--http2", "-o", "/dev/null",
                        "-w", "%{http_code} %{http_version}", "-H", "content-type: application/grpc",
                        "--data-binary", "@/tmp/mo_srv_grpc/zero5.bin", "https://localhost:%d/t.E/Unary" % TLSPORT], capture_output=True, text=True)
    assert p.stdout == "200 2", (p.stdout, p.stderr)


sys.exit(1 if failed else 0)
