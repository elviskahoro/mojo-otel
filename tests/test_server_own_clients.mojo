"""SRV-400..SRV-404: our own blocking HttpClient / GrpcChannel against our
servers. The servers run in a separate process (tests/pyref/srv_main.mojo,
one poll loop serving HTTP, HTTP+TLS, gRPC and gRPC+TLS) because the clients
block."""

from mojo_otel.grpc.client import GrpcChannel
from mojo_otel.http.client import HttpClient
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
    _ = sh(
        "rm -rf /tmp/mo_srv_own && mkdir -p /tmp/mo_srv_own && rm -f"
        " /tmp/mojo_srv_own.*"
    )
    check(sh("python3 tests/pyref/mkcert.py /tmp/mo_srv_own") == 0, "mkcert")
    _ = sh(
        "mojo run -I build -I . tests/pyref/srv_main.mojo own"
        " /tmp/mo_srv_own/server.pem /tmp/mo_srv_own/server.key >"
        " /tmp/mo_srv_own/srv.log 2>&1 &"
    )
    var up = False
    for _i in range(600):
        if file_exists("/tmp/mojo_srv_own.ports"):
            up = True
            break
        sleep_ms(100)
    check(up, "server process did not start; see /tmp/mo_srv_own/srv.log")
    sleep_ms(200)
    var parts = String(read_text("/tmp/mojo_srv_own.ports").strip()).split(" ")
    var hp = Int(atol(String(parts[0])))
    var gp = Int(atol(String(parts[1])))
    var hsp = Int(atol(String(parts[2])))
    var gsp = Int(atol(String(parts[3])))
    var ca = "/tmp/mo_srv_own/ca.pem"
    try:
        var c = HttpClient(ca_file=ca)
        var d = payload(300000, 3)
        var r = c.post(
            "http://127.0.0.1:" + String(hp) + "/echo",
            Span(d),
            "application/octet-stream",
        )
        check(r.status == 200 and same(d, r.body), "SRV-400 http echo")
        for _i in range(5):
            r = c.post(
                "http://127.0.0.1:" + String(hp) + "/echo",
                Span(d),
                "application/octet-stream",
                compression="gzip",
            )
            check(
                r.status == 200 and same(d, r.body) and r.header("x-gzip") == "1",
                "SRV-401 gzip post",
            )
        check(
            c.connects == 1 and c.reuses == 5,
            "SRV-402 keep-alive reuse " + String(c.reuses),
        )
        r = c.post(
            "https://localhost:" + String(hsp) + "/echo",
            Span(d),
            "application/octet-stream",
        )
        check(r.status == 200 and same(d, r.body), "SRV-403 https echo")

        var ch = GrpcChannel("127.0.0.1", gp)
        ch.start_call("/t.E/Bidi")
        var sizes = [10, 400000, 70000]
        for k in range(len(sizes)):
            var m = payload(sizes[k], k)
            ch.send_message(Span(m))
            var o = List[UInt8]()
            check(
                ch.recv_message(o) and same(m, o),
                "SRV-404 bidi h2c " + String(sizes[k]),
            )
        ch.close_send()
        var o = List[UInt8]()
        check(not ch.recv_message(o) and ch.status_code == 0, "SRV-404 end status")
        ch.close()

        var ct = GrpcChannel(
            "localhost", gsp, use_tls=True, ca_file=ca, compression="gzip"
        )
        ct.start_call("/t.E/Unary")
        var big = payload(500000, 9)
        ct.send_message(Span(big), end=True)
        var ob = List[UInt8]()
        check(ct.recv_message(ob) and same(big, ob), "SRV-405 grpc tls gzip unary")
        ct.close()

        var cf = GrpcChannel("127.0.0.1", gp)
        cf.start_call("/t.E/Fail")
        var m1 = payload(3)
        cf.send_message(Span(m1))
        var o2 = List[UInt8]()
        check(not cf.recv_message(o2) and cf.status_code == 5, "SRV-406 NOT_FOUND")
        check(
            cf.status_message == "missing thing 100%",
            "SRV-406 message: " + cf.status_message,
        )
        cf.close()
    except e:
        _ = sh("touch /tmp/mojo_srv_own.stop")
        raise e^
    _ = sh("touch /tmp/mojo_srv_own.stop")
    sleep_ms(300)
    print("test_server_own_clients: all passed")
