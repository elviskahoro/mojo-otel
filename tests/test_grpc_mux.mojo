"""GRPC-MUX-001..007: many concurrent calls on one gRPC channel (one HTTP/2
connection) against a real grpcio server, plain and TLS."""

from std.time import monotonic

from mojo_otel.grpc.client import GrpcCall, GrpcChannel
from tests.pyref.harness import (
    ca_path,
    check,
    payload,
    same,
    start_grpc_server,
    stop_server,
)


def interleaved_echo(mut ch: GrpcChannel, n: Int, rounds: Int, size: Int) raises:
    var calls = List[GrpcCall]()
    for _i in range(n):
        calls.append(ch.open_call("/test.Echo/Bidi"))
    for r in range(rounds):
        var sent = List[List[UInt8]]()
        for i in range(n):
            var m = payload(size + i * 1000 + r, i * 31 + r)
            ch.call_send(calls[i], Span(m))
            sent.append(m^)
        for i in range(n):
            var got = List[UInt8]()
            check(ch.call_recv(calls[i], got), "recv call " + String(i))
            check(same(sent[i], got), "echo mismatch call " + String(i))
    for i in range(n):
        ch.call_close_send(calls[i])
    for i in range(n):
        ch.call_wait(calls[i])
        check(calls[i].status_code == 0, "status ok call " + String(i))


def test_001_interleaved_8(port: Int) raises:
    """GRPC-MUX-001: 8 interleaved bidi calls, 3 rounds of >64KB messages each
    (stream and connection flow control with all calls in flight)."""
    var ch = GrpcChannel("127.0.0.1", port)
    interleaved_echo(ch, 8, 3, 70000)
    ch.close()


def test_002_out_of_order(port: Int) raises:
    """GRPC-MUX-002: calls finish out of order; the fast ones complete while
    the slow one is awaited, in parallel (total ~ slowest, not the sum)."""
    var ch = GrpcChannel("127.0.0.1", port)
    var delays = [900, 400, 0]
    var calls = List[GrpcCall]()
    var t0 = Int(monotonic())
    for i in range(3):
        calls.append(ch.open_call("/test.Echo/DelayEcho"))
        var d = String(delays[i])
        ch.call_send(calls[i], d.as_bytes())
        var m = payload(1000 + i, i)
        ch.call_send(calls[i], Span(m), True)
    var r = List[UInt8]()
    check(ch.call_recv(calls[0], r), "slow call message")
    var el = (Int(monotonic()) - t0) // 1000000
    check(el >= 800, "slow call took its delay: " + String(el))
    check(ch.h2.streams[calls[2].slot].remote_closed, "fast call completed first")
    check(len(r) == 1000, "slow payload")
    check(ch.call_recv(calls[2], r) and len(r) == 1002, "fast payload")
    check(ch.call_recv(calls[1], r) and len(r) == 1001, "mid payload")
    for i in range(3):
        ch.call_wait(calls[i])
        check(calls[i].status_code == 0, "ok " + String(i))
    check(el < 1200, "parallel, not serial: " + String(el))
    ch.close()


def test_003_one_fails(port: Int) raises:
    """GRPC-MUX-003: one call ends with NOT_FOUND; the others are unaffected."""
    var ch = GrpcChannel("127.0.0.1", port)
    var a = ch.open_call("/test.Echo/Bidi")
    var bad = ch.open_call("/test.Echo/Fail")
    var b = ch.open_call("/test.Echo/Bidi")
    var m = payload(90000, 1)
    ch.call_send(a, Span(m))
    ch.call_send(bad, Span(m))
    ch.call_send(b, Span(m))
    var r = List[UInt8]()
    check(not ch.call_recv(bad, r), "failing call has no message")
    check(bad.status_code == 5, "NOT_FOUND, got " + String(bad.status_code))
    check(bad.status_message == "missing thing 100%", "message: " + bad.status_message)
    check(ch.call_recv(a, r) and same(r, m), "a echo")
    check(ch.call_recv(b, r) and same(r, m), "b echo")
    ch.call_close_send(a)
    ch.call_close_send(b)
    ch.call_wait(a)
    ch.call_wait(b)
    check(a.status_code == 0 and b.status_code == 0, "others ok")
    ch.close()


