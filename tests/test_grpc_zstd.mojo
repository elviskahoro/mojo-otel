"""ZSTD-010..014: gRPC zstd message compression, our GrpcChannel against our
GrpcServer (separate process, tests/pyref/srv_main.mojo): `zstd` and
`zstdarrow1`..`zstdarrow10` encodings, request and reply compressed with the
requested codec, advertised grpc-accept-encoding, zip-bomb cap, bad names."""

from mojo_otel.grpc.client import GrpcChannel, header_value
from tests.pyref.harness import (
    check,
    payload,
    read_text,
    same,
    sh,
    sleep_ms,
    file_exists,
)


def main() raises:
    _ = sh("rm -f /tmp/mojo_srv_zstd.*")
    _ = sh(
        "mojo run -I build -I . tests/pyref/srv_main.mojo zstd - - >"
        " /tmp/mo_srv_zstd.log 2>&1 &"
    )
    var up = False
    for _i in range(900):
        if file_exists("/tmp/mojo_srv_zstd.ports"):
            up = True
            break
        sleep_ms(100)
    check(up, "server process did not start; see /tmp/mo_srv_zstd.log")
    sleep_ms(200)
    var parts = String(read_text("/tmp/mojo_srv_zstd.ports").strip()).split(" ")
    var gp = Int(atol(String(parts[1])))
    try:
        var encs = ["zstd", "zstdarrow1", "zstdarrow5", "zstdarrow10"]
        for e in range(len(encs)):
            var enc = String(encs[e])
            # ZSTD-010/011: unary + bidi echo, empty / small / large, compressed both ways
            var ch = GrpcChannel("127.0.0.1", gp, compression=enc)
            ch.start_call("/t.E/Bidi")
            var sizes = [0, 10, 1500000, 70000]
            for k in range(len(sizes)):
                var m = payload(sizes[k], k)
                ch.send_message(Span(m))
                var o = List[UInt8]()
                check(
                    ch.recv_message(o) and same(m, o),
                    "ZSTD-010 bidi " + enc + " " + String(sizes[k]),
                )
            check(
                header_value(ch.h2.resp_headers, "grpc-encoding") == enc,
                "ZSTD-011 reply codec "
                + header_value(ch.h2.resp_headers, "grpc-encoding"),
            )
            var acc = header_value(ch.h2.resp_headers, "grpc-accept-encoding")
            check(
                "zstd" in acc
                and "zstdarrow5" in acc
                and "gzip" in acc
                and "identity" in acc,
                "ZSTD-012 accept-encoding " + acc,
            )
            ch.close_send()
            var o = List[UInt8]()
            check(not ch.recv_message(o) and ch.status_code == 0, "ZSTD-010 status")
            ch.close()

        # ZSTD-013: identity request, zstd-capable client: server keeps identity
        var c2 = GrpcChannel("127.0.0.1", gp)
        c2.start_call("/t.E/Unary")
        var m2 = payload(5000, 4)
        c2.send_message(Span(m2), end=True)
        var o2 = List[UInt8]()
        check(c2.recv_message(o2) and same(m2, o2), "ZSTD-013 identity echo")
        check(
            header_value(c2.h2.resp_headers, "grpc-encoding") == "",
            "ZSTD-013 identity reply",
        )
        c2.close()

        # ZSTD-014: a bomb (64 MiB of zeros compresses to a few KB) exceeds the
        # server's 4 MiB message cap -> RESOURCE_EXHAUSTED, nothing allocated
        var c3 = GrpcChannel("127.0.0.1", gp, compression="zstdarrow5")
        c3.start_call("/t.E/Unary")
        var big = List[UInt8](length=64 << 20, fill=0)
        c3.send_message(Span(big), end=True)
        var o3 = List[UInt8]()
        check(
            not c3.recv_message(o3) and c3.status_code == 8,
            "ZSTD-014 bomb status " + String(c3.status_code),
        )
        c3.close()

        var bad = False
        try:
            _ = GrpcChannel("127.0.0.1", gp, compression="zstdarrow11")
        except:
            bad = True
        check(bad, "ZSTD-015 bad compression name rejected")
    except e:
        _ = sh("touch /tmp/mojo_srv_zstd.stop")
        raise e^
    _ = sh("touch /tmp/mojo_srv_zstd.stop")
    sleep_ms(300)
    print("test_grpc_zstd: all passed")
