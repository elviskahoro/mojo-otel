"""gRPC server over HTTP/2 (SRV-300..): h2c prior knowledge and h2 over TLS
(ALPN), unary / client-streaming / server-streaming / bidirectional calls,
5-byte message framing with gzip, `grpc-timeout` deadlines, max message
size, trailers with `grpc-status` / `grpc-message`.

Handler contract (generic parameter, no dynamic dispatch):

- `on_message(path, call_id, msg, replies) -> Int`: called for every complete
  request message. Messages appended to `replies` are sent now. Return a gRPC
  status (0 = OK) to finish the call, or -1 to keep it open (streaming).
- `on_stream_end(path, call_id, replies, cancelled) -> Int`: the client
  half-closed (`cancelled=False`; the returned status finishes the call and
  `replies` are sent first) or the call was aborted by RST_STREAM, a deadline
  or a disconnect (`cancelled=True`; results are ignored).

`call_id` is unique per server: `(connection serial << 32) | h2 stream id`.
A handler error becomes status INTERNAL (13) with the error text; raise
`Error("grpc:<code>:<message>")` to choose the status.
"""

from mojo_otel.h2.hpack import Header
from mojo_otel.server.conn import ConnIO, drop_prefix
from mojo_otel.server.h2conn import (
    EV_DATA,
    EV_END,
    EV_HEADERS,
    EV_RESET,
    H2Conn,
    H2Config,
    H2Event,
    H2_CANCEL,
    H2_NO_ERROR,
)
from mojo_otel.server.sock import (
    POLLERR,
    POLLHUP,
    POLLIN,
    POLLNVAL,
    POLLOUT,
    PollFd,
    accept_fd,
    append_bytes,
    append_str,
    bound_port,
    close_fd,
    file_exists,
    now_ms,
    poll_fds,
    ready_events,
    ready_map,
    tcp_listen,
)
from mojo_otel.server.tls import TlsCtx
from mojo_otel.budget import budget_available, budget_release, budget_reserve
from mojo_otel.zlib import gzip_compress, gzip_decompress
from mojo_otel.zstd import (
    zstd_compress,
    zstd_decompress_capped,
    is_zstd_encoding,
    zstd_level_for_encoding,
)

comptime ACCEPT_ENCODING = "identity,gzip,zstd,zstdarrow1,zstdarrow2,zstdarrow3,zstdarrow4,zstdarrow5,zstdarrow6,zstdarrow7,zstdarrow8,zstdarrow9,zstdarrow10"
comptime MAX_PENDING_WRITE = 16777216
comptime GRPC_OK = 0
comptime GRPC_CANCELLED = 1
comptime GRPC_UNKNOWN = 2
comptime GRPC_INVALID_ARGUMENT = 3
comptime GRPC_DEADLINE_EXCEEDED = 4
comptime GRPC_NOT_FOUND = 5
comptime GRPC_RESOURCE_EXHAUSTED = 8
comptime GRPC_UNIMPLEMENTED = 12
comptime GRPC_INTERNAL = 13
comptime GRPC_UNAVAILABLE = 14


trait GrpcHandler(Deinitable, Movable):
    def on_message(
        mut self,
        path: String,
        stream_id: Int,
        msg: Span[UInt8, _],
        mut replies: List[List[UInt8]],
    ) raises -> Int:
        ...

    def on_stream_end(
        mut self,
        path: String,
        stream_id: Int,
        mut replies: List[List[UInt8]],
        cancelled: Bool,
    ) raises -> Int:
        ...

    def authorize(mut self, authorization: String) raises -> Bool:
        """Called once per call with the `authorization` request header ("" when
        absent); False answers UNAUTHENTICATED (16). Default: accept."""
        return True


struct GrpcConfig(Copyable, Movable):
    var h2: H2Config
    var max_recv_msg_bytes: Int
    var compress_replies: Bool  # gzip replies for clients that accept gzip (a client that compresses its request is always answered with the same codec)
    var paths: List[String]  # when non-empty, other paths -> UNIMPLEMENTED
    var budget_addr: Int  # SEC-100: shared in-flight decoded-bytes budget, 0 = none

    def __init__(out self):
        self.h2 = H2Config()
        self.max_recv_msg_bytes = 4194304
        self.compress_replies = False
        self.paths = List[String]()
        self.budget_addr = 0


