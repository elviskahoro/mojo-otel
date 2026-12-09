"""One accepted connection: non-blocking plain or TLS byte pipe with buffers.

`rbuf[rpos:]` holds received, unconsumed bytes; the protocol layer consumes by
advancing `rpos`. `wbuf[wpos:]` holds bytes queued for the peer. TLS handshake
and WANT_READ/WANT_WRITE are handled here so protocol code never sees them.
"""

from std.ffi import OwnedDLHandle, external_call

from mojo_otel.mem import Buf, byte_at, peek_int
from mojo_otel.server.sock import (
    IO_AGAIN,
    IO_ERROR,
    POLLIN,
    POLLOUT,
    append_bytes,
    close_fd,
    now_ms,
    recv_tail,
    send_from,
)
from mojo_otel.server.tls import TlsCtx, ssl_lib_path

comptime READ_CHUNK = 65536
comptime _ERR_WANT_READ = 2
comptime _ERR_WANT_WRITE = 3
comptime _ERR_ZERO_RETURN = 6


def drop_prefix(mut buf: List[UInt8], n: Int):
    """Remove the first `n` bytes of `buf`."""
    var total = len(buf)
    if n <= 0:
        return
    if n >= total:
        buf.resize(0, 0)
        return
    _ = external_call["memmove", Int](
        Int(buf.unsafe_ptr()), Int(buf.unsafe_ptr()) + n, total - n
    )
    buf.resize(total - n, 0)


