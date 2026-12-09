"""SRV-100..SRV-130: HttpServer against real clients (http.client, urllib,
curl, raw sockets). The servers run in this process on one poll loop (plain,
TLS and a connection-limited one together); the Python client runs as a
subprocess and this loop services it until it exits."""

from mojo_otel.server.http1 import HttpConfig, HttpServer
from mojo_otel.server.sock import PollFd, file_exists, poll_fds, now_ms, sleep_ms
from mojo_otel.server.tls import ALPN_HTTP1, TlsCtx
from tests.pyref.harness import check, read_text, sh
from tests.pyref.srv_handlers import TestHttp


def main() raises:
    _ = sh("rm -rf /tmp/mo_srv_http && mkdir -p /tmp/mo_srv_http")
    check(sh("python3 tests/pyref/mkcert.py /tmp/mo_srv_http") == 0, "mkcert")
    var cfg = HttpConfig()
    cfg.max_body_bytes = 1000000
    cfg.max_decoded_bytes = 4000000
    cfg.idle_timeout_ms = 1500
    cfg.request_timeout_ms = 2500
    var plain = HttpServer[TestHttp](TestHttp(), "127.0.0.1", 0, cfg)
    var tls = HttpServer[TestHttp](
        TestHttp(),
        "127.0.0.1",
        0,
        TlsCtx(
            "/tmp/mo_srv_http/server.pem", "/tmp/mo_srv_http/server.key", ALPN_HTTP1
        ),
        cfg,
    )
    var lcfg = HttpConfig()
    lcfg.max_conns = 3
    var limited = HttpServer[TestHttp](TestHttp(), "127.0.0.1", 0, lcfg)
    var cmd = (
        "python3 -I tests/pyref/srv_http_client.py "
        + String(plain.port())
        + " "
        + String(tls.port())
        + " /tmp/mo_srv_http/ca.pem "
        + String(limited.port())
    )
    _ = sh("rm -f /tmp/mo_srv_http/rc")
    _ = sh(
        "("
        + cmd
        + " > /tmp/mo_srv_http/client.log 2>&1; echo $? > /tmp/mo_srv_http/rc) &"
    )
    var t0 = now_ms()
    while not file_exists("/tmp/mo_srv_http/rc"):
        check(now_ms() - t0 < 120000, "client did not finish")
        var fds = List[PollFd]()
        plain.fds(fds)
        tls.fds(fds)
        limited.fds(fds)
        _ = poll_fds(fds, 20)
        plain.service(fds)
        tls.service(fds)
        limited.service(fds)
    sleep_ms(50)
    var rc = String(read_text("/tmp/mo_srv_http/rc").strip())
    print(read_text("/tmp/mo_srv_http/client.log"))
    var rejected = limited.rejected
    var reqs = plain.requests
    plain.close()
    tls.close()
    limited.close()
    check(rc == "0", "python client failed, see output above")
    check(rejected >= 1, "limited server rejected a connection")
    check(reqs > 100, "plain server handled requests")
    print("test_server_http: all passed (", reqs, "requests )")