def grpc_message_encode(s: String) -> String:
    """Percent-encode a grpc-message value."""
    var o = List[UInt8]()
    var hexd = "0123456789ABCDEF".as_bytes()
    for b in s.as_bytes():
        if b < 32 or b > 126 or b == 37:
            o.append(37)
            o.append(hexd[Int(b) >> 4])
            o.append(hexd[Int(b) & 15])
        else:
            o.append(b)
    return String(unsafe_from_utf8=Span(o))


def parse_grpc_timeout_ms(v: String) -> Int:
    """`grpc-timeout` value to milliseconds; -1 when malformed, 0 = none."""
    var n = v.byte_length()
    if n < 2 or n > 9:
        return -1
    var b = v.as_bytes()
    var num = 0
    for i in range(n - 1):
        if b[i] < 48 or b[i] > 57:
            return -1
        num = num * 10 + Int(b[i]) - 48
    var u = Int(b[n - 1])
    if u == 72:  # H
        return max(1, num * 3600000)
    if u == 77:  # M
        return max(1, num * 60000)
    if u == 83:  # S
        return max(1, num * 1000)
    if u == 109:  # m
        return max(1, num)
    if u == 117:  # u
        return max(1, (num + 999) // 1000)
    if u == 110:  # n
        return max(1, (num + 999999) // 1000000)
    return -1


def _has_token(value: String, token: String) -> Bool:
    var parts = value.lower().split(",")
    for p in parts:
        if String(p.strip()) == token:
            return True
    return False


def _error_status(e: Error) -> Tuple[Int, String]:
    var m = String(e)
    if m.startswith("grpc:"):
        var rest = String(m[byte=5:])
        var c = rest.find(":")
        if c:
            var code = 0
            var ok = c.value() > 0
            for b in rest[byte = 0 : c.value()].as_bytes():
                if b < 48 or b > 57:
                    ok = False
                else:
                    code = code * 10 + Int(b) - 48
            if ok:
                return (code, String(rest[byte = c.value() + 1 :]))
    if m.find("decode budget exhausted"):
        return (GRPC_RESOURCE_EXHAUSTED, m)
    return (GRPC_INTERNAL, m)


struct GrpcServer[H: GrpcHandler](Movable):
    var handler: Self.H
    var cfg: GrpcConfig
    var listen_fd: Int
    var tls: TlsCtx
    var conns: List[H2Conn]
    var stopping: Bool
    var next_serial: Int
    var accepted: Int
    var rejected: Int
    var evicted: Int
    var calls: Int
    var messages: Int
    var req_encodings: List[
        String
    ]  # distinct request grpc-encoding values seen ("identity" when absent), for tests and diagnostics

    def __init__(
        out self,
        var handler: Self.H,
        host: String,
        port: Int,
        cfg: GrpcConfig = GrpcConfig(),
    ) raises:
        self.handler = handler^
        self.cfg = cfg.copy()
        self.tls = TlsCtx()
        self.listen_fd = tcp_listen(host, port)
        self.conns = List[H2Conn]()
        self.stopping = False
        self.next_serial = 1
        self.accepted = 0
        self.rejected = 0
        self.evicted = 0
        self.calls = 0
        self.messages = 0
        self.req_encodings = List[String]()

    def __init__(
        out self,
        var handler: Self.H,
        host: String,
        port: Int,
        var tls: TlsCtx,
        cfg: GrpcConfig = GrpcConfig(),
    ) raises:
        self.handler = handler^
        self.cfg = cfg.copy()
        self.tls = tls^
        self.listen_fd = tcp_listen(host, port)
        self.conns = List[H2Conn]()
        self.stopping = False
        self.next_serial = 1
        self.accepted = 0
        self.rejected = 0
        self.evicted = 0
        self.calls = 0
        self.messages = 0
        self.req_encodings = List[String]()

    def port(self) -> Int:
        return bound_port(self.listen_fd)

    def conn_count(self) -> Int:
        return len(self.conns)

    # ---- multiplexing interface ----------------------------------------

    def fds(self, mut out: List[PollFd]):
        if self.listen_fd >= 0:
            out.append(PollFd(self.listen_fd, POLLIN))
        for i in range(len(self.conns)):
            var ev = self.conns[i].io.events()
            if ev != 0:
                out.append(PollFd(self.conns[i].io.fd, ev))

    def has_pending(self) -> Bool:
        for i in range(len(self.conns)):
            if self.conns[i].io.has_backlog():
                return True
        return False

    def next_timeout_ms(self) -> Int:
        if self.has_pending():
            return 0
        if len(self.conns) == 0:
            return -1
        return 100

    # ---- replies -------------------------------------------------------

    def _frame_message(self, reply_enc: String, msg: List[UInt8]) raises -> List[UInt8]:
        var body: List[UInt8]
        var flag = 0
        if reply_enc == "gzip" and len(msg) > 0:
            body = gzip_compress(Span(msg))
            flag = 1
        elif is_zstd_encoding(reply_enc) and len(msg) > 0:
            body = zstd_compress(Span(msg), zstd_level_for_encoding(reply_enc))
            flag = 1
        else:
            body = msg.copy()
        var o = List[UInt8](capacity=5 + len(body))
        o.append(UInt8(flag))
        var n = len(body)
        o.append(UInt8((n >> 24) & 0xFF))
        o.append(UInt8((n >> 16) & 0xFF))
        o.append(UInt8((n >> 8) & 0xFF))
        o.append(UInt8(n & 0xFF))
        append_bytes(o, Span(body))
        return o^

    def _start_reply(mut self, i: Int, si: Int):
        if self.conns[i].streams[si].headers_sent:
            return
        var hs = List[Header]()
        hs.append(Header(":status", "200"))
        hs.append(Header("content-type", "application/grpc"))
        if self.conns[i].streams[si].reply_enc.byte_length() > 0:
            hs.append(Header("grpc-encoding", self.conns[i].streams[si].reply_enc))
        hs.append(Header("grpc-accept-encoding", ACCEPT_ENCODING))
        var sid = self.conns[i].streams[si].id
        self.conns[i].send_headers(sid, hs, False)

    def _send_replies(mut self, i: Int, si: Int, replies: List[List[UInt8]]) raises:
        if len(replies) == 0:
            return
        self._start_reply(i, si)
        var renc = self.conns[i].streams[si].reply_enc
        var sid = self.conns[i].streams[si].id
        for k in range(len(replies)):
            var framed = self._frame_message(renc, replies[k])
            self.conns[i].queue_data(sid, Span(framed))

    def _finish(mut self, i: Int, si: Int, status: Int, message: String):
        if self.conns[i].streams[si].done:
            return
        self.conns[i].streams[si].done = True
        self.conns[i].streams[si].in_buf = List[UInt8]()
        self.conns[i].streams[si].in_pos = 0
        var sid = self.conns[i].streams[si].id
        var tr = List[Header]()
        tr.append(Header("grpc-status", String(status)))
        if message.byte_length() > 0:
            tr.append(Header("grpc-message", grpc_message_encode(message)))
        var untouched = (
            not self.conns[i].streams[si].headers_sent
            and len(self.conns[i].streams[si].out) == 0
        )
        if untouched:
            # trailers-only response
            var hs = List[Header]()
            hs.append(Header(":status", "200"))
            hs.append(Header("content-type", "application/grpc"))
            for k in range(len(tr)):
                hs.append(Header(tr[k].name, tr[k].value))
            self.conns[i].send_headers(sid, hs, True)
            if not self.conns[i].streams[si].remote_closed:
                self.conns[i].send_rst(sid, H2_NO_ERROR)
                self.conns[i].streams[si].remote_closed = True
        else:
            self._start_reply(i, si)
            self.conns[i].queue_trailers(sid, tr^)

    def _reject_http(mut self, i: Int, si: Int, code: Int):
        """Non-gRPC request: plain HTTP error response."""
        if self.conns[i].streams[si].done:
            return
        self.conns[i].streams[si].done = True
        var sid = self.conns[i].streams[si].id
        var hs = List[Header]()
        hs.append(Header(":status", String(code)))
        hs.append(Header("content-length", "0"))
        self.conns[i].send_headers(sid, hs, True)
        if not self.conns[i].streams[si].remote_closed:
            self.conns[i].send_rst(sid, H2_NO_ERROR)
            self.conns[i].streams[si].remote_closed = True

    def _call_handler_error(mut self, i: Int, si: Int, e: Error):
        var st = _error_status(e)
        self._finish(i, si, st[0], st[1])

    def push(mut self, call_id: Int, msg: List[UInt8]) raises -> Bool:
        """Send one reply message on an open call from outside the handler."""
        var serial = call_id >> 32
        var sid = call_id & 0xFFFFFFFF
        for i in range(len(self.conns)):
            if self.conns[i].serial == serial:
                var si = self.conns[i].find(sid)
                if si < 0 or self.conns[i].streams[si].done:
                    return False
                var one = List[List[UInt8]]()
                one.append(msg.copy())
                self._send_replies(i, si, one)
                return True
        return False

    def finish(mut self, call_id: Int, status: Int, message: String = "") -> Bool:
        """End an open call from outside the handler."""
        var serial = call_id >> 32
        var sid = call_id & 0xFFFFFFFF
        for i in range(len(self.conns)):
            if self.conns[i].serial == serial:
                var si = self.conns[i].find(sid)
                if si < 0 or self.conns[i].streams[si].done:
                    return False
                self._finish(i, si, status, message)
                return True
        return False

    # ---- request handling ----------------------------------------------

    def _on_headers(mut self, i: Int, si: Int) raises:
        self.calls += 1
        var method = self.conns[i].streams[si].header(":method")
        var path = self.conns[i].streams[si].header(":path")
        var ctype = self.conns[i].streams[si].header("content-type")
        if method != "POST":
            self._reject_http(i, si, 405)
            return
        if not ctype.startswith("application/grpc"):
            self._reject_http(i, si, 415)
            return
        if not self.handler.authorize(
            self.conns[i].streams[si].header("authorization")
        ):
            self._finish(i, si, 16, "authentication failed")
            return
        self.conns[i].streams[si].path = path
        self.conns[i].streams[si].call_id = (self.conns[i].serial << 32) | self.conns[
            i
        ].streams[si].id
        var enc = self.conns[i].streams[si].header("grpc-encoding").lower()
        var seen = enc if enc.byte_length() > 0 else String("identity")
        var known_enc = False
        for k in range(len(self.req_encodings)):
            if self.req_encodings[k] == seen:
                known_enc = True
        if not known_enc and len(self.req_encodings) < 32:
            self.req_encodings.append(seen)
        if enc == "gzip" or is_zstd_encoding(enc):
            self.conns[i].streams[si].req_enc = enc
        elif enc.byte_length() > 0 and enc != "identity":
            self._finish(i, si, GRPC_UNIMPLEMENTED, "unsupported grpc-encoding " + enc)
            return
        var accept = self.conns[i].streams[si].header("grpc-accept-encoding")
        var renc = self.conns[i].streams[si].req_enc
        if renc.byte_length() == 0 and self.cfg.compress_replies:
            renc = String("gzip")
        if renc.byte_length() > 0 and not _has_token(accept, renc):
            renc = String("")
        self.conns[i].streams[si].reply_enc = renc
        var to = self.conns[i].streams[si].header("grpc-timeout")
        if to.byte_length() > 0:
            var ms = parse_grpc_timeout_ms(to)
            if ms < 0:
                self._finish(i, si, GRPC_INTERNAL, "bad grpc-timeout")
                return
            self.conns[i].streams[si].deadline_ms = now_ms() + ms
        if len(self.cfg.paths) > 0:
            var known = False
            for k in range(len(self.cfg.paths)):
                if self.cfg.paths[k] == path:
                    known = True
            if not known:
                self._finish(i, si, GRPC_UNIMPLEMENTED, "unknown method " + path)

    def _pump_messages(mut self, i: Int, si: Int) raises:
        while not self.conns[i].streams[si].done:
            var n = (
                len(self.conns[i].streams[si].in_buf) - self.conns[i].streams[si].in_pos
            )
            if n < 5:
                break
            var p = self.conns[i].streams[si].in_pos
            var flag = Int(self.conns[i].streams[si].in_buf[p])
            var mlen = (
                (Int(self.conns[i].streams[si].in_buf[p + 1]) << 24)
                | (Int(self.conns[i].streams[si].in_buf[p + 2]) << 16)
                | (Int(self.conns[i].streams[si].in_buf[p + 3]) << 8)
                | Int(self.conns[i].streams[si].in_buf[p + 4])
            )
            if mlen > self.cfg.max_recv_msg_bytes:
                self._finish(
                    i,
                    si,
                    GRPC_RESOURCE_EXHAUSTED,
                    "received message larger than max "
                    + String(self.cfg.max_recv_msg_bytes),
                )
                return
            if n < 5 + mlen:
                break
            var msg = List[UInt8](capacity=mlen)
            append_bytes(
                msg, Span(self.conns[i].streams[si].in_buf)[p + 5 : p + 5 + mlen]
            )
            self.conns[i].streams[si].in_pos = p + 5 + mlen
            if flag == 1:
                var qenc = self.conns[i].streams[si].req_enc
                if qenc.byte_length() == 0:
                    self._finish(
                        i, si, GRPC_INTERNAL, "compressed message without grpc-encoding"
                    )
                    return
                # SEC-100: inflate at most what is left of the server-wide budget
                var cap = min(
                    self.cfg.max_recv_msg_bytes, budget_available(self.cfg.budget_addr)
                )
                try:
                    var d: List[UInt8]
                    if qenc == "gzip":
                        d = gzip_decompress(Span(msg), cap)
                    else:
                        d = zstd_decompress_capped(Span(msg), cap)
                    msg = d^
                except e:
                    if String(e).find("exceeds limit"):
                        var short = cap < self.cfg.max_recv_msg_bytes
                        if short:
                            _ = budget_reserve(self.cfg.budget_addr, cap + 1)
                        self._finish(
                            i,
                            si,
                            GRPC_RESOURCE_EXHAUSTED,
                            "server decode memory budget exhausted" if short else "decompressed message too large",
                        )
                    else:
                        self._finish(i, si, GRPC_INTERNAL, "bad compressed message")
                    return
            elif flag != 0:
                self._finish(i, si, GRPC_INTERNAL, "bad compression flag")
                return
            var held = len(msg)
            if not budget_reserve(self.cfg.budget_addr, held):
                self._finish(
                    i,
                    si,
                    GRPC_RESOURCE_EXHAUSTED,
                    "server decode memory budget exhausted",
                )
                return
            self.messages += 1
            var replies = List[List[UInt8]]()
            var status = -1
            var path = self.conns[i].streams[si].path
            var cid = self.conns[i].streams[si].call_id
            var failed = False
            try:
                status = self.handler.on_message(path, cid, Span(msg), replies)
            except e:
                failed = True
                self._call_handler_error(i, si, e)
            budget_release(self.cfg.budget_addr, held)
            if failed:
                return
            try:
                self._send_replies(i, si, replies)
            except e:
                self._call_handler_error(i, si, e)
                return
            if status >= 0:
                self._finish(i, si, status, "")
        if self.conns[i].streams[si].in_pos > 0:
            drop_prefix(
                self.conns[i].streams[si].in_buf, self.conns[i].streams[si].in_pos
            )
            self.conns[i].streams[si].in_pos = 0

    def _on_end(mut self, i: Int, si: Int) raises:
        if self.conns[i].streams[si].done:
            return
        if len(self.conns[i].streams[si].in_buf) - self.conns[i].streams[si].in_pos > 0:
            self._finish(i, si, GRPC_INTERNAL, "incomplete message at end of stream")
            return
        var replies = List[List[UInt8]]()
        var status: Int
        var path = self.conns[i].streams[si].path
        var cid = self.conns[i].streams[si].call_id
        try:
            status = self.handler.on_stream_end(path, cid, replies, False)
        except e:
            self._call_handler_error(i, si, e)
            return
        try:
            self._send_replies(i, si, replies)
        except e:
            self._call_handler_error(i, si, e)
            return
        self._finish(i, si, max(status, 0), "")

    def _cancel(mut self, i: Int, si: Int):
        """Tell the handler a call was aborted (reset, deadline, disconnect)."""
        if (
            self.conns[i].streams[si].done
            or self.conns[i].streams[si].path.byte_length() == 0
        ):
            self.conns[i].streams[si].done = True
            return
        self.conns[i].streams[si].done = True
        var replies = List[List[UInt8]]()
        try:
            _ = self.handler.on_stream_end(
                self.conns[i].streams[si].path,
                self.conns[i].streams[si].call_id,
                replies,
                True,
            )
        except:
            pass

    def _process_events(mut self, i: Int) raises:
        var evs = List[H2Event]()
        swap(evs, self.conns[i].events)
        for k in range(len(evs)):
            var si = self.conns[i].find(evs[k].sid)
            if si < 0:
                continue
            var kind = evs[k].kind
            if kind == EV_HEADERS:
                self._on_headers(i, si)
            elif kind == EV_DATA:
                self._pump_messages(i, si)
            elif kind == EV_END:
                self._on_end(i, si)
            elif kind == EV_RESET:
                self._cancel(i, si)

    def _check_deadlines(mut self, i: Int, now: Int):
        for si in range(len(self.conns[i].streams)):
            var dl = self.conns[i].streams[si].deadline_ms
            if dl > 0 and not self.conns[i].streams[si].done and now >= dl:
                self._cancel(i, si)
                self.conns[i].streams[si].done = False
                self._finish(i, si, GRPC_DEADLINE_EXCEEDED, "Deadline Exceeded")

    def _service_conn(mut self, i: Int, rev: Int) raises:
        if (rev & (POLLERR | POLLNVAL)) != 0:
            self.conns[i].io.dead = True
            return
        if (
            self.conns[i].io.handshaking
            or (rev & (POLLIN | POLLHUP | POLLOUT)) != 0
            or self.conns[i].io.has_backlog()
        ):
            self.conns[i].io.pump_read()
        if self.conns[i].io.handshaking or self.conns[i].io.dead:
            return
        for _ in range(32):
            self.conns[i].feed()
            self._process_events(i)
            self.conns[i].flush()
            var before = self.conns[i].io.pending_write()
            self.conns[i].io.pump_write()
            if self.conns[i].io.dead or before == 0:
                break
            if self.conns[i].io.pending_write() >= before:
                break
        self.conns[i].sweep()

    def service(mut self, ready: List[PollFd]) raises:
        # Connections that existed when the shared poll list was built. A
        # connection accepted below may reuse the fd number of a connection
        # another server closed earlier in this same turn, so it must not
        # inherit that fd's (stale) revents; level-triggered poll reports it
        # on the next turn.
        var n_polled = len(self.conns)
        if self.listen_fd >= 0 and (ready_events(ready, self.listen_fd) & POLLIN) != 0:
            for _ in range(256):
                var fd = accept_fd(self.listen_fd)
                if fd < 0:
                    break
                if len(self.conns) >= self.cfg.h2.max_conns and not self.stopping:
                    # At the limit: make room by evicting the longest-idle
                    # preface-less connection instead of refusing a
                    # new (likely valid) client; abusive idlers go first.
                    var victim = self._idlest_conn()
                    if victim >= 0:
                        self.evicted += 1
                        if victim < n_polled:
                            n_polled -= 1
                        self._drop_conn(victim)
                if len(self.conns) >= self.cfg.h2.max_conns or self.stopping:
                    self.rejected += 1
                    close_fd(fd)
                    continue
                self.accepted += 1
                var serial = self.next_serial
                self.next_serial += 1
                self.conns.append(H2Conn(ConnIO(fd, self.tls), self.cfg.h2, serial))
        var now = now_ms()
        var rmap = ready_map(ready)
        var i = 0
        var visited = 0
        while i < len(self.conns):
            var rev = rmap.get(self.conns[i].io.fd, 0) if visited < n_polled else 0
            visited += 1
            self._check_deadlines(i, now)
            if rev != 0 or self.conns[i].io.has_backlog():
                self._service_conn(i, rev)
            else:
                self.conns[i].flush()
                if (
                    self.conns[i].io.pending_write() > 0
                    or len(self.conns[i].events) > 0
                ):
                    self._process_events(i)
                    self.conns[i].flush()
                    self.conns[i].io.pump_write()
                    self.conns[i].sweep()
            var c_done = self.conns[i].io.dead
            # FUZZ-122: control-frame replies (PING acks, SETTINGS acks, RST) are
            # not covered by the DATA flow-control budget; a peer that floods
            # them and never reads must not grow the write buffer without bound.
            if self.conns[i].io.pending_write() > MAX_PENDING_WRITE:
                c_done = True
            # FUZZ-123: a connection that never sends the client preface is
            # dropped after `handshake_timeout_ms` (TLS or not).
            if not c_done and not self.conns[i].got_preface:
                if now - self.conns[i].io.born > self.cfg.h2.handshake_timeout_ms:
                    c_done = True
            if (
                not c_done
                and self.conns[i].io.eof
                and not self.conns[i].io.has_backlog()
                and len(self.conns[i].events) == 0
            ):
                # FUZZ-125: after EOF a leftover partial frame can never complete;
                # waiting for the idle timeout (120 s) pinned the fd and a
                # connection slot for every abandoned half-sent request.
                if (
                    self.conns[i].io.unread() == 0
                    or self.conns[i].io.pending_write() == 0
                ):
                    c_done = True
            if (
                not c_done
                and self.conns[i].io.close_after_flush
                and self.conns[i].io.pending_write() == 0
            ):
                c_done = True
            if not c_done and self.conns[i].io.handshaking:
                if now - self.conns[i].io.born > self.cfg.h2.handshake_timeout_ms:
                    c_done = True
            if (
                not c_done
                and now - self.conns[i].io.last_active > self.cfg.h2.idle_timeout_ms
            ):
                if self.conns[i].open_streams() == 0:
                    c_done = True
            if c_done:
                self._drop_conn(i)
            else:
                i += 1

    def _idlest_conn(self) -> Int:
        """Index of the longest-idle connection that never sent a preface, or -1."""
        var best = -1
        var best_t = 0
        for i in range(len(self.conns)):
            # only connections that never sent the client preface (half-open
            # or silent); an established client is never evicted
            if (
                self.conns[i].got_preface
                or self.conns[i].open_streams() != 0
                or self.conns[i].io.pending_write() > 0
            ):
                continue
            if self.conns[i].io.handshaking:
                continue
            var t = self.conns[i].io.last_active
            if best < 0 or t < best_t:
                best = i
                best_t = t
        return best

    def _drop_conn(mut self, i: Int):
        for si in range(len(self.conns[i].streams)):
            self._cancel(i, si)
        self.conns[i].io.close()
        _ = self.conns.pop(i)

    def shutdown(mut self):
        """Stop accepting and send GOAWAY on every connection."""
        self.stopping = True
        if self.listen_fd >= 0:
            close_fd(self.listen_fd)
            self.listen_fd = -1
        for i in range(len(self.conns)):
            self.conns[i].send_goaway(H2_NO_ERROR)

    def run_once(mut self, timeout_ms: Int = 50) raises:
        var fds = List[PollFd]()
        self.fds(fds)
        var t = timeout_ms
        if self.has_pending():
            t = 0
        _ = poll_fds(fds, t)
        self.service(fds)

    def run_until(mut self, stop_file: String = "", max_ms: Int = 60000) raises -> Bool:
        var t0 = now_ms()
        while not self.stopping:
            if stop_file.byte_length() > 0 and file_exists(stop_file):
                return True
            if now_ms() - t0 > max_ms:
                return False
            self.run_once(20)
        return True

    def close(mut self):
        if self.listen_fd >= 0:
            close_fd(self.listen_fd)
            self.listen_fd = -1
        for i in range(len(self.conns)):
            for si in range(len(self.conns[i].streams)):
                self._cancel(i, si)
            self.conns[i].io.close()
        self.conns = List[H2Conn]()
        self.tls.close()
