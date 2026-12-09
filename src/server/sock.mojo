"""Non-blocking sockets and `poll(2)` for the server reactor (SRV-001..).

Everything is libc through `external_call`; no threads. A `PollFd` list is the
unit servers exchange with the main loop: `server.fds(out)` appends the
descriptors it wants watched, the loop calls `poll_fds`, then each server's
`service(ready)` handles the ones that fired.
"""

from std.collections import Dict
from std.ffi import external_call, get_errno
from std.os import getenv
from std.sys import CompilationTarget
from std.time import monotonic

from mojo_otel.mem import Buf, byte_at
from mojo_otel.net import _parse_ipv4

comptime POLLIN = 1
comptime POLLOUT = 4
comptime POLLERR = 8
comptime POLLHUP = 16
comptime POLLNVAL = 32

comptime _EINTR = 4
comptime _EAGAIN_LINUX = 11
comptime _EAGAIN_MAC = 35

comptime IO_AGAIN = -1  # would block
comptime IO_ERROR = -2  # connection error


def now_ms() -> Int:
    return Int(monotonic()) // 1000000


def sleep_ms(ms: Int):
    _ = external_call["usleep", Int32](UInt32(ms * 1000))


def file_exists(path: String) -> Bool:
    var p = path
    var rc = external_call["access", Int32](Int(p.as_c_string_span().ptr()), Int32(0))
    _ = p.byte_length()  # keepalive
    return rc == 0


def _errno() -> Int:
    return Int(get_errno().value)


def _would_block(e: Int) -> Bool:
    comptime again = _EAGAIN_MAC if CompilationTarget.is_macos() else _EAGAIN_LINUX
    return e == again


struct PollFd(Copyable, Movable):
    var fd: Int
    var events: Int
    var revents: Int

    def __init__(out self, fd: Int, events: Int):
        self.fd = fd
        self.events = events
        self.revents = 0


def poll_fds(mut fds: List[PollFd], timeout_ms: Int) raises -> Int:
    """poll(2) over `fds`; fills `revents`. Returns the number of ready fds."""
    var n = len(fds)
    var b = Buf(8 * (n + 1))
    for i in range(n):
        b.set_i32(8 * i, fds[i].fd)
        b.set(8 * i + 4, UInt8(fds[i].events & 0xFF))
        b.set(8 * i + 5, UInt8((fds[i].events >> 8) & 0xFF))
    var rc = Int(external_call["poll", Int32](b.addr(), UInt64(n), Int32(timeout_ms)))
    _ = b.get(0)  # keepalive
    if rc < 0:
        if _errno() == _EINTR:
            for i in range(n):
                fds[i].revents = 0
            return 0
        raise Error("poll failed")
    for i in range(n):
        fds[i].revents = Int(b.get(8 * i + 6)) | (Int(b.get(8 * i + 7)) << 8)
    return rc


def ready_map(ready: List[PollFd]) -> Dict[Int, Int]:
    """fd -> revents for the entries that fired. BENCH-057: `ready_events` is a
    linear scan; per connection that made `service` quadratic in the number of
    connections (thousands of connections stalled the loop)."""
    var m = Dict[Int, Int]()
    for i in range(len(ready)):
        if ready[i].revents != 0:
            m[ready[i].fd] = ready[i].revents
    return m^


def ready_events(ready: List[PollFd], fd: Int) -> Int:
    """revents reported for `fd` in a shared poll list (0 if absent)."""
    for i in range(len(ready)):
        if ready[i].fd == fd:
            return ready[i].revents
    return 0


def _fcntl(fd: Int, cmd: Int, arg: Int) -> Int:
    """fcntl(fd, cmd, arg). fcntl is variadic: on Apple arm64 the variadic
    argument goes on the stack, but `external_call` passes it in a register
    (so F_SETFL silently got garbage). Six dummy register arguments push `arg`
    to the 9th slot, i.e. onto the stack, where the callee looks for it."""
    comptime if CompilationTarget.is_macos():
        return Int(
            external_call["fcntl", Int32](
                Int32(fd),
                Int32(cmd),
                Int(0),
                Int(0),
                Int(0),
                Int(0),
                Int(0),
                Int(0),
                arg,
            )
        )
    else:
        return Int(external_call["fcntl", Int32](Int32(fd), Int32(cmd), Int32(arg)))


def set_nonblock(fd: Int):
    # F_GETFL = 3, F_SETFL = 4; O_NONBLOCK = 0o4000 (Linux) / 4 (macOS)
    comptime onb = 4 if CompilationTarget.is_macos() else 2048
    var fl = _fcntl(fd, 3, 0)
    _ = _fcntl(fd, 4, fl | onb)


def _setsockopt_int(fd: Int, level: Int, name: Int, v: Int):
    var b = Buf(4)
    b.set_i32(0, v)
    _ = external_call["setsockopt", Int32](
        Int32(fd), Int32(level), Int32(name), b.addr(), Int32(4)
    )
    _ = b.get(0)  # keepalive


def set_nodelay(fd: Int):
    _setsockopt_int(fd, 6, 1, 1)  # IPPROTO_TCP, TCP_NODELAY


def ignore_sigpipe():
    _ = external_call["signal", Int](Int(13), Int(1))


