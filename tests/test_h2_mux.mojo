"""H2-MUX-001..005: stream multiplexing on one HTTP/2 connection, frame level
(scripted raw server tests/pyref/raw_h2_mux_server.py)."""

from mojo_otel.grpc.client import GrpcChannel
from tests.pyref.harness import (
    check,
    payload,
    start_mux_server,
    stop_server,
    text,
)


def field(report: String, key: String) raises -> Int:
    for kv in report.split(";"):
        var parts = kv.split("=")
        if len(parts) == 2 and String(parts[0]) == key:
            return Int(atol(String(parts[1])))
    return -999


def test_001_out_of_order() raises:
    """H2-MUX-001: 3 streams on one connection; replies arrive 5,3,1 and each
    call receives its own response (per-stream dispatch and buffering)."""
    var port = start_mux_server("m_ooo", "ooo")
    var ch = GrpcChannel("127.0.0.1", port, timeout_secs=10)
    var c1 = ch.open_call("/raw.Test/Run")
    var c2 = ch.open_call("/raw.Test/Run")
    var c3 = ch.open_call("/raw.Test/Run")
    var m1 = payload(100, 1)
    var m2 = payload(200, 2)
    var m3 = payload(300, 3)
    ch.call_send(c1, Span(m1), True)
    ch.call_send(c2, Span(m2), True)
    ch.call_send(c3, Span(m3), True)
    var r = List[UInt8]()
    check(ch.call_recv(c1, r), "c1 message")
    var t1 = text(r)
    check(field(t1, "sid") == 1 and field(t1, "bytes") == 105, "c1 reply: " + t1)
    check(ch.call_recv(c2, r), "c2 message")
    var t2 = text(r)
    check(field(t2, "sid") == 3 and field(t2, "bytes") == 205, "c2 reply: " + t2)
    check(ch.call_recv(c3, r), "c3 message")
    var t3 = text(r)
    check(field(t3, "sid") == 5 and field(t3, "bytes") == 305, "c3 reply: " + t3)
    check("order=5,3,1" in t1, "completion order: " + t1)
    check(not ch.call_recv(c1, r) and c1.status_code == 0, "c1 status")
    check(not ch.call_recv(c3, r) and c3.status_code == 0, "c3 status")
    ch.call_wait(c2)
    check(c2.status_code == 0, "c2 status")
    ch.close()
    stop_server("m_ooo")


def test_002_stream_flow_control() raises:
    """H2-MUX-002: peer INITIAL_WINDOW_SIZE=1000 applies per stream; 3 x 3KB
    uploads never exceed any stream window (and are all delivered)."""
    var port = start_mux_server("m_win", "win")
    var ch = GrpcChannel("127.0.0.1", port, timeout_secs=10)
    var c1 = ch.open_call("/raw.Test/Run")
    var c2 = ch.open_call("/raw.Test/Run")
    var c3 = ch.open_call("/raw.Test/Run")
    var m = payload(3000, 9)
    ch.call_send(c1, Span(m), True)
    ch.call_send(c2, Span(m), True)
    ch.call_send(c3, Span(m), True)
    var r = List[UInt8]()
    check(ch.call_recv(c1, r), "c1")
    var t = text(r)
    check(field(t, "viol") == 0, "no stream window violation: " + t)
    check(field(t, "bytes") == 3005, "c1 bytes: " + t)
    check(ch.call_recv(c2, r) and field(text(r), "bytes") == 3005, "c2")
    check(ch.call_recv(c3, r) and field(text(r), "bytes") == 3005, "c3")
    ch.call_wait(c1)
    ch.call_wait(c2)
    ch.call_wait(c3)
    ch.close()
    stop_server("m_win")


def test_003_rst_one_stream() raises:
    """H2-MUX-003: RST_STREAM on stream 3 fails only that call."""
    var port = start_mux_server("m_rst", "rst")
    var ch = GrpcChannel("127.0.0.1", port, timeout_secs=10)
    var c1 = ch.open_call("/raw.Test/Run")
    var c2 = ch.open_call("/raw.Test/Run")
    var c3 = ch.open_call("/raw.Test/Run")
    var m = payload(50, 4)
    ch.call_send(c1, Span(m), True)
    ch.call_send(c3, Span(m), True)
    try:
        ch.call_send(c2, Span(m), True)  # may race the RST; either is fine
    except:
        pass
    var r = List[UInt8]()
    check(not ch.call_recv(c2, r), "c2 has no message")
    check(
        c2.status_code == 14, "c2 UNAVAILABLE after RST, got " + String(c2.status_code)
    )
    check(ch.call_recv(c1, r), "c1 message")
    check(ch.call_recv(c3, r), "c3 message")
    ch.call_wait(c1)
    ch.call_wait(c3)
    check(c1.status_code == 0 and c3.status_code == 0, "others ok")
    ch.close()
    stop_server("m_rst")


def test_004_max_concurrent_streams() raises:
    """H2-MUX-004: peer MAX_CONCURRENT_STREAMS=1: open_call queues (blocks)
    until a slot frees; the server never sees 2 open streams."""
    var port = start_mux_server("m_max", "max")
    var ch = GrpcChannel("127.0.0.1", port, timeout_secs=10)
    var m = payload(20, 5)
    var c1 = ch.open_call("/raw.Test/Run")
    ch.call_send(c1, Span(m), True)
    var c2 = ch.open_call("/raw.Test/Run")  # blocks until c1 is finished
    check(
        c1.finished or ch.h2.streams[c1.slot].remote_closed, "c1 done before c2 opened"
    )
    ch.call_send(c2, Span(m), True)
    var c3 = ch.open_call("/raw.Test/Run")
    ch.call_send(c3, Span(m), True)
    var r = List[UInt8]()
    check(ch.call_recv(c3, r), "c3 message")
    var t = text(r)
    check(field(t, "maxopen") == 1, "server saw max 1 open: " + t)
    ch.call_wait(c1)
    ch.call_wait(c2)
    ch.call_wait(c3)
    check(c1.status_code == 0 and c2.status_code == 0 and c3.status_code == 0, "ok")
    check(ch.h2.peer_max_streams == 1, "setting recorded")
    ch.close()
    stop_server("m_max")


def main() raises:
    test_001_out_of_order()
    test_002_stream_flow_control()
    test_003_rst_one_stream()
    test_004_max_concurrent_streams()
    print("test_h2_mux: all passed")
