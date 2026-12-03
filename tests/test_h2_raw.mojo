"""H2-010..H2-018: HTTP/2 protocol behaviour against a scripted raw server
(flow control, MAX_FRAME_SIZE, PING, GOAWAY, RST_STREAM, CONTINUATION, padding)."""

from mojo_otel.grpc.client import GrpcChannel
from mojo_otel.h2.hpack import Header
from tests.pyref.harness import (
    check,
    payload,
    same,
    start_raw_server,
    stop_server,
    text,
)


def field(report: String, key: String) raises -> Int:
    for kv in report.split(";"):
        var parts = kv.split("=")
        if len(parts) == 2 and String(parts[0]) == key:
            return Int(atol(String(parts[1])))
    return -999


def run(name: String, scenario: String, n: Int) raises -> String:
    var port = start_raw_server(name, scenario)
    var ch = GrpcChannel("127.0.0.1", port, timeout_secs=10)
    ch.start_call("/raw.Test/Run")
    var m = payload(n, 3)
    ch.send_message(Span(m), True)
    var r = List[UInt8]()
    var got = ch.recv_message(r)
    check(got, scenario + ": response message")
    var rep = text(r)
    var more = ch.recv_message(r)
    check(not more and ch.status_code == 0, scenario + ": status ok")
    ch.close()
    stop_server(name)
    return rep


def test_010_peer_initial_window() raises:
    """H2-010: client honours a peer INITIAL_WINDOW_SIZE of 1000 bytes."""
    var rep = run("r_win", "window", 5000)
    check(field(rep, "bytes") == 5005, "all bytes delivered: " + rep)
    check(field(rep, "viol") == 0, "no flow-control violation: " + rep)
    check(field(rep, "maxframe") <= 1000, "frames within window: " + rep)
    check(field(rep, "frames") >= 6, "split into >=6 frames: " + rep)


def test_011_peer_max_frame_size() raises:
    """H2-011: client uses the peer MAX_FRAME_SIZE (32768) but never exceeds it."""
    var rep = run("r_f32", "frame32", 100000)
    check(field(rep, "bytes") == 100005, "bytes: " + rep)
    check(field(rep, "maxframe") == 32768, "max DATA frame 32768: " + rep)
    check(field(rep, "viol") == 0, "viol: " + rep)


def test_012_default_max_frame() raises:
    """H2-012: default MAX_FRAME_SIZE (16384) is respected."""
    var rep = run("r_fd", "framedefault", 50000)
    check(field(rep, "bytes") == 50005, "bytes: " + rep)
    check(field(rep, "maxframe") == 16384, "max frame 16384: " + rep)


def test_013_ping_ack() raises:
    """H2-013: PING from the server is acknowledged with the same payload."""
    var rep = run("r_ping", "ping", 10)
    check(field(rep, "ping_ack") == 1, "ping ack: " + rep)
    check(field(rep, "settings_ack") >= 1, "settings ack: " + rep)
    check(field(rep, "peer_push") == 0, "ENABLE_PUSH=0 advertised: " + rep)


def test_014_continuation_and_padding() raises:
    """H2-014: CONTINUATION-split response/trailer blocks and padded DATA parse."""
    var port = start_raw_server("r_split", "split")
    var ch = GrpcChannel("127.0.0.1", port, timeout_secs=10)
    ch.start_call("/raw.Test/Run")
    var m = payload(40)
    ch.send_message(Span(m), True)
    var r = List[UInt8]()
    check(ch.recv_message(r), "message")
    check(field(text(r), "bytes") == 45, "server saw request: " + text(r))
    check(not ch.recv_message(r), "end")
    check(ch.status_code == 0, "ok")
    var pad = 0
    for i in range(len(ch.h2.resp_headers)):
        if ch.h2.resp_headers[i].name.startswith("x-pad-"):
            pad += 1
    check(pad == 10, "10 split headers, got " + String(pad))
    var big = ""
    for i in range(len(ch.h2.trailers)):
        if ch.h2.trailers[i].name == "x-big":
            big = ch.h2.trailers[i].value
    check(big.byte_length() == 300, "trailer after CONTINUATION")
    ch.close()
    stop_server("r_split")


def test_015_goaway() raises:
    """H2-015: GOAWAY refusing the stream surfaces as UNAVAILABLE."""
    var port = start_raw_server("r_ga", "goaway")
    var ch = GrpcChannel("127.0.0.1", port, timeout_secs=10)
    ch.start_call("/raw.Test/Run")
    var m = payload(40)
    ch.send_message(Span(m))
    var r = List[UInt8]()
    check(not ch.recv_message(r), "no message")
    check(ch.status_code == 14, "UNAVAILABLE, got " + String(ch.status_code))
    check(ch.h2.goaway_received and ch.h2.goaway_code == 11, "goaway recorded")
    var raised = False
    try:
        ch.start_call("/raw.Test/Run")
    except:
        raised = True
    check(raised, "new stream after GOAWAY refused")
    ch.close()
    stop_server("r_ga")


def test_016_rst_stream() raises:
    """H2-016: RST_STREAM (INTERNAL_ERROR) ends the call with UNAVAILABLE."""
    var port = start_raw_server("r_rst", "rst")
    var ch = GrpcChannel("127.0.0.1", port, timeout_secs=10)
    ch.start_call("/raw.Test/Run")
    var m = payload(40)
    ch.send_message(Span(m))
    var r = List[UInt8]()
    check(not ch.recv_message(r), "no message")
    check(ch.status_code == 14, "UNAVAILABLE, got " + String(ch.status_code))
    check(ch.h2.reset_code == 2, "reset code recorded")
    var raised = False
    try:
        ch.send_message(Span(m))
    except:
        raised = True
    check(raised, "send after reset raises")
    ch.close()
    stop_server("r_rst")


def test_017_large_request_headers() raises:
    """H2-017: a >16KB header block is split into HEADERS + CONTINUATION."""
    var port = start_raw_server("r_big", "bighdr")
    var ch = GrpcChannel("127.0.0.1", port, timeout_secs=10)
    var md = List[Header]()
    var v = String(unsafe_from_utf8=Span(payload(40000, 5)))
    # restrict to printable ascii so the value is a valid header string
    var pv = List[UInt8]()
    for b in v.as_bytes():
        pv.append(UInt8(33 + Int(b) % 90))
    md.append(Header("x-big", String(unsafe_from_utf8=Span(pv))))
    ch.start_call("/raw.Test/Run", 0, md)
    var m = payload(10)
    ch.send_message(Span(m), True)
    var r = List[UInt8]()
    check(ch.recv_message(r), "reply")
    var rep = text(r)
    check(field(rep, "cont") >= 1, "CONTINUATION used: " + rep)
    check(field(rep, "hdr_bytes") > 16384, "header bytes: " + rep)
    ch.close()
    stop_server("r_big")


def main() raises:
    test_010_peer_initial_window()
    test_011_peer_max_frame_size()
    test_012_default_max_frame()
    test_013_ping_ack()
    test_014_continuation_and_padding()
    test_015_goaway()
    test_016_rst_stream()
    test_017_large_request_headers()
    print("test_h2_raw: all passed")