def raise_nofile_limit():
    """FUZZ-124: lift the soft RLIMIT_NOFILE to the hard limit. With the usual
    soft limit of 1024 the server hit EMFILE before `max_conns` (1024), after
    which `accept` failed forever while the listener stayed readable (a busy
    loop). Best effort."""
    comptime resource = 8 if CompilationTarget.is_macos() else 7  # RLIMIT_NOFILE
    var b = Buf(16)
    if Int(external_call["getrlimit", Int32](Int32(resource), b.addr())) != 0:
        return
    var hard = b.get_int(8)
    var want = hard
    comptime if CompilationTarget.is_macos():
        if want > 10240:
            want = 10240  # RLIM_INFINITY / OPEN_MAX handling on macOS
    if want > 65536:
        want = 65536
    if b.get_int(0) < want:
        b.set_int(0, want)
        _ = external_call["setrlimit", Int32](Int32(resource), b.addr())
    _ = b.get(0)  # keepalive


def tcp_listen(host: String, port: Int, backlog: Int = 1024) raises -> Int:
    """Non-blocking IPv4 listening socket (SO_REUSEADDR, close-on-exec). port 0
    = ephemeral. With the environment variable `MOJO_OTELCOL_REUSEPORT=1` (set
    by mojo-otelcol worker processes; Mojo has no globals to carry a flag) the
    socket also gets SO_REUSEPORT so sibling workers can bind the same port and
    the kernel spreads connections across them (Linux)."""
    ignore_sigpipe()
    raise_nofile_limit()
    # SOCK_STREAM | SOCK_CLOEXEC (0o2000000) so spawned workers do not inherit it
    comptime stype = 1 if CompilationTarget.is_macos() else 1 | 0x80000
    var fd = Int(external_call["socket", Int32](Int32(2), Int32(stype), Int32(0)))
    if fd < 0:
        raise Error("server: socket() failed")
    comptime sol = 0xFFFF if CompilationTarget.is_macos() else 1
    comptime reuse = 4 if CompilationTarget.is_macos() else 2
    _setsockopt_int(fd, sol, reuse, 1)
    if getenv("MOJO_OTELCOL_REUSEPORT", "") == "1":
        comptime rport = 0x200 if CompilationTarget.is_macos() else 15
        _setsockopt_int(fd, sol, rport, 1)
    var sa = _parse_ipv4(host, port)
    var rc = Int(
        external_call["bind", Int32](Int32(fd), Int(sa.unsafe_ptr()), Int32(16))
    )
    _ = sa[0]  # keepalive
    if rc != 0:
        _ = external_call["close", Int32](Int32(fd))
        raise Error("server: bind " + host + ":" + String(port) + " failed")
    if Int(external_call["listen", Int32](Int32(fd), Int32(backlog))) != 0:
        _ = external_call["close", Int32](Int32(fd))
        raise Error("server: listen failed")
    set_nonblock(fd)
    return fd


def bound_port(fd: Int) -> Int:
    var sa = Buf(16)
    var ln = Buf(4)
    ln.set_i32(0, 16)
    _ = external_call["getsockname", Int32](Int32(fd), sa.addr(), ln.addr())
    _ = ln.get(0)  # keepalive
    return (Int(sa.get(2)) << 8) | Int(sa.get(3))


def accept_fd(listen_fd: Int) -> Int:
    """Accept one pending connection as a non-blocking fd, or -1."""
    var fd = Int(external_call["accept", Int32](Int32(listen_fd), Int(0), Int(0)))
    if fd < 0:
        return -1
    set_nonblock(fd)
    set_nodelay(fd)
    return fd


def close_fd(fd: Int):
    _ = external_call["close", Int32](Int32(fd))


def recv_tail(fd: Int, mut buf: List[UInt8], want: Int) -> Int:
    """recv up to `want` bytes appended to `buf`. Returns n>0, 0 on EOF,
    IO_AGAIN when it would block, IO_ERROR on failure."""
    var old = len(buf)
    buf.resize(old + want, 0)
    var r = Int(
        external_call["recv", Int](
            Int32(fd), Int(buf.unsafe_ptr()) + old, want, Int32(0)
        )
    )
    if r < 0:
        var e = _errno()
        buf.resize(old, 0)
        if _would_block(e) or e == _EINTR:
            return IO_AGAIN
        return IO_ERROR
    buf.resize(old + r, 0)
    return r


def send_from(fd: Int, buf: List[UInt8], pos: Int) -> Int:
    """send buf[pos:]. Returns bytes written, IO_AGAIN or IO_ERROR."""
    var n = len(buf) - pos
    if n <= 0:
        return 0
    var r = Int(
        external_call["send", Int](
            Int32(fd),
            Int(buf.unsafe_ptr()) + pos,
            n,
            Int32(0x4000 if not CompilationTarget.is_macos() else 0),
        )
    )
    if r < 0:
        var e = _errno()
        if _would_block(e) or e == _EINTR:
            return IO_AGAIN
        return IO_ERROR
    return r


def append_bytes(mut dst: List[UInt8], src: Span[UInt8, _]):
    var old = len(dst)
    var n = len(src)
    if n == 0:
        return
    dst.resize(old + n, 0)
    _ = external_call["memcpy", Int](
        Int(dst.unsafe_ptr()) + old, Int(src.unsafe_ptr()), n
    )


def append_str(mut dst: List[UInt8], s: String):
    append_bytes(dst, s.as_bytes())