struct ConnIO(Movable):
    var fd: Int
    var tls: Bool
    var ssl: Int
    var lib: OwnedDLHandle
    var handshaking: Bool
    var hs_want_write: Bool
    var rd_wants_write: Bool
    var wr_wants_read: Bool
    var alpn: String
    var rbuf: List[UInt8]
    var rpos: Int
    var wbuf: List[UInt8]
    var wpos: Int
    var eof: Bool
    var dead: Bool
    var close_after_flush: Bool
    var paused_read: Bool
    var max_rbuf: Int
    var last_active: Int
    var born: Int
    var bytes_in: Int
    var bytes_out: Int

    def __init__(out self, fd: Int, tls_ctx: TlsCtx, max_rbuf: Int = 8388608) raises:
        self.fd = fd
        self.tls = tls_ctx.enabled
        self.ssl = 0
        self.handshaking = False
        self.hs_want_write = False
        self.rd_wants_write = False
        self.wr_wants_read = False
        self.alpn = String("")
        self.rbuf = List[UInt8]()
        self.rpos = 0
        self.wbuf = List[UInt8]()
        self.wpos = 0
        self.eof = False
        self.dead = False
        self.close_after_flush = False
        self.paused_read = False
        self.max_rbuf = max_rbuf
        self.last_active = now_ms()
        self.born = self.last_active
        self.bytes_in = 0
        self.bytes_out = 0
        if tls_ctx.enabled:
            self.lib = OwnedDLHandle(ssl_lib_path())
            self.ssl = self.lib.call["SSL_new", Int](tls_ctx.ctx)
            if self.ssl == 0:
                raise Error("tls: SSL_new failed")
            _ = self.lib.call["SSL_set_fd", Int32](self.ssl, Int32(fd))
            self.lib.call["SSL_set_accept_state", NoneType](self.ssl)
            self.handshaking = True
        else:
            self.lib = OwnedDLHandle()

    # ---- buffers -------------------------------------------------------

    def unread(self) -> Int:
        return len(self.rbuf) - self.rpos

    def pending_write(self) -> Int:
        return len(self.wbuf) - self.wpos

    def consume(mut self, n: Int):
        self.rpos += n
        if self.rpos >= len(self.rbuf):
            self.rbuf.resize(0, 0)
            self.rpos = 0
        elif self.rpos > 262144:
            drop_prefix(self.rbuf, self.rpos)
            self.rpos = 0

    def write(mut self, data: Span[UInt8, _]):
        append_bytes(self.wbuf, data)

    def has_backlog(self) -> Bool:
        """Work that needs service() even without a poll event."""
        return self.paused_read and self.unread() < self.max_rbuf

    # ---- poll interest -------------------------------------------------

    def events(self) -> Int:
        var ev = 0
        if self.handshaking:
            ev = POLLIN
            if self.hs_want_write:
                ev |= POLLOUT
            return ev
        if not self.eof and not self.dead and not self.paused_read:
            ev |= POLLIN
        if self.pending_write() > 0 or self.rd_wants_write:
            ev |= POLLOUT
        return ev

    # ---- TLS -----------------------------------------------------------

    def _ssl_error(mut self, r: Int) -> Int:
        return Int(self.lib.call["SSL_get_error", Int32](self.ssl, Int32(r)))

    def _handshake(mut self):
        self.lib.call["ERR_clear_error", NoneType]()
        var r = Int(self.lib.call["SSL_accept", Int32](self.ssl))
        if r == 1:
            self.handshaking = False
            self.hs_want_write = False
            var sel = Buf(16)
            self.lib.call["SSL_get0_alpn_selected", NoneType](
                self.ssl, sel.addr(), sel.addr() + 8
            )
            var sp = sel.get_int(0)
            var n = sel.get_int(8)
            if sp != 0 and n > 0:
                var bs = List[UInt8]()
                for i in range(n):
                    bs.append(byte_at(sp, i))
                self.alpn = String(unsafe_from_utf8=Span(bs))
            return
        var e = self._ssl_error(r)
        if e == _ERR_WANT_READ:
            self.hs_want_write = False
        elif e == _ERR_WANT_WRITE:
            self.hs_want_write = True
        else:
            self.dead = True

    # ---- I/O -----------------------------------------------------------

    def pump_read(mut self):
        """Read everything available (bounded by `max_rbuf`)."""
        if self.dead:
            return
        if self.handshaking:
            self._handshake()
            if self.handshaking or self.dead:
                return
        self.paused_read = False
        self.rd_wants_write = False
        while not self.eof and not self.dead:
            if self.unread() >= self.max_rbuf:
                self.paused_read = True
                break
            var r: Int
            if self.tls:
                var old = len(self.rbuf)
                self.rbuf.resize(old + READ_CHUNK, 0)
                self.lib.call["ERR_clear_error", NoneType]()
                r = Int(
                    self.lib.call["SSL_read", Int32](
                        self.ssl, Int(self.rbuf.unsafe_ptr()) + old, Int32(READ_CHUNK)
                    )
                )
                if r > 0:
                    self.rbuf.resize(old + r, 0)
                else:
                    self.rbuf.resize(old, 0)
                    var e = self._ssl_error(r)
                    if e == _ERR_WANT_READ:
                        r = IO_AGAIN
                    elif e == _ERR_WANT_WRITE:
                        self.rd_wants_write = True
                        r = IO_AGAIN
                    else:
                        r = 0  # close_notify, abrupt EOF or error: end of stream
            else:
                r = recv_tail(self.fd, self.rbuf, READ_CHUNK)
            if r > 0:
                self.bytes_in += r
                self.last_active = now_ms()
            elif r == 0:
                self.eof = True
            elif r == IO_AGAIN:
                break
            else:
                self.dead = True

    def pump_write(mut self):
        if self.dead or self.handshaking:
            return
        self.wr_wants_read = False
        while self.pending_write() > 0:
            var w: Int
            if self.tls:
                self.lib.call["ERR_clear_error", NoneType]()
                var n = self.pending_write()
                w = Int(
                    self.lib.call["SSL_write", Int32](
                        self.ssl, Int(self.wbuf.unsafe_ptr()) + self.wpos, Int32(n)
                    )
                )
                if w <= 0:
                    var e = self._ssl_error(w)
                    if e == _ERR_WANT_WRITE:
                        w = IO_AGAIN
                    elif e == _ERR_WANT_READ:
                        self.wr_wants_read = True
                        w = IO_AGAIN
                    else:
                        w = IO_ERROR
            else:
                w = send_from(self.fd, self.wbuf, self.wpos)
            if w > 0:
                self.wpos += w
                self.bytes_out += w
                self.last_active = now_ms()
            elif w == IO_AGAIN:
                break
            else:
                self.dead = True
                break
        if self.wpos >= len(self.wbuf):
            self.wbuf.resize(0, 0)
            self.wpos = 0
        elif self.wpos > 1048576:
            drop_prefix(self.wbuf, self.wpos)
            self.wpos = 0

    def close(mut self):
        if self.fd >= 0:
            if self.tls and self.ssl != 0:
                if not self.handshaking and not self.dead:
                    _ = self.lib.call["SSL_shutdown", Int32](self.ssl)
                self.lib.call["SSL_free", NoneType](self.ssl)
                self.ssl = 0
            close_fd(self.fd)
            self.fd = -1
