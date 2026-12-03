"""GRPC-001..GRPC-010: gRPC client vs a real grpcio server (plaintext h2c)."""

from std.time import monotonic

from mojo_otel.grpc.client import GrpcChannel
from mojo_otel.h2.hpack import Header
from tests.pyref.harness import (
    check,
    payload,
    same,
    start_grpc_server,
    stop_server,
    text,
)


def test_001_roundtrip_small(port: Int) raises:
    """GRPC-001: 25 small messages echo back in order over one bidi stream."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call("/test.Echo/Bidi")
    for i in range(25):
        var m = payload(i * 3 + 1, i)
        ch.send_message(Span(m))
        var r = List[UInt8]()
        check(ch.recv_message(r), "recv " + String(i))
        check(same(m, r), "echo mismatch " + String(i))
    ch.close_send()
    var r = List[UInt8]()
    check(not ch.recv_message(r), "stream should end")
    check(ch.status_code == 0, "status OK, got " + String(ch.status_code))
    ch.close()


def test_002_large_payloads(port: Int) raises:
    """GRPC-002: 300KB and 1MB messages round-trip (WINDOW_UPDATE both ways)."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call("/test.Echo/Bidi")
    var sizes = [70000, 300000, 1000000, 5]
    for k in range(len(sizes)):
        var m = payload(sizes[k], k)
        ch.send_message(Span(m))
        var r = List[UInt8]()
        check(ch.recv_message(r), "recv large")
        check(same(m, r), "large echo mismatch " + String(sizes[k]))
    ch.close_send()
    var r = List[UInt8]()
    check(not ch.recv_message(r), "end")
    check(ch.status_code == 0, "ok")
    ch.close()


def test_003_server_streams_many(port: Int) raises:
    """GRPC-003: server sends 300 x 1KB messages (>64KB, receive windows)."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call("/test.Echo/Many")
    var req = String("300")
    ch.send_message(req.as_bytes(), True)
    var n = 0
    var r = List[UInt8]()
    while ch.recv_message(r):
        check(len(r) > 1000, "msg len")
        n += 1
    check(n == 300, "got " + String(n))
    check(ch.status_code == 0, "ok")
    ch.close()


def test_004_error_status(port: Int) raises:
    """GRPC-004: non-OK status with percent-encoded message surfaces."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call("/test.Echo/Fail")
    var m = payload(10)
    ch.send_message(Span(m))
    var r = List[UInt8]()
    check(not ch.recv_message(r), "no message expected")
    check(ch.status_code == 5, "NOT_FOUND expected, got " + String(ch.status_code))
    check(ch.status_message == "missing thing 100%", "msg: " + ch.status_message)
    ch.close()


def test_005_trailers_after_message(port: Int) raises:
    """GRPC-005: message then trailers with RESOURCE_EXHAUSTED + details."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call("/test.Echo/EchoThenStatus")
    var m = payload(100)
    ch.send_message(Span(m))
    var r = List[UInt8]()
    check(ch.recv_message(r) and same(m, r), "first message")
    check(not ch.recv_message(r), "then end")
    check(ch.status_code == 8, "status " + String(ch.status_code))
    check(ch.status_message == "quota gone", "details " + ch.status_message)
    var found = False
    for i in range(len(ch.h2.trailers)):
        if ch.h2.trailers[i].name == "x-trailer" and ch.h2.trailers[i].value == "tv":
            found = True
    check(found, "custom trailer visible")
    ch.close()


def test_006_deadline(port: Int) raises:
    """GRPC-006: client deadline (grpc-timeout) yields DEADLINE_EXCEEDED fast."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call("/test.Echo/Slow", deadline_ms=400)
    var m = payload(10)
    ch.send_message(Span(m))
    var t0 = Int(monotonic())
    var r = List[UInt8]()
    check(not ch.recv_message(r), "no message before deadline")
    var el = (Int(monotonic()) - t0) // 1000000
    check(ch.status_code == 4, "DEADLINE_EXCEEDED, got " + String(ch.status_code))
    check(el < 2500, "returned promptly, ms=" + String(el))
    ch.close()


