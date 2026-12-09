"""E2E-SRV-001/002: the real OpenTelemetry Collector's `otlphttp` exporter
posts to our HttpServer and its `otlp` (gRPC) exporter calls our GrpcServer
(both gzip-compressed), served from one poll loop. The request bytes are saved
and every record body must arrive intact (tests/pyref/check_srv_e2e.py)."""

from mojo_otel.otlp.http_exporter import HttpLogExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from mojo_otel.server.grpc import GrpcServer
from mojo_otel.server.http1 import HttpServer
from mojo_otel.server.sock import PollFd, now_ms, poll_fds, sleep_ms
from tests.pyref.harness import check, sh
from tests.pyref.srv_handlers import TestGrpc, TestHttp

comptime N = 100


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -rf /tmp/mo_srv_e2e && mkdir -p /tmp/mo_srv_e2e")
    var h = HttpServer[TestHttp](TestHttp("/tmp/mo_srv_e2e/http_"), "127.0.0.1", 14477)
    var g = GrpcServer[TestGrpc](TestGrpc("/tmp/mo_srv_e2e/grpc_"), "127.0.0.1", 14478)
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_server.yaml >"
        " /tmp/mo_srv_e2e/col.log 2>&1 & echo $! > /tmp/mo_srv_e2e/col.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/mo_srv_e2e/col.log") == 0:
            up = True
            break
        sleep_ms(100)
    if not up:
        _ = sh("kill $(cat /tmp/mo_srv_e2e/col.pid) 2>/dev/null")
    check(up, "collector did not start; see /tmp/mo_srv_e2e/col.log")
    var ok = False
    try:
        var res = Resource()
        res.attributes.append(KeyValue("service.name", AnyValue("srv-e2e")))
        var ex = HttpLogExporter("http://127.0.0.1:14479", res, batch_size=10)
        var pad = String("x") * 2000
        for i in range(N):
            var r = LogRecord("msg-" + String(i) + "-" + pad)
            r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
            r.severity_text = "INFO"
            ex.emit(r^)
        ex.flush()
        var t0 = now_ms()
        while (
            h.handler.saved < 2
            or g.handler.saved < 2
            or h.handler.saved + g.handler.saved < 20
        ) and now_ms() - t0 < 30000:
            var fds = List[PollFd]()
            h.fds(fds)
            g.fds(fds)
            _ = poll_fds(fds, 50)
            h.service(fds)
            g.service(fds)
        sleep_ms(500)
        ok = True
    except e:
        print("error:", e)
    _ = sh("kill $(cat /tmp/mo_srv_e2e/col.pid) 2>/dev/null")
    var http_saved = h.handler.saved
    var grpc_saved = g.handler.saved
    h.close()
    g.close()
    check(ok, "export phase failed")
    check(
        http_saved >= 1 and grpc_saved >= 1,
        "received http=" + String(http_saved) + " grpc=" + String(grpc_saved),
    )
    check(
        sh("python3 -I tests/pyref/check_srv_e2e.py /tmp/mo_srv_e2e/http_ " + String(N))
        == 0,
        "E2E-SRV-001 otlphttp bytes",
    )
    check(
        sh("python3 -I tests/pyref/check_srv_e2e.py /tmp/mo_srv_e2e/grpc_ " + String(N))
        == 0,
        "E2E-SRV-002 otlp grpc bytes",
    )
    check(
        sh("grep -q 'gz=1' /tmp/mo_srv_e2e/http_0.meta") == 0,
        "http body arrived gzipped",
    )
    print("test_e2e_server: all passed")
