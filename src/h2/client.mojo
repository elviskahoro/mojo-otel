"""HTTP/2 client (RFC 9113) over a blocking `mojo_otel.net.Conn`.

Supports connection preface, SETTINGS (+ACK, peer initial window and
MAX_FRAME_SIZE honoured), HEADERS/CONTINUATION (HPACK), DATA, WINDOW_UPDATE
flow control in both directions, PING ack, GOAWAY and RST_STREAM. One active
stream at a time (stream ids increase 1, 3, 5, ... across sequential
streams); frames for other streams are ignored, but connection-level flow
control is still accounted for.

Receive flow control: WINDOW_UPDATE is sent as data arrives (the receive
buffer is unbounded), which keeps a peer that interleaves reads and writes
from deadlocking.

Written fresh; informed by github.com/nsalerni/mojo-http2 (Apache-2.0).
"""

from std.ffi import external_call
from std.sys import CompilationTarget
from std.time import monotonic

from mojo_otel.h2.hpack import Header, HpackDecoder, HpackEncoder
from mojo_otel.net import Conn

comptime FRAME_DATA = 0
comptime FRAME_HEADERS = 1
comptime FRAME_PRIORITY = 2
comptime FRAME_RST_STREAM = 3
comptime FRAME_SETTINGS = 4
comptime FRAME_PUSH_PROMISE = 5
comptime FRAME_PING = 6
comptime FRAME_GOAWAY = 7
comptime FRAME_WINDOW_UPDATE = 8
comptime FRAME_CONTINUATION = 9

comptime FLAG_END_STREAM = 1
comptime FLAG_ACK = 1
comptime FLAG_END_HEADERS = 4
comptime FLAG_PADDED = 8
comptime FLAG_PRIORITY = 0x20

comptime SETTINGS_HEADER_TABLE_SIZE = 1
comptime SETTINGS_ENABLE_PUSH = 2
comptime SETTINGS_MAX_CONCURRENT_STREAMS = 3
comptime SETTINGS_INITIAL_WINDOW_SIZE = 4
comptime SETTINGS_MAX_FRAME_SIZE = 5

comptime DEFAULT_WINDOW = 65535
comptime ERR_CANCEL = 8

comptime DEADLINE_PREFIX = "h2: deadline exceeded"


def _preface() -> List[UInt8]:
    var s = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
    var o = List[UInt8]()
    for b in s.as_bytes():
        o.append(b)
    return o^


def _put24(mut o: List[UInt8], v: Int):
    o.append(UInt8((v >> 16) & 0xFF))
    o.append(UInt8((v >> 8) & 0xFF))
    o.append(UInt8(v & 0xFF))


def _put32(mut o: List[UInt8], v: Int):
    o.append(UInt8((v >> 24) & 0xFF))
    o.append(UInt8((v >> 16) & 0xFF))
    o.append(UInt8((v >> 8) & 0xFF))
    o.append(UInt8(v & 0xFF))


def _get32(b: List[UInt8], off: Int) -> Int:
    return (
        (Int(b[off]) << 24)
        | (Int(b[off + 1]) << 16)
        | (Int(b[off + 2]) << 8)
        | Int(b[off + 3])
    )


def make_frame(
    ftype: Int, flags: Int, stream: Int, payload: Span[UInt8, _]
) -> List[UInt8]:
    var o = List[UInt8](capacity=9 + len(payload))
    _put24(o, len(payload))
    o.append(UInt8(ftype))
    o.append(UInt8(flags))
    _put32(o, stream & 0x7FFFFFFF)
    for i in range(len(payload)):
        o.append(payload[i])
    return o^