def test_007_unimplemented(port: Int) raises:
    """GRPC-007: unknown method -> UNIMPLEMENTED (12), call ends cleanly."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call("/test.Nope/Nothing")
    ch.close_send()
    var r = List[UInt8]()
    check(not ch.recv_message(r), "no message")
    check(ch.status_code == 12, "UNIMPLEMENTED, got " + String(ch.status_code))
    ch.close()


def test_008_metadata(port: Int) raises:
    """GRPC-008: custom request metadata and grpc-timeout reach the server."""
    var ch = GrpcChannel("127.0.0.1", port)
    var md = List[Header]()
    md.append(Header("x-test", "hello-md"))
    ch.start_call("/test.Echo/Headers", 5000, md)
    var m = payload(4)
    ch.send_message(Span(m))
    var r = List[UInt8]()
    check(ch.recv_message(r), "reply")
    check(text(r) == "x-test=hello-md;timeout=yes", text(r))
    ch.close_send()
    check(not ch.recv_message(r), "end")
    check(ch.status_code == 0, "ok")
    ch.close()


def test_009_sequential_calls(port: Int) raises:
    """GRPC-009: sequential calls reuse the connection; stream ids 1,3,5."""
    var ch = GrpcChannel("127.0.0.1", port)
    for i in range(3):
        ch.start_call("/test.Echo/Bidi")
        check(ch.h2.stream_id == 1 + 2 * i, "stream id " + String(ch.h2.stream_id))
        var m = payload(500, i)
        ch.send_message(Span(m), True)
        var r = List[UInt8]()
        check(ch.recv_message(r) and same(m, r), "echo")
        check(not ch.recv_message(r), "end")
        check(ch.status_code == 0, "ok")
    ch.close()


def test_010_unary_helper(port: Int) raises:
    """GRPC-010: unary helper returns the response; errors raise."""
    var ch = GrpcChannel("127.0.0.1", port)
    var m = payload(2000)
    var r = ch.unary("/test.Echo/Unary", Span(m))
    check(same(m, r), "unary echo")
    var raised = False
    try:
        _ = ch.unary("/test.Nope/Nothing", Span(m))
    except:
        raised = True
    check(raised, "unary on bad method raises")
    ch.close()


def test_011_connect_refused() raises:
    """GRPC-011: connecting to a closed port raises."""
    var raised = False
    try:
        var ch = GrpcChannel("127.0.0.1", 1)
        ch.close()
    except:
        raised = True
    check(raised, "refused")


def test_012_server_closes_connection(port: Int) raises:
    """GRPC-012: transport loss mid-call surfaces as an error (not a hang)."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call("/test.Echo/Bidi")
    var m = payload(10)
    ch.send_message(Span(m))
    var r = List[UInt8]()
    check(ch.recv_message(r), "first echo")
    stop_server("g1")
    var raised = False
    try:
        for _i in range(50):
            ch.send_message(Span(m))
            if not ch.recv_message(r):
                break
    except:
        raised = True
    check(raised or ch.status_code != 0, "loss detected")
    ch.close()


def main() raises:
    var port = start_grpc_server("g1")
    try:
        test_001_roundtrip_small(port)
        test_002_large_payloads(port)
        test_003_server_streams_many(port)
        test_004_error_status(port)
        test_005_trailers_after_message(port)
        test_006_deadline(port)
        test_007_unimplemented(port)
        test_008_metadata(port)
        test_009_sequential_calls(port)
        test_010_unary_helper(port)
        test_011_connect_refused()
        test_012_server_closes_connection(port)
    except e:
        stop_server("g1")
        raise e^
    stop_server("g1")
    print("test_grpc_echo: all passed")
