"""GRPC-020..GRPC-023: gRPC over TLS with ALPN h2, self-signed CA (grpcio server)."""

from mojo_otel.grpc.client import GrpcChannel
from tests.pyref.harness import (
    ca_path,
    check,
    payload,
    same,
    start_grpc_server,
    stop_server,
)


def test_020_tls_echo(port: Int) raises:
    """GRPC-020: TLS+ALPN h2 echo incl. 400KB payload (flow control over TLS)."""
    var ch = GrpcChannel("127.0.0.1", port, use_tls=True, ca_file=ca_path("t1"))
    ch.start_call("/test.Echo/Bidi")
    var sizes = [10, 400000, 70000]
    for k in range(len(sizes)):
        var m = payload(sizes[k], k)
        ch.send_message(Span(m))
        var r = List[UInt8]()
        check(ch.recv_message(r), "recv")
        check(same(m, r), "mismatch " + String(sizes[k]))
    ch.close_send()
    var r = List[UInt8]()
    check(not ch.recv_message(r), "end")
    check(ch.status_code == 0, "ok")
    ch.close()


def test_021_tls_status(port: Int) raises:
    """GRPC-021: non-OK status over TLS."""
    var ch = GrpcChannel("127.0.0.1", port, use_tls=True, ca_file=ca_path("t1"))
    ch.start_call("/test.Echo/Fail")
    var m = payload(3)
    ch.send_message(Span(m))
    var r = List[UInt8]()
    check(not ch.recv_message(r), "no msg")
    check(ch.status_code == 5, "NOT_FOUND")
    ch.close()


def test_022_untrusted_ca_rejected(port: Int) raises:
    """GRPC-022: without the test CA, verification fails and connect raises."""
    var raised = False
    try:
        var ch = GrpcChannel("127.0.0.1", port, use_tls=True)
        ch.close()
    except:
        raised = True
    check(raised, "untrusted cert must be rejected")


def test_023_plaintext_to_tls_port_fails(port: Int) raises:
    """GRPC-023: h2c to a TLS port errors instead of hanging."""
    var raised = False
    try:
        var ch = GrpcChannel("127.0.0.1", port, timeout_secs=3)
        ch.start_call("/test.Echo/Bidi")
        var m = payload(5)
        ch.send_message(Span(m))
        var r = List[UInt8]()
        _ = ch.recv_message(r)
        ch.close()
    except:
        raised = True
    check(raised, "plaintext to TLS port")


def main() raises:
    var port = start_grpc_server("t1", tls=True)
    try:
        test_020_tls_echo(port)
        test_021_tls_status(port)
        test_022_untrusted_ca_rejected(port)
        test_023_plaintext_to_tls_port_fails(port)
    except e:
        stop_server("t1")
        raise e^
    stop_server("t1")
    print("test_grpc_tls: all passed")