def test_004_rst_one(port: Int) raises:
    """GRPC-MUX-004: the server cancels one RPC (RST_STREAM); only that call fails."""
    var ch = GrpcChannel("127.0.0.1", port)
    var a = ch.open_call("/test.Echo/Bidi")
    var x = ch.open_call("/test.Echo/Cancel")
    var m = payload(1000, 2)
    ch.call_send(a, Span(m))
    ch.call_send(x, Span(m))
    var r = List[UInt8]()
    check(not ch.call_recv(x, r), "cancelled call has no message")
    check(
        x.status_code != 0 and x.status_code != -1, "non-OK: " + String(x.status_code)
    )
    check(ch.call_recv(a, r) and same(r, m), "other call echo")
    ch.call_close_send(a)
    ch.call_wait(a)
    check(a.status_code == 0, "other call ok")
    # the channel is still usable
    var b = ch.open_call("/test.Echo/Bidi")
    ch.call_send(b, Span(m), True)
    check(ch.call_recv(b, r) and same(r, m), "new call after RST")
    ch.call_wait(b)
    ch.close()


def test_005_max_concurrent_streams() raises:
    """GRPC-MUX-005: server grpc.max_concurrent_streams=2: 6 calls all succeed
    and never more than 2 are open at once (open_call queues)."""
    var port = start_grpc_server("mx2", extra="--max-streams 2")
    try:
        var ch = GrpcChannel("127.0.0.1", port)
        var calls = List[GrpcCall]()
        var maxopen = 0
        for i in range(6):
            calls.append(ch.open_call("/test.Echo/UnaryLen"))
            maxopen = max(maxopen, ch.h2.active_calls())
            var m = payload(80000 + i, i)
            ch.call_send(calls[i], Span(m), True)
        check(
            ch.h2.peer_max_streams == 2, "peer limit " + String(ch.h2.peer_max_streams)
        )
        check(maxopen <= 2, "never above 2 open: " + String(maxopen))
        var r = List[UInt8]()
        for i in range(6):
            check(
                ch.call_recv(calls[i], r),
                "reply "
                + String(i)
                + " st="
                + String(calls[i].status_code)
                + " "
                + calls[i].status_message,
            )
            check(String(unsafe_from_utf8=Span(r)) == String(80000 + i), "len reply")
            ch.call_wait(calls[i])
            check(calls[i].status_code == 0, "ok " + String(i))
        ch.close()
    except e:
        stop_server("mx2")
        raise e^
    stop_server("mx2")


def test_006_tls(port: Int) raises:
    """GRPC-MUX-006: 4 interleaved >64KB bidi calls over TLS (ALPN h2)."""
    var ch = GrpcChannel("127.0.0.1", port, use_tls=True, ca_file=ca_path("mux_t"))
    interleaved_echo(ch, 4, 2, 100000)
    ch.close()


def test_007_per_call_deadline(port: Int) raises:
    """GRPC-MUX-007: a call that hits its deadline gets DEADLINE_EXCEEDED
    while a concurrent call on the same channel completes normally."""
    var ch = GrpcChannel("127.0.0.1", port)
    var slow = ch.open_call("/test.Echo/Slow", deadline_ms=300)
    var ok = ch.open_call("/test.Echo/Bidi")
    var m = payload(2000, 3)
    ch.call_send(slow, Span(m))
    ch.call_send(ok, Span(m))
    var r = List[UInt8]()
    check(not ch.call_recv(slow, r), "slow call ends")
    check(slow.status_code == 4, "DEADLINE_EXCEEDED, got " + String(slow.status_code))
    check(ch.call_recv(ok, r) and same(r, m), "other call still works")
    ch.call_close_send(ok)
    ch.call_wait(ok)
    check(ok.status_code == 0, "ok")
    ch.close()


def main() raises:
    var port = start_grpc_server("mux1")
    var tport = start_grpc_server("mux_t", tls=True)
    try:
        test_001_interleaved_8(port)
        test_002_out_of_order(port)
        test_003_one_fails(port)
        test_004_rst_one(port)
        test_007_per_call_deadline(port)
        test_006_tls(tport)
    except e:
        stop_server("mux1")
        stop_server("mux_t")
        raise e^
    stop_server("mux1")
    stop_server("mux_t")
    test_005_max_concurrent_streams()
    print("test_grpc_mux: all passed")