struct H2Stream(Movable):
    """Per-stream state of a multiplexed call (see `H2Client.open_call`)."""

    var used: Bool
    var id: Int
    var send_window: Int
    var recv_window: Int
    var resp_headers: List[Header]
    var trailers: List[Header]
    var got_headers: Bool
    var got_trailers: Bool
    var data_buf: List[UInt8]
    var remote_closed: Bool
    var local_closed: Bool
    var reset_code: Int  # -1 if not reset

    def __init__(out self):
        self.used = False
        self.id = 0
        self.send_window = 0
        self.recv_window = 0
        self.resp_headers = List[Header]()
        self.trailers = List[Header]()
        self.got_headers = False
        self.got_trailers = False
        self.data_buf = List[UInt8]()
        self.remote_closed = False
        self.local_closed = False
        self.reset_code = -1

    def reset(mut self, id: Int, send_window: Int, local_closed: Bool):
        self.used = True
        self.id = id
        self.send_window = send_window
        self.recv_window = DEFAULT_WINDOW
        self.resp_headers = List[Header]()
        self.trailers = List[Header]()
        self.got_headers = False
        self.got_trailers = False
        self.data_buf = List[UInt8]()
        self.remote_closed = False
        self.local_closed = local_closed
        self.reset_code = -1

    def on_headers(mut self, var hs: List[Header], end_stream: Bool):
        if not self.got_headers:
            if (
                len(hs) > 0
                and hs[0].name == ":status"
                and hs[0].value.byte_length() == 3
            ):
                if hs[0].value.as_bytes()[0] == UInt8(ord("1")):
                    return
            self.resp_headers = hs^
            self.got_headers = True
        else:
            self.trailers = hs^
            self.got_trailers = True
        if end_stream:
            self.remote_closed = True

    def wire_closed(self) -> Bool:
        return self.remote_closed and self.local_closed


