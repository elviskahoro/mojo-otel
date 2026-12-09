"""SRV-140..SRV-142: servers sharing one poll list (the collector's reactor).

SRV-140: an fd closed by one server in a turn and re-accepted by a later server
in the same turn must not inherit the old connection's stale revents (an RST
used to kill the brand-new connection: grpc "Socket closed" on a valid call).
SRV-141: at max_conns an HTTP server evicts a half-open (silent) connection
instead of refusing a new client; SRV-142: same for the gRPC server.
"""

from std.ffi import external_call
from std.sys import CompilationTarget

from mojo_otel.mem import Buf
from mojo_otel.net import Conn
from mojo_otel.server.grpc import GrpcConfig, GrpcServer
from mojo_otel.server.http1 import HttpConfig, HttpHandler, HttpServer
from mojo_otel.server.sock import PollFd, poll_fds
from tests.pyref.harness import check
from tests.pyref.srv_handlers import TestGrpc, TestHttp

comptime GET = "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"


def rst_close(mut c: Conn):
    """Close with SO_LINGER {1, 0}: the peer sees RST (POLLERR|POLLHUP)."""
    var b = Buf(8)
    b.set_i32(0, 1)
    b.set_i32(4, 0)
    comptime sol = 0xFFFF if CompilationTarget.is_macos() else 1
    comptime solinger = 0x80 if CompilationTarget.is_macos() else 13
    _ = external_call["setsockopt", Int32](
        c.fd, Int32(sol), Int32(solinger), b.addr(), Int32(8)
    )
    _ = b.get(0)  # keepalive
    c.close()


def rounds[
    A: HttpHandler, B: HttpHandler
](mut a: HttpServer[A], mut b: HttpServer[B], n: Int) raises:
    for _ in range(n):
        var fds = List[PollFd]()
        a.fds(fds)
        b.fds(fds)
        _ = poll_fds(fds, 20)
        a.service(fds)
        b.service(fds)


def get_status(mut c: Conn) raises -> Bool:
    var req = String(GET)
    c.send_all(req.as_bytes())
    return True


def main() raises:
    # ---- SRV-140
    var a = HttpServer[TestHttp](TestHttp(), "127.0.0.1", 0, HttpConfig())
    var b = HttpServer[TestHttp](TestHttp(), "127.0.0.1", 0, HttpConfig())
    for _trial in range(20):
        var c1 = Conn("127.0.0.1", a.port(), timeout_secs=5)
        rounds(a, b, 3)  # a accepts c1 (fd N)
        check(a.conn_count() == 1, "SRV-140 a accepted c1")
        var c2 = Conn("127.0.0.1", b.port(), timeout_secs=5)  # waits in b's queue
        rst_close(c1)
        # keep the client's fd slot taken so the lowest free fd is a's closed N
        var hold = Int(external_call["socket", Int32](Int32(2), Int32(1), Int32(0)))
        rounds(a, b, 1)  # a closes N, then b accepts c2 into N
        var req = String(GET)
        c2.send_all(req.as_bytes())
        rounds(a, b, 6)
        var buf = Buf(256)
        var n = c2.recv_some(buf.addr(), 256)
        check(n >= 12, "SRV-140 reply on a connection that reused a closed fd")
        check(
            buf.get(9) == UInt8(ord("2")) and buf.get(10) == UInt8(ord("0")),
            "SRV-140 status 200",
        )
        c2.close()
        _ = external_call["close", Int32](Int32(hold))
        rounds(a, b, 3)
    a.close()
    b.close()

    # ---- SRV-141
    var cfg = HttpConfig()
    cfg.max_conns = 2
    var h = HttpServer[TestHttp](TestHttp(), "127.0.0.1", 0, cfg)
    var idle = List[Conn]()
    idle.append(Conn("127.0.0.1", h.port(), timeout_secs=5))
    idle.append(Conn("127.0.0.1", h.port(), timeout_secs=5))
    var h2 = HttpServer[TestHttp](TestHttp(), "127.0.0.1", 0, HttpConfig())
    rounds(h, h2, 3)
    check(h.conn_count() == 2, "SRV-141 two silent connections held")
    var good = Conn("127.0.0.1", h.port(), timeout_secs=5)
    var rq = String(GET)
    good.send_all(rq.as_bytes())
    rounds(h, h2, 6)
    var gb = Buf(256)
    var gn = good.recv_some(gb.addr(), 256)
    check(
        gn >= 12 and gb.get(9) == UInt8(ord("2")),
        "SRV-141 valid client served at max_conns",
    )
    check(
        h.evicted >= 1 and h.rejected == 0,
        "SRV-141 evicted a half-open conn, rejected none",
    )
    good.close()
    for i in range(len(idle)):
        idle[i].close()
    h.close()
    h2.close()

    # ---- SRV-142
    var gcfg = GrpcConfig()
    gcfg.h2.max_conns = 2
    var g = GrpcServer[TestGrpc](TestGrpc(), "127.0.0.1", 0, gcfg)
    var gi = List[Conn]()
    for _ in range(3):
        gi.append(Conn("127.0.0.1", g.port(), timeout_secs=5))
        for _r in range(2):
            var fds = List[PollFd]()
            g.fds(fds)
            _ = poll_fds(fds, 20)
            g.service(fds)
    check(g.conn_count() == 2, "SRV-142 conn count capped at max_conns")
    check(
        g.evicted == 1 and g.rejected == 0,
        "SRV-142 evicted a preface-less conn, rejected none",
    )
    for i in range(len(gi)):
        gi[i].close()
    g.close()
    print("test_server_poll_reuse: all passed")
