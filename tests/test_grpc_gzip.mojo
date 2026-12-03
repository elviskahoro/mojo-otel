"""GRPC-GZ-001..004: gRPC message compression vs a real grpcio server."""

from mojo_otel.grpc.client import GrpcChannel
from tests.pyref.harness import (
    check,
    payload,
    same,
    start_raw_server,
    start_grpc_server,
    stop_server,
    text,
)


def compressible(n: Int) -> List[UInt8]:
    var o = List[UInt8](capacity=n)
    for i in range(n):
        o.append(UInt8(97 + (i // 3) % 7))
    return o^


def test_001_send_gzip(port: Int) raises:
    """GRPC-GZ-001: compression="gzip" sends flag=1 + grpc-encoding: gzip; the
    server decodes it (echoed length matches the plain size)."""
    var ch = GrpcChannel("127.0.0.1", port, compression="gzip")
    ch.start_call("/test.Echo/Encoding")
    var m = compressible(50000)
    ch.send_message(Span(m))
    var r = List[UInt8]()
    check(ch.recv_message(r), "recv")
    var t = text(r)
    check("len=50000" in t, "server saw decompressed size: " + t)
    ch.close_send()
    check(not ch.recv_message(r), "end")
    check(ch.status_code == 0, "ok")
    ch.close()


def raw_report(compression: String, name: String) raises -> String:
    var port = start_raw_server(name, "ping")
    var ch = GrpcChannel("127.0.0.1", port, compression=compression)
    ch.start_call("/raw.Test/Run")
    var m = compressible(4000)
    ch.send_message(Span(m), True)
    var r = List[UInt8]()
    check(ch.recv_message(r), "raw reply")
    ch.close()
    stop_server(name)
    return text(r)


def test_001b_wire() raises:
    """GRPC-GZ-001b: wire level (raw h2 server): compressed-flag byte is 1 and
    the frame is smaller; flag 0 and the full 4005 bytes otherwise."""
    var a = raw_report("gzip", "gz_raw1")
    check("flag0=1;" in a, "gzip wire: " + a)
    var b = raw_report("", "gz_raw2")
    check("flag0=0;" in b, "identity flag: " + b)
    check("bytes=4005" in b and "bytes=4005" not in a, "gzip is smaller: " + a)


def test_002_gzip_roundtrip_large(port: Int) raises:
    """GRPC-GZ-002: gzip both ways (server compresses replies): 5 B, 300 KB
    random, 1 MB compressible all echo exactly."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call("/test.Echo/EchoGzip", compression="gzip")
    var ms = List[List[UInt8]]()
    ms.append(payload(5, 1))
    ms.append(payload(300000, 2))
    ms.append(compressible(1000000))
    for k in range(len(ms)):
        ch.send_message(Span(ms[k]))
        var r = List[UInt8]()
        check(ch.recv_message(r), "recv " + String(k))
        check(same(ms[k], r), "echo mismatch " + String(k))
    ch.close_send()
    var r = List[UInt8]()
    check(not ch.recv_message(r), "end")
    check(ch.status_code == 0, "ok")
    ch.close()


def test_003_receive_gzip_without_send(port: Int) raises:
    """GRPC-GZ-003: default channel (identity send) still decodes gzip replies."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call("/test.Echo/EchoGzip")
    var m = compressible(70000)
    ch.send_message(Span(m))
    var r = List[UInt8]()
    check(ch.recv_message(r) and same(m, r), "decoded reply")
    ch.close_send()
    check(not ch.recv_message(r), "end")
    ch.close()


def test_004_default_is_identity(port: Int) raises:
    """GRPC-GZ-004: without the option no grpc-encoding is sent."""
    var ch = GrpcChannel("127.0.0.1", port)
    ch.start_call("/test.Echo/Encoding")
    var m = compressible(100)
    ch.send_message(Span(m))
    var r = List[UInt8]()
    check(ch.recv_message(r), "recv")
    check("enc=;" in text(r), "no encoding: " + text(r))
    ch.close_send()
    ch.close()


def main() raises:
    var port = start_grpc_server("gz1")
    try:
        test_001_send_gzip(port)
        print("GRPC-GZ-001 ok")
        test_001b_wire()
        print("GRPC-GZ-001b ok")
        test_002_gzip_roundtrip_large(port)
        print("GRPC-GZ-002 ok")
        test_003_receive_gzip_without_send(port)
        print("GRPC-GZ-003 ok")
        test_004_default_is_identity(port)
        print("GRPC-GZ-004 ok")
    except e:
        stop_server("gz1")
        raise e^
    stop_server("gz1")