struct H2Client(Movable):
    var conn: Conn
    var enc: HpackEncoder
    var dec: HpackDecoder
    var rbuf: List[UInt8]
    var rpos: Int
    var tmp: List[UInt8]
    var closed: Bool
    # peer settings
    var peer_max_frame: Int
    var peer_initial_window: Int
    # flow control
    var conn_send_window: Int
    var stream_send_window: Int
    var conn_recv_window: Int
    var stream_recv_window: Int
    # goaway
    var goaway_received: Bool
    var goaway_last_stream: Int
    var goaway_code: Int
    # current stream
    var next_stream_id: Int
    var stream_id: Int
    var resp_headers: List[Header]
    var trailers: List[Header]
    var got_headers: Bool
    var got_trailers: Bool
    var data_buf: List[UInt8]
    var remote_closed: Bool
    var local_closed: Bool
    var reset_code: Int  # -1 if not reset
    # header block assembly
    var hb_stream: Int
    var hb_buf: List[UInt8]
    var hb_end_stream: Bool
    var hb_active: Bool
    # absolute monotonic deadline in ns (0 = none)
    var deadline_ns: Int
    var timeout_secs: Int
    var got_settings: Bool
    # multiplexed calls (open_call API); handle = index into `streams`
    var streams: List[H2Stream]
    var peer_max_streams: Int
    var rcv_custom: Bool
    # When True, multiplexed DATA does not eagerly replenish the stream
    # receive window; `take_on` sends WINDOW_UPDATE as the caller drains
    # `data_buf`, bounding per-stream buffering to one initial window
    # (issue #99). Default False keeps the legacy eager behaviour that
    # gRPC callers rely on.
    var bounded_recv: Bool

    def __init__(
        out self,
        host: String,
        port: Int,
        use_tls: Bool = False,
        verify: Bool = True,
        ca_file: String = "",
        timeout_secs: Int = 30,
        alpn_list: String = "",
    ) raises:
        """Connect and perform the HTTP/2 preface exchange.

        TLS connections negotiate ALPN "h2" (strictly, unless `alpn_list`
        is given, in which case `negotiated_alpn()` reports what the peer
        selected); plaintext uses prior knowledge (h2c).
        """
        self.conn = Conn(
            host,
            port,
            use_tls=use_tls,
            verify=verify,
            ca_file=ca_file,
            timeout_secs=timeout_secs,
            alpn="h2" if (use_tls and alpn_list.byte_length() == 0) else "",
            alpn_list=alpn_list,
        )
        self.bounded_recv = False
        self.enc = HpackEncoder()
        self.dec = HpackDecoder()
        self.rbuf = List[UInt8]()
        self.rpos = 0
        self.tmp = List[UInt8](length=32768, fill=0)
        self.closed = False
        self.peer_max_frame = 16384
        self.peer_initial_window = DEFAULT_WINDOW
        self.conn_send_window = DEFAULT_WINDOW
        self.stream_send_window = DEFAULT_WINDOW
        self.conn_recv_window = DEFAULT_WINDOW
        self.stream_recv_window = DEFAULT_WINDOW
        self.goaway_received = False
        self.goaway_last_stream = 0
        self.goaway_code = 0
        self.next_stream_id = 1
        self.stream_id = 0
        self.resp_headers = List[Header]()
        self.trailers = List[Header]()
        self.got_headers = False
        self.got_trailers = False
        self.data_buf = List[UInt8]()
        self.remote_closed = False
        self.local_closed = False
        self.reset_code = -1
        self.hb_stream = 0
        self.hb_buf = List[UInt8]()
        self.hb_end_stream = False
        self.hb_active = False
        self.deadline_ns = 0
        self.timeout_secs = timeout_secs
        self.got_settings = False
        self.streams = List[H2Stream]()
        self.peer_max_streams = 0x7FFFFFFF
        self.rcv_custom = False
        var out = _preface()
        # SETTINGS: ENABLE_PUSH = 0
        var sp = List[UInt8]()
        sp.append(0)
        sp.append(UInt8(SETTINGS_ENABLE_PUSH))
        _put32(sp, 0)
        var f = make_frame(FRAME_SETTINGS, 0, 0, Span(sp))
        for i in range(len(f)):
            out.append(f[i])
        self.conn.send_all(Span(out))

    # ------------------------------------------------------------------
    # low level IO
    # ------------------------------------------------------------------
    def _set_recv_timeout_ms(mut self, ms: Int):
        var tv = List[Int](length=2, fill=0)
        tv[0] = ms // 1000
        tv[1] = (ms % 1000) * 1000
        comptime sol = Int32(0xFFFF) if CompilationTarget.is_macos() else Int32(1)
        comptime rcv = Int32(0x1006) if CompilationTarget.is_macos() else Int32(20)
        _ = external_call["setsockopt", Int32](
            self.conn.fd, sol, rcv, Int(tv.unsafe_ptr()), Int32(16)
        )

    def _check_deadline(self) raises:
        if self.deadline_ns > 0 and Int(monotonic()) >= self.deadline_ns:
            raise Error(DEADLINE_PREFIX)

    def _fill(mut self) raises:
        """Read more bytes from the socket into rbuf (blocking)."""
        if self.deadline_ns > 0:
            var rem = (self.deadline_ns - Int(monotonic())) // 1000000
            if rem <= 0:
                raise Error(DEADLINE_PREFIX)
            self._set_recv_timeout_ms(rem + 1)
            self.rcv_custom = True
        elif self.rcv_custom:
            self._set_recv_timeout_ms(self.timeout_secs * 1000)
            self.rcv_custom = False
        var n: Int
        try:
            n = self.conn.recv_some(Int(self.tmp.unsafe_ptr()), len(self.tmp))
        except e:
            if self.deadline_ns > 0 and Int(monotonic()) >= self.deadline_ns:
                raise Error(DEADLINE_PREFIX)
            raise Error("h2: read failed: " + String(e))
        if n <= 0:
            if self.deadline_ns > 0 and Int(monotonic()) >= self.deadline_ns:
                raise Error(DEADLINE_PREFIX)
            raise Error("h2: connection closed by peer")
        if self.rpos > 65536 and self.rpos * 2 > len(self.rbuf):
            var nb = List[UInt8](capacity=len(self.rbuf) - self.rpos + n)
            for i in range(self.rpos, len(self.rbuf)):
                nb.append(self.rbuf[i])
            self.rbuf = nb^
            self.rpos = 0
        for i in range(n):
            self.rbuf.append(self.tmp[i])

    def _need(mut self, n: Int) raises:
        while len(self.rbuf) - self.rpos < n:
            self._fill()

    def _write(mut self, frame: List[UInt8]) raises:
        if self.closed:
            raise Error("h2: connection closed")
        try:
            self.conn.send_all(Span(frame))
        except e:
            raise Error("h2: write failed: " + String(e))

    def _send_window_update(mut self, stream: Int, inc: Int) raises:
        var p = List[UInt8]()
        _put32(p, inc)
        self._write(make_frame(FRAME_WINDOW_UPDATE, 0, stream, Span(p)))

    # ------------------------------------------------------------------
    # frame processing
    # ------------------------------------------------------------------
    def pump(mut self) raises:
        """Read and process exactly one frame from the peer."""
        self._check_deadline()
        self._need(9)
        var o = self.rpos
        var length = (
            (Int(self.rbuf[o]) << 16)
            | (Int(self.rbuf[o + 1]) << 8)
            | Int(self.rbuf[o + 2])
        )
        var ftype = Int(self.rbuf[o + 3])
        var flags = Int(self.rbuf[o + 4])
        var sid = _get32(self.rbuf, o + 5) & 0x7FFFFFFF
        if length > 16384 + 1048576:
            raise Error("h2: frame too large")
        self._need(9 + length)
        o = self.rpos + 9
        var payload = List[UInt8](capacity=length)
        for i in range(length):
            payload.append(self.rbuf[o + i])
        self.rpos += 9 + length
        self._handle(ftype, flags, sid, payload^)

    def _handle(
        mut self, ftype: Int, flags: Int, sid: Int, var payload: List[UInt8]
    ) raises:
        if self.hb_active and ftype != FRAME_CONTINUATION:
            raise Error("h2: expected CONTINUATION")
        if ftype == FRAME_SETTINGS:
            if (flags & FLAG_ACK) != 0:
                return
            self.got_settings = True
            var i = 0
            while i + 6 <= len(payload):
                var ident = (Int(payload[i]) << 8) | Int(payload[i + 1])
                var val = _get32(payload, i + 2)
                i += 6
                if ident == SETTINGS_HEADER_TABLE_SIZE:
                    self.enc.set_max_table_size(min(val, 4096))
                elif ident == SETTINGS_INITIAL_WINDOW_SIZE:
                    if val > 0x7FFFFFFF:
                        raise Error("h2: bad initial window size")
                    self.stream_send_window += val - self.peer_initial_window
                    for k in range(len(self.streams)):
                        if self.streams[k].used:
                            self.streams[k].send_window += (
                                val - self.peer_initial_window
                            )
                    self.peer_initial_window = val
                elif ident == SETTINGS_MAX_CONCURRENT_STREAMS:
                    self.peer_max_streams = val
                elif ident == SETTINGS_MAX_FRAME_SIZE:
                    if val < 16384 or val > 16777215:
                        raise Error("h2: bad max frame size")
                    self.peer_max_frame = val
            self._write(make_frame(FRAME_SETTINGS, FLAG_ACK, 0, Span(List[UInt8]())))
        elif ftype == FRAME_PING:
            if (flags & FLAG_ACK) == 0:
                self._write(make_frame(FRAME_PING, FLAG_ACK, 0, Span(payload)))
        elif ftype == FRAME_WINDOW_UPDATE:
            if len(payload) != 4:
                raise Error("h2: bad WINDOW_UPDATE")
            var inc = _get32(payload, 0) & 0x7FFFFFFF
            if sid == 0:
                self.conn_send_window += inc
            elif sid == self.stream_id:
                self.stream_send_window += inc
            else:
                var k = self._slot(sid)
                if k >= 0:
                    self.streams[k].send_window += inc
        elif ftype == FRAME_GOAWAY:
            self.goaway_received = True
            self.goaway_last_stream = _get32(payload, 0) & 0x7FFFFFFF
            self.goaway_code = _get32(payload, 4)
            if self.stream_id > self.goaway_last_stream and not self.remote_closed:
                self.reset_code = self.goaway_code
                self.remote_closed = True
            for k in range(len(self.streams)):
                if (
                    self.streams[k].used
                    and self.streams[k].id > self.goaway_last_stream
                    and not self.streams[k].remote_closed
                ):
                    self.streams[k].reset_code = self.goaway_code
                    self.streams[k].remote_closed = True
                    self.streams[k].local_closed = True
        elif ftype == FRAME_RST_STREAM:
            if sid == self.stream_id and len(payload) == 4:
                self.reset_code = _get32(payload, 0)
                self.remote_closed = True
                self.local_closed = True
            elif len(payload) == 4:
                var k = self._slot(sid)
                if k >= 0:
                    self.streams[k].reset_code = _get32(payload, 0)
                    self.streams[k].remote_closed = True
                    self.streams[k].local_closed = True
        elif ftype == FRAME_DATA:
            var n = len(payload)
            var start = 0
            var end = n
            if (flags & FLAG_PADDED) != 0:
                var pad = Int(payload[0])
                start = 1
                end = n - pad
                if end < start:
                    raise Error("h2: bad DATA padding")
            self.conn_recv_window -= n
            if sid == self.stream_id:
                self.stream_recv_window -= n
                for i in range(start, end):
                    self.data_buf.append(payload[i])
                if (flags & FLAG_END_STREAM) != 0:
                    self.remote_closed = True
            else:
                var k = self._slot(sid)
                if k >= 0 and not self.streams[k].remote_closed:
                    self.streams[k].recv_window -= n
                    for i in range(start, end):
                        self.streams[k].data_buf.append(payload[i])
                    if (flags & FLAG_END_STREAM) != 0:
                        self.streams[k].remote_closed = True
                    if (
                        not self.bounded_recv
                        and not self.streams[k].remote_closed
                        and self.streams[k].recv_window < DEFAULT_WINDOW // 2
                    ):
                        var inc = DEFAULT_WINDOW - self.streams[k].recv_window
                        self.streams[k].recv_window += inc
                        self._send_window_update(sid, inc)
            # replenish windows eagerly
            if self.conn_recv_window < DEFAULT_WINDOW // 2:
                var inc = DEFAULT_WINDOW - self.conn_recv_window
                self._send_window_update(0, inc)
                self.conn_recv_window += inc
            if (
                sid == self.stream_id
                and not self.remote_closed
                and self.stream_recv_window < DEFAULT_WINDOW // 2
            ):
                var inc = DEFAULT_WINDOW - self.stream_recv_window
                self._send_window_update(sid, inc)
                self.stream_recv_window += inc
        elif ftype == FRAME_HEADERS or ftype == FRAME_CONTINUATION:
            var start = 0
            var end = len(payload)
            if ftype == FRAME_HEADERS:
                if (flags & FLAG_PADDED) != 0:
                    var pad = Int(payload[0])
                    start = 1
                    end = len(payload) - pad
                if (flags & FLAG_PRIORITY) != 0:
                    start += 5
                if end < start:
                    raise Error("h2: bad HEADERS")
                self.hb_stream = sid
                self.hb_buf = List[UInt8]()
                self.hb_end_stream = (flags & FLAG_END_STREAM) != 0
            else:
                if not self.hb_active or sid != self.hb_stream:
                    raise Error("h2: unexpected CONTINUATION")
            for i in range(start, end):
                self.hb_buf.append(payload[i])
            if (flags & FLAG_END_HEADERS) != 0:
                self.hb_active = False
                var hs = self.dec.decode(Span(self.hb_buf))
                if self.hb_stream == self.stream_id:
                    self._on_header_block(hs^, self.hb_end_stream)
                else:
                    var k = self._slot(self.hb_stream)
                    if k >= 0:
                        self.streams[k].on_headers(hs^, self.hb_end_stream)
            else:
                self.hb_active = True
        elif ftype == FRAME_PUSH_PROMISE:
            raise Error("h2: unexpected PUSH_PROMISE")
        # PRIORITY and unknown frame types are ignored.

    def _on_header_block(mut self, var hs: List[Header], end_stream: Bool):
        if not self.got_headers:
            # Skip 1xx informational responses.
            if (
                len(hs) > 0
                and hs[0].name == ":status"
                and hs[0].value.byte_length() == 3
            ):
                if hs[0].value.as_bytes()[0] == UInt8(ord("1")):
                    return
            self.resp_headers = hs^
            self.got_headers = True
        else:
            self.trailers = hs^
            self.got_trailers = True
        if end_stream:
            self.remote_closed = True

    # ------------------------------------------------------------------
    # streams
    # ------------------------------------------------------------------
    def open_stream(
        mut self, headers: List[Header], end_stream: Bool = False
    ) raises -> Int:
        """Send a HEADERS frame (splitting into CONTINUATION as needed)."""
        # Wait for the server's SETTINGS so its initial window and
        # MAX_FRAME_SIZE apply before anything is sent on the stream.
        while not self.got_settings:
            self.pump()
        if self.goaway_received:
            raise Error("h2: connection going away")
        var sid = self.next_stream_id
        self.next_stream_id += 2
        self.stream_id = sid
        self.resp_headers = List[Header]()
        self.trailers = List[Header]()
        self.got_headers = False
        self.got_trailers = False
        self.data_buf = List[UInt8]()
        self.remote_closed = False
        self.local_closed = end_stream
        self.reset_code = -1
        self.stream_send_window = self.peer_initial_window
        self.stream_recv_window = DEFAULT_WINDOW
        var block = self.enc.encode(headers)
        var maxf = self.peer_max_frame
        var off = 0
        var first = True
        while True:
            var n = min(maxf, len(block) - off)
            var last = off + n >= len(block)
            var chunk = List[UInt8](capacity=n)
            for i in range(n):
                chunk.append(block[off + i])
            var flags = FLAG_END_HEADERS if last else 0
            if first and end_stream:
                flags |= FLAG_END_STREAM
            var ft = FRAME_HEADERS if first else FRAME_CONTINUATION
            self._write(make_frame(ft, flags, sid, Span(chunk)))
            off += n
            first = False
            if last:
                break
        return sid

    def send_data(mut self, data: Span[UInt8, _], end_stream: Bool = False) raises:
        """Send DATA respecting both flow-control windows and MAX_FRAME_SIZE.

        Blocks (processing incoming frames) while the window is exhausted.
        """
        if self.local_closed:
            raise Error("h2: stream already closed for sending")
        var off = 0
        var n = len(data)
        while True:
            if self.reset_code >= 0:
                raise Error(
                    "h2: stream reset by peer (code " + String(self.reset_code) + ")"
                )
            var remaining = n - off
            if remaining == 0 and not end_stream:
                return
            var avail = min(
                min(self.conn_send_window, self.stream_send_window), self.peer_max_frame
            )
            if remaining > 0 and avail <= 0:
                self.pump()
                continue
            var chunk = min(avail, remaining) if remaining > 0 else 0
            var payload = List[UInt8](capacity=chunk)
            for i in range(chunk):
                payload.append(data[off + i])
            var last = off + chunk >= n
            var flags = FLAG_END_STREAM if (last and end_stream) else 0
            self._write(make_frame(FRAME_DATA, flags, self.stream_id, Span(payload)))
            self.conn_send_window -= chunk
            self.stream_send_window -= chunk
            off += chunk
            if last:
                if end_stream:
                    self.local_closed = True
                return

    def end_send(mut self) raises:
        """Half-close our side (empty DATA with END_STREAM)."""
        if not self.local_closed:
            self.send_data(Span(List[UInt8]()), True)

    def cancel_stream(mut self, code: Int = ERR_CANCEL):
        try:
            var p = List[UInt8]()
            _put32(p, code)
            self._write(make_frame(FRAME_RST_STREAM, 0, self.stream_id, Span(p)))
        except:
            pass
        self.local_closed = True
        self.remote_closed = True

    def wait_headers(mut self) raises:
        while not self.got_headers and not self.remote_closed:
            self.pump()

    # ------------------------------------------------------------------
    # multiplexed calls: any number of concurrent streams, single-threaded.
    # Whichever caller is waiting calls `pump()`, which dispatches frames
    # to every stream's buffers. A handle is an index into `streams`.
    # ------------------------------------------------------------------
    def _slot(self, sid: Int) -> Int:
        for k in range(len(self.streams)):
            if self.streams[k].used and self.streams[k].id == sid:
                return k
        return -1

    def active_calls(self) -> Int:
        """Multiplexed streams still open on the wire (count against the
        peer's MAX_CONCURRENT_STREAMS)."""
        var n = 0
        for k in range(len(self.streams)):
            if self.streams[k].used and not self.streams[k].wire_closed():
                n += 1
        return n

    def open_call(
        mut self, headers: List[Header], end_stream: Bool = False
    ) raises -> Int:
        """Open a stream and return its handle. Blocks (pumping frames) while
        the peer's MAX_CONCURRENT_STREAMS is reached."""
        while not self.got_settings:
            self.pump()
        while self.active_calls() >= self.peer_max_streams:
            self.pump()
        if self.goaway_received:
            raise Error("h2: connection going away")
        var slot = -1
        for k in range(len(self.streams)):
            if not self.streams[k].used:
                slot = k
                break
        if slot < 0:
            self.streams.append(H2Stream())
            slot = len(self.streams) - 1
        var sid = self.next_stream_id
        self.next_stream_id += 2
        self.streams[slot].reset(sid, self.peer_initial_window, end_stream)
        var block = self.enc.encode(headers)
        var maxf = self.peer_max_frame
        var off = 0
        var first = True
        while True:
            var n = min(maxf, len(block) - off)
            var last = off + n >= len(block)
            var chunk = List[UInt8](capacity=n)
            for i in range(n):
                chunk.append(block[off + i])
            var flags = FLAG_END_HEADERS if last else 0
            if first and end_stream:
                flags |= FLAG_END_STREAM
            var ft = FRAME_HEADERS if first else FRAME_CONTINUATION
            self._write(make_frame(ft, flags, sid, Span(chunk)))
            off += n
            first = False
            if last:
                break
        return slot

    def send_on(
        mut self, slot: Int, data: Span[UInt8, _], end_stream: Bool = False
    ) raises:
        """DATA on a multiplexed stream, honouring stream + connection windows."""
        if self.streams[slot].local_closed:
            if self.streams[slot].reset_code >= 0:
                raise Error(
                    "h2: stream reset by peer (code "
                    + String(self.streams[slot].reset_code)
                    + ")"
                )
            raise Error("h2: stream already closed for sending")
        var off = 0
        var n = len(data)
        var sid = self.streams[slot].id
        while True:
            if self.streams[slot].reset_code >= 0:
                raise Error(
                    "h2: stream reset by peer (code "
                    + String(self.streams[slot].reset_code)
                    + ")"
                )
            var remaining = n - off
            if remaining == 0 and not end_stream:
                return
            var avail = min(
                min(self.conn_send_window, self.streams[slot].send_window),
                self.peer_max_frame,
            )
            if remaining > 0 and avail <= 0:
                self.pump()
                continue
            var chunk = min(avail, remaining) if remaining > 0 else 0
            var payload = List[UInt8](capacity=chunk)
            for i in range(chunk):
                payload.append(data[off + i])
            var last = off + chunk >= n
            var flags = FLAG_END_STREAM if (last and end_stream) else 0
            self._write(make_frame(FRAME_DATA, flags, sid, Span(payload)))
            self.conn_send_window -= chunk
            self.streams[slot].send_window -= chunk
            off += chunk
            if last:
                if end_stream:
                    self.streams[slot].local_closed = True
                return

    def end_send_on(mut self, slot: Int) raises:
        if not self.streams[slot].local_closed:
            self.send_on(slot, Span(List[UInt8]()), True)

    def cancel_on(mut self, slot: Int, code: Int = ERR_CANCEL):
        """RST_STREAM on one multiplexed stream; others are unaffected."""
        if not self.streams[slot].wire_closed():
            try:
                var p = List[UInt8]()
                _put32(p, code)
                self._write(
                    make_frame(FRAME_RST_STREAM, 0, self.streams[slot].id, Span(p))
                )
            except:
                pass
        self.streams[slot].local_closed = True
        self.streams[slot].remote_closed = True

    def negotiated_alpn(self) -> String:
        """ALPN protocol selected by the peer ("" if none/plaintext)."""
        return self.conn.negotiated_alpn

    def take_on(mut self, slot: Int, mut out: List[UInt8]) raises -> Bool:
        """Next buffered chunk of a multiplexed stream (streaming reads).

        Pumps frames until data is available, the stream ends, or it is
        reset. Returns False only at end of stream (buffer drained and
        remote side closed); raises on reset. Drained bytes replenish the
        stream receive window, which is what bounds buffering when
        `bounded_recv` is set.
        """
        while True:
            if self.streams[slot].reset_code >= 0:
                raise Error(
                    "h2: stream reset by peer (code "
                    + String(self.streams[slot].reset_code)
                    + ")"
                )
            if len(self.streams[slot].data_buf) > 0:
                out = self.streams[slot].data_buf.copy()
                self.streams[slot].data_buf = List[UInt8]()
                if not self.streams[slot].remote_closed:
                    var inc = DEFAULT_WINDOW - self.streams[slot].recv_window
                    if inc > 0:
                        self.streams[slot].recv_window += inc
                        self._send_window_update(self.streams[slot].id, inc)
                return True
            if self.streams[slot].remote_closed:
                return False
            self.pump()

    def release_call(mut self, slot: Int, code: Int = ERR_CANCEL):
        """Free the slot of a finished call for reuse. A stream still open on
        the wire is reset first."""
        if not self.streams[slot].used:
            return
        if not self.streams[slot].wire_closed():
            self.cancel_on(slot, code)
        self.streams[slot].used = False
        self.streams[slot].data_buf = List[UInt8]()

    def ping(mut self) raises:
        var p = List[UInt8](length=8, fill=0)
        self._write(make_frame(FRAME_PING, 0, 0, Span(p)))

    def close(mut self):
        if not self.closed:
            self.closed = True
            self.conn.close()


def header_value(hs: List[Header], name: String) -> String:
    for i in range(len(hs)):
        if hs[i].name == name:
            return hs[i].value
    return String("")
