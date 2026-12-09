"""SRV-300..SRV-321: GrpcServer (h2c and h2 over TLS/ALPN) against grpcio and
curl, served from one poll loop together with an HttpServer (multiplexing)."""

from mojo_otel.server.grpc import GrpcConfig, GrpcServer
from mojo_otel.server.http1 import HttpServer
from mojo_otel.server.sock import PollFd, file_exists, poll_fds, now_ms, sleep_ms
from mojo_otel.server.tls import ALPN_H2, TlsCtx
from tests.pyref.harness import check, read_text, sh
from tests.pyref.srv_handlers import TestGrpc, TestHttp


def main() raises:
    _ = sh("rm -rf /tmp/mo_srv_grpc && mkdir -p /tmp/mo_srv_grpc")
    check(sh("python3 tests/pyref/mkcert.py /tmp/mo_srv_grpc") == 0, "mkcert")
    var cfg = GrpcConfig()
    var g = GrpcServer[TestGrpc](TestGrpc(), "127.0.0.1", 0, cfg)
    var gt = GrpcServer[TestGrpc](
        TestGrpc(),
        "127.0.0.1",
        0,
        TlsCtx("/tmp/mo_srv_grpc/server.pem", "/tmp/mo_srv_grpc/server.key", ALPN_H2),
    )
    var h = HttpServer[TestHttp](TestHttp(), "127.0.0.1", 0)
    var cmd = (
        "python3 -I tests/pyref/srv_grpc_client.py "
        + String(g.port())
        + " "
        + String(gt.port())
        + " /tmp/mo_srv_grpc/ca.pem"
    )
    _ = sh(
        "("
        + cmd
        + " > /tmp/mo_srv_grpc/client.log 2>&1; echo $? > /tmp/mo_srv_grpc/rc) &"
    )
    var t0 = now_ms()
    while not file_exists("/tmp/mo_srv_grpc/rc"):
        check(now_ms() - t0 < 180000, "client did not finish")
        var fds = List[PollFd]()
        g.fds(fds)
        gt.fds(fds)
        h.fds(fds)
        _ = poll_fds(fds, 20)
        g.service(fds)
        gt.service(fds)
        h.service(fds)
    sleep_ms(50)
    var rc = String(read_text("/tmp/mo_srv_grpc/rc").strip())
    print(read_text("/tmp/mo_srv_grpc/client.log"))
    var cancelled = g.handler.cancelled
    var calls = g.calls
    g.close()
    gt.close()
    h.close()
    check(rc == "0", "python client failed, see output above")
    check(cancelled >= 2, "handler saw cancelled calls: " + String(cancelled))
    check(calls > 300, "calls served")
    print("test_server_grpc: all passed (", calls, "calls )")
