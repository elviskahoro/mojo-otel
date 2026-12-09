"""Standalone server process for tests that use our own blocking clients.

usage: mojo run ... srv_main.mojo NAME CERT KEY   (CERT/KEY may be "-")
Serves four listeners from ONE poll loop (HTTP, HTTP+TLS, gRPC, gRPC+TLS) and
writes their ports to /tmp/mojo_srv_NAME.ports; stops when
/tmp/mojo_srv_NAME.stop exists.
"""

from std.sys import argv
from mojo_otel.server.http1 import HttpServer
from mojo_otel.server.grpc import GrpcServer
from mojo_otel.server.sock import PollFd, poll_fds, file_exists
from mojo_otel.server.tls import TlsCtx, ALPN_H2, ALPN_HTTP1
from tests.pyref.srv_handlers import TestGrpc, TestHttp


def main() raises:
    var args = argv()
    var name = String(args[1])
    var cert = String(args[2])
    var key = String(args[3])
    var h = HttpServer[TestHttp](TestHttp(), "127.0.0.1", 0)
    var g = GrpcServer[TestGrpc](TestGrpc(), "127.0.0.1", 0)
    var ports = String(h.port()) + " " + String(g.port())
    if cert != "-":
        var hs = HttpServer[TestHttp](
            TestHttp(), "127.0.0.1", 0, TlsCtx(cert, key, ALPN_HTTP1)
        )
        var gs = GrpcServer[TestGrpc](
            TestGrpc(), "127.0.0.1", 0, TlsCtx(cert, key, ALPN_H2)
        )
        ports += " " + String(hs.port()) + " " + String(gs.port())
        with open("/tmp/mojo_srv_" + name + ".ports", "w") as f:
            f.write(ports)
        var stop = "/tmp/mojo_srv_" + name + ".stop"
        while not file_exists(stop):
            var fds = List[PollFd]()
            h.fds(fds)
            hs.fds(fds)
            g.fds(fds)
            gs.fds(fds)
            _ = poll_fds(fds, 50)
            h.service(fds)
            hs.service(fds)
            g.service(fds)
            gs.service(fds)
        hs.close()
        gs.close()
    else:
        with open("/tmp/mojo_srv_" + name + ".ports", "w") as f:
            f.write(ports)
        var stop = "/tmp/mojo_srv_" + name + ".stop"
        while not file_exists(stop):
            var fds = List[PollFd]()
            h.fds(fds)
            g.fds(fds)
            _ = poll_fds(fds, 50)
            h.service(fds)
            g.service(fds)
    h.close()
    g.close()
