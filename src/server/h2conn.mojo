"""HTTP/2 server connection engine (SRV-200..): preface, SETTINGS, HPACK,
CONTINUATION, per-stream and connection flow control in both directions,
RST_STREAM, PING, GOAWAY. Protocol-only: it turns frames into `H2Event`s and
queued output; the gRPC layer (`grpc.mojo`) decides what to answer.
"""

from mojo_otel.h2.client import (
    FLAG_ACK,
    FLAG_END_HEADERS,
    FLAG_END_STREAM,
    FLAG_PADDED,
    FLAG_PRIORITY,
    FRAME_CONTINUATION,
    FRAME_DATA,
    FRAME_GOAWAY,
    FRAME_HEADERS,
    FRAME_PING,
    FRAME_PRIORITY,
    FRAME_PUSH_PROMISE,
    FRAME_RST_STREAM,
    FRAME_SETTINGS,
    FRAME_WINDOW_UPDATE,
    SETTINGS_HEADER_TABLE_SIZE,
    SETTINGS_INITIAL_WINDOW_SIZE,
    SETTINGS_MAX_CONCURRENT_STREAMS,
    SETTINGS_MAX_FRAME_SIZE,
    _put24,
    _put32,
)
from mojo_otel.h2.hpack import Header, HpackDecoder, HpackEncoder
from mojo_otel.server.conn import ConnIO, drop_prefix
from mojo_otel.server.sock import append_bytes, now_ms

comptime EV_HEADERS = 1  # request headers decoded (stream.req_headers)
comptime EV_DATA = 2  # bytes appended to stream.in_buf
comptime EV_END = 3  # client half-closed
comptime EV_RESET = 4  # client reset the stream

comptime H2_NO_ERROR = 0
comptime H2_PROTOCOL_ERROR = 1
comptime H2_INTERNAL_ERROR = 2
comptime H2_FLOW_CONTROL_ERROR = 3
comptime H2_STREAM_CLOSED = 5
comptime H2_FRAME_SIZE_ERROR = 6
comptime H2_REFUSED_STREAM = 7
comptime H2_CANCEL = 8
comptime H2_COMPRESSION_ERROR = 9
comptime H2_ENHANCE_YOUR_CALM = 11
comptime _MAX_RST_PER_SEC = 400
comptime _MAX_CTL_PER_SEC = 2000

comptime _SETTINGS_MAX_HEADER_LIST_SIZE = 6
comptime _PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"


struct H2Config(Copyable, Movable):
    var max_conns: Int
    var max_concurrent_streams: Int
    var initial_window: Int  # per-stream and connection receive window
    var max_header_bytes: Int
    var max_wbuf: Int
    var idle_timeout_ms: Int
    var handshake_timeout_ms: Int

    def __init__(out self):
        self.max_conns = 1024
        self.max_concurrent_streams = 100
        self.initial_window = 1048576
        self.max_header_bytes = 65536
        self.max_wbuf = 262144
        self.idle_timeout_ms = 120000
        self.handshake_timeout_ms = 10000


struct H2Event(Copyable, Movable):
    var kind: Int
    var sid: Int

    def __init__(out self, kind: Int, sid: Int):
        self.kind = kind
        self.sid = sid


struct SrvStream(Movable):
    var id: Int
    var req_headers: List[Header]
    var in_buf: List[UInt8]
    var in_pos: Int
    var remote_closed: Bool
    var local_closed: Bool
    var send_window: Int
    var recv_window: Int
    var out: List[UInt8]
    var out_pos: Int
    var has_trailers: Bool
    var trailers: List[Header]
    var trailers_sent: Bool
    var headers_sent: Bool
    # gRPC layer state
    var path: String
    var call_id: Int
    var deadline_ms: Int  # absolute, 0 = none
    var done: Bool  # status sent / no longer served
    var req_enc: String  # grpc-encoding of requests: "", gzip, zstd, zstdarrowN
    var reply_enc: String  # codec used for replies ("" = identity)

    def __init__(out self, id: Int, send_window: Int, recv_window: Int):
        self.id = id
        self.req_headers = List[Header]()
        self.in_buf = List[UInt8]()
        self.in_pos = 0
        self.remote_closed = False
        self.local_closed = False
        self.send_window = send_window
        self.recv_window = recv_window
        self.out = List[UInt8]()
        self.out_pos = 0
        self.has_trailers = False
        self.trailers = List[Header]()
        self.trailers_sent = False
        self.headers_sent = False
        self.path = String("")
        self.call_id = 0
        self.deadline_ms = 0
        self.done = False
        self.req_enc = String("")
        self.reply_enc = String("")

    def header(self, name: String) -> String:
        for i in range(len(self.req_headers)):
            if self.req_headers[i].name == name:
                return self.req_headers[i].value
        return String("")


def _get32(b: List[UInt8], off: Int) -> Int:
    return (
        (Int(b[off]) << 24)
        | (Int(b[off + 1]) << 16)
        | (Int(b[off + 2]) << 8)
        | Int(b[off + 3])
    )


struct H2Conn(Movable):
    var io: ConnIO
    var cfg: H2Config
    var serial: Int
    var got_preface: Bool
    var streams: List[SrvStream]
    var dec: HpackDecoder
    var enc: HpackEncoder
    var conn_send_window: Int
    var conn_recv_window: Int
    var peer_initial_window: Int
    var peer_max_frame: Int
    var last_peer_stream: Int
    var hdr_block: List[UInt8]
    var hdr_sid: Int
    var hdr_end_stream: Bool
    var in_continuation: Bool
    var events: List[H2Event]
    var failed: Bool
    var goaway_sent: Bool
    var settings_acked: Bool
    var last_activity: Int
    var ctl_t0: Int  # SEC-020: start of the current 1 s flood-accounting window
    var ctl_n: Int  # control frames (PING/SETTINGS/WINDOW_UPDATE/PRIORITY/empty DATA)
    var rst_n: Int  # RST_STREAM frames and refused streams in the window

    def __init__(out self, var io: ConnIO, cfg: H2Config, serial: Int):
        self.io = io^
        self.cfg = cfg.copy()
        self.serial = serial
        self.got_preface = False
        self.streams = List[SrvStream]()
        self.dec = HpackDecoder(4096)
        self.dec.max_list = cfg.max_header_bytes
        self.enc = HpackEncoder(4096, True)
        self.conn_send_window = 65535
        self.conn_recv_window = cfg.initial_window
        self.peer_initial_window = 65535
        self.peer_max_frame = 16384
        self.last_peer_stream = 0
        self.hdr_block = List[UInt8]()
        self.hdr_sid = 0
        self.hdr_end_stream = False
        self.in_continuation = False
        self.events = List[H2Event]()
        self.failed = False
        self.goaway_sent = False
        self.settings_acked = False
        self.last_activity = now_ms()
        self.ctl_t0 = self.last_activity
        self.ctl_n = 0
        self.rst_n = 0
        # our SETTINGS, then widen the connection receive window
        var p = List[UInt8]()
        self._setting(p, SETTINGS_MAX_CONCURRENT_STREAMS, cfg.max_concurrent_streams)
        self._setting(p, SETTINGS_INITIAL_WINDOW_SIZE, cfg.initial_window)
        self._setting(p, _SETTINGS_MAX_HEADER_LIST_SIZE, cfg.max_header_bytes)
        self._frame(FRAME_SETTINGS, 0, 0, Span(p))
        if cfg.initial_window > 65535:
            self._window_update(0, cfg.initial_window - 65535)

    # ---- frame output --------------------------------------------------

    def _setting(self, mut p: List[UInt8], id: Int, v: Int):
        p.append(UInt8((id >> 8) & 0xFF))
        p.append(UInt8(id & 0xFF))
        _put32(p, v)

    def _frame(mut self, ftype: Int, flags: Int, sid: Int, payload: Span[UInt8, _]):
        var h = List[UInt8](capacity=9)
        _put24(h, len(payload))
        h.append(UInt8(ftype))
        h.append(UInt8(flags))
        _put32(h, sid & 0x7FFFFFFF)
        append_bytes(self.io.wbuf, Span(h))
        append_bytes(self.io.wbuf, payload)

    def _window_update(mut self, sid: Int, inc: Int):
        var p = List[UInt8](capacity=4)
        _put32(p, inc)
        self._frame(FRAME_WINDOW_UPDATE, 0, sid, Span(p))

    def send_rst(mut self, sid: Int, code: Int):
        var p = List[UInt8](capacity=4)
        _put32(p, code)
        self._frame(FRAME_RST_STREAM, 0, sid, Span(p))

    def send_goaway(mut self, code: Int):
        if self.goaway_sent:
            return
        self.goaway_sent = True
        var p = List[UInt8](capacity=8)
        _put32(p, self.last_peer_stream)
        _put32(p, code)
        self._frame(FRAME_GOAWAY, 0, 0, Span(p))

    def conn_error(mut self, code: Int):
        self.send_goaway(code)
        self.failed = True
        self.io.close_after_flush = True

    def send_headers(mut self, sid: Int, headers: List[Header], end_stream: Bool):
        var block = self.enc.encode(headers)
        var n = len(block)
        var off = 0
        var first = True
        while first or off < n:
            var k = min(n - off, self.peer_max_frame)
            var last = off + k >= n
            var flags = 0
            if last:
                flags |= FLAG_END_HEADERS
            if first and end_stream:
                flags |= FLAG_END_STREAM
            self._frame(
                FRAME_HEADERS if first else FRAME_CONTINUATION,
                flags,
                sid,
                Span(block)[off : off + k],
            )
            first = False
            off += k
        var si = self.find(sid)
        if si >= 0:
            self.streams[si].headers_sent = True
            if end_stream:
                self.streams[si].local_closed = True

    def queue_data(mut self, sid: Int, data: Span[UInt8, _]):
        var si = self.find(sid)
        if si >= 0 and not self.streams[si].local_closed:
            append_bytes(self.streams[si].out, data)

    def queue_trailers(mut self, sid: Int, var headers: List[Header]):
        var si = self.find(sid)
        if si >= 0:
            self.streams[si].trailers = headers^
            self.streams[si].has_trailers = True

    def find(self, sid: Int) -> Int:
        for i in range(len(self.streams)):
            if self.streams[i].id == sid:
                return i
        return -1

    def open_streams(self) -> Int:
        var n = 0
        for i in range(len(self.streams)):
            if not self.streams[i].local_closed or not self.streams[i].remote_closed:
                n += 1
        return n

    def flush(mut self):
        """Move queued stream data/trailers into the write buffer within the
        flow-control windows and the write-buffer budget."""
        var progress = True
        while progress:
            progress = False
            for i in range(len(self.streams)):
                if self.io.pending_write() > self.cfg.max_wbuf:
                    return
                if self.streams[i].local_closed:
                    continue
                var avail = len(self.streams[i].out) - self.streams[i].out_pos
                if avail > 0:
                    var k = min(
                        avail, min(self.streams[i].send_window, self.conn_send_window)
                    )
                    k = min(k, self.peer_max_frame)
                    if k > 0:
                        var h = List[UInt8](capacity=9)
                        _put24(h, k)
                        h.append(UInt8(FRAME_DATA))
                        h.append(0)
                        _put32(h, self.streams[i].id)
                        append_bytes(self.io.wbuf, Span(h))
                        var p = self.streams[i].out_pos
                        append_bytes(self.io.wbuf, Span(self.streams[i].out)[p : p + k])
                        self.streams[i].out_pos += k
                        self.streams[i].send_window -= k
                        self.conn_send_window -= k
                        progress = True
                        if self.streams[i].out_pos >= len(self.streams[i].out):
                            self.streams[i].out = List[UInt8]()
                            self.streams[i].out_pos = 0
                    continue
                if self.streams[i].has_trailers and not self.streams[i].trailers_sent:
                    self.streams[i].trailers_sent = True
                    var t = self.streams[i].trailers.copy()
                    var sid = self.streams[i].id
                    self.send_headers(sid, t, True)
                    if not self.streams[i].remote_closed:
                        # tell the client to stop sending (stream is done)
                        self.send_rst(sid, H2_NO_ERROR)
                        self.streams[i].remote_closed = True
                    progress = True

    def sweep(mut self):
        """Drop streams that are finished on both sides."""
        var i = 0
        while i < len(self.streams):
            if self.streams[i].local_closed and self.streams[i].remote_closed:
                _ = self.streams.pop(i)
            else:
                i += 1

    # ---- frame input ---------------------------------------------------

    def feed(mut self):
        """Parse every complete frame in the read buffer."""
        if self.failed:
            self.io.consume(self.io.unread())
            return
        if not self.got_preface:
            var pre = _PREFACE.as_bytes()
            var have = min(self.io.unread(), len(pre))
            for k in range(have):
                if self.io.rbuf[self.io.rpos + k] != pre[k]:
                    self.failed = True
                    self.io.dead = True
                    return
            if have < len(pre):
                return
            self.io.consume(len(pre))
            self.got_preface = True
        while not self.failed:
            if self.io.unread() < 9:
                return
            var base = self.io.rpos
            var length = (
                (Int(self.io.rbuf[base]) << 16)
                | (Int(self.io.rbuf[base + 1]) << 8)
                | Int(self.io.rbuf[base + 2])
            )
            var ftype = Int(self.io.rbuf[base + 3])
            var flags = Int(self.io.rbuf[base + 4])
            var sid = _get32(self.io.rbuf, base + 5) & 0x7FFFFFFF
            if length > 16384:
                self.conn_error(H2_FRAME_SIZE_ERROR)
                return
            if self.io.unread() < 9 + length:
                return
            self._handle(ftype, flags, sid, base + 9, length)
            self.io.consume(9 + length)
            self.last_activity = now_ms()

    def _stream_error(mut self, sid: Int, code: Int):
        self.send_rst(sid, code)
        var si = self.find(sid)
        if si >= 0:
            self.streams[si].local_closed = True
            self.streams[si].remote_closed = True
            self.events.append(H2Event(EV_RESET, sid))

    def _flood(mut self, ftype: Int, flags: Int, length: Int) -> Bool:
        """SEC-020: Rapid Reset / PING / SETTINGS / empty-DATA flood guard. Each of
        these frames is cheap to send and costs us work or an output frame; past
        the per-second budget the connection gets GOAWAY(ENHANCE_YOUR_CALM)."""
        var now = now_ms()
        if now - self.ctl_t0 >= 1000:
            self.ctl_t0 = now
            self.ctl_n = 0
            self.rst_n = 0
        var over = False
        if ftype == FRAME_RST_STREAM:
            self.rst_n += 1
            over = self.rst_n > _MAX_RST_PER_SEC
        elif (
            ftype == FRAME_PING
            or ftype == FRAME_SETTINGS
            or ftype == FRAME_WINDOW_UPDATE
            or ftype == 2
            or (ftype == FRAME_DATA and length == 0 and (flags & FLAG_END_STREAM) == 0)
        ):
            self.ctl_n += 1
            over = self.ctl_n > _MAX_CTL_PER_SEC
        if self.io.pending_write() > self.cfg.max_wbuf * 4:
            over = True  # peer is not reading our replies
        if over:
            self.conn_error(H2_ENHANCE_YOUR_CALM)
        return over

    def _handle(mut self, ftype: Int, flags: Int, sid: Int, p: Int, length: Int):
        if self._flood(ftype, flags, length):
            return
        if self.in_continuation and (
            ftype != FRAME_CONTINUATION or sid != self.hdr_sid
        ):
            self.conn_error(H2_PROTOCOL_ERROR)
            return
        if ftype == FRAME_SETTINGS:
            if sid != 0:
                self.conn_error(H2_PROTOCOL_ERROR)
                return
            if (flags & FLAG_ACK) != 0:
                self.settings_acked = True
                return
            if length % 6 != 0:
                self.conn_error(H2_FRAME_SIZE_ERROR)
                return
            var j = 0
            while j < length:
                var id = (Int(self.io.rbuf[p + j]) << 8) | Int(self.io.rbuf[p + j + 1])
                var v = _get32(self.io.rbuf, p + j + 2)
                j += 6
                if id == SETTINGS_HEADER_TABLE_SIZE:
                    if v < 4096:
                        self.enc.set_max_table_size(v)
                elif id == SETTINGS_INITIAL_WINDOW_SIZE:
                    if v > 2147483647:
                        self.conn_error(H2_FLOW_CONTROL_ERROR)
                        return
                    var delta = v - self.peer_initial_window
                    self.peer_initial_window = v
                    for si in range(len(self.streams)):
                        self.streams[si].send_window += delta
                        if self.streams[si].send_window > 2147483647:
                            self.conn_error(H2_FLOW_CONTROL_ERROR)
                            return
                elif id == SETTINGS_MAX_FRAME_SIZE:
                    if v < 16384 or v > 16777215:
                        self.conn_error(H2_PROTOCOL_ERROR)
                        return
                    self.peer_max_frame = min(v, 16384 * 4)
            self._frame(FRAME_SETTINGS, FLAG_ACK, 0, Span(List[UInt8]()))
        elif ftype == FRAME_HEADERS:
            if sid == 0 or (sid & 1) == 0:
                self.conn_error(H2_PROTOCOL_ERROR)
                return
            var start = p
            var end = p + length
            var pad = 0
            if (flags & FLAG_PADDED) != 0:
                if length < 1:
                    self.conn_error(H2_FRAME_SIZE_ERROR)
                    return
                pad = Int(self.io.rbuf[start])
                start += 1
            if (flags & FLAG_PRIORITY) != 0:
                start += 5
            end -= pad
            if end < start:
                self.conn_error(H2_PROTOCOL_ERROR)
                return
            self.hdr_block = List[UInt8]()
            append_bytes(self.hdr_block, Span(self.io.rbuf)[start:end])
            self.hdr_sid = sid
            self.hdr_end_stream = (flags & FLAG_END_STREAM) != 0
            if (flags & FLAG_END_HEADERS) != 0:
                self._header_block_done()
            else:
                self.in_continuation = True
        elif ftype == FRAME_CONTINUATION:
            if not self.in_continuation or sid != self.hdr_sid:
                self.conn_error(H2_PROTOCOL_ERROR)
                return
            if len(self.hdr_block) + length > self.cfg.max_header_bytes:
                self.conn_error(H2_ENHANCE_YOUR_CALM)
                return
            append_bytes(self.hdr_block, Span(self.io.rbuf)[p : p + length])
            if (flags & FLAG_END_HEADERS) != 0:
                self.in_continuation = False
                self._header_block_done()
        elif ftype == FRAME_DATA:
            if sid == 0:
                self.conn_error(H2_PROTOCOL_ERROR)
                return
            var start = p
            var end = p + length
            if (flags & FLAG_PADDED) != 0:
                if length < 1:
                    self.conn_error(H2_FRAME_SIZE_ERROR)
                    return
                var pad = Int(self.io.rbuf[start])
                start += 1
                end -= pad
                if end < start:
                    self.conn_error(H2_PROTOCOL_ERROR)
                    return
            self.conn_recv_window -= length
            if self.conn_recv_window < 0:
                self.conn_error(H2_FLOW_CONTROL_ERROR)
                return
            if self.conn_recv_window < self.cfg.initial_window // 2:
                self._window_update(0, self.cfg.initial_window - self.conn_recv_window)
                self.conn_recv_window = self.cfg.initial_window
            var si = self.find(sid)
            if si < 0:
                return  # closed/unknown stream: connection accounting only
            if self.streams[si].remote_closed:
                self._stream_error(sid, H2_STREAM_CLOSED)
                return
            self.streams[si].recv_window -= length
            if self.streams[si].recv_window < 0:
                self._stream_error(sid, H2_FLOW_CONTROL_ERROR)
                return
            if end > start and not self.streams[si].done:
                append_bytes(self.streams[si].in_buf, Span(self.io.rbuf)[start:end])
                self.events.append(H2Event(EV_DATA, sid))
            if (flags & FLAG_END_STREAM) != 0:
                self.streams[si].remote_closed = True
                self.events.append(H2Event(EV_END, sid))
            elif self.streams[si].recv_window < self.cfg.initial_window // 2:
                self._window_update(
                    sid, self.cfg.initial_window - self.streams[si].recv_window
                )
                self.streams[si].recv_window = self.cfg.initial_window
        elif ftype == FRAME_WINDOW_UPDATE:
            if length != 4:
                self.conn_error(H2_FRAME_SIZE_ERROR)
                return
            var inc = _get32(self.io.rbuf, p) & 0x7FFFFFFF
            if sid == 0:
                if inc == 0:
                    self.conn_error(H2_PROTOCOL_ERROR)
                    return
                self.conn_send_window += inc
                if self.conn_send_window > 2147483647:
                    self.conn_error(H2_FLOW_CONTROL_ERROR)
            else:
                var si = self.find(sid)
                if inc == 0:
                    self._stream_error(sid, H2_PROTOCOL_ERROR)
                elif si >= 0:
                    self.streams[si].send_window += inc
                    if self.streams[si].send_window > 2147483647:
                        self._stream_error(sid, H2_FLOW_CONTROL_ERROR)
        elif ftype == FRAME_PING:
            if length != 8 or sid != 0:
                self.conn_error(H2_FRAME_SIZE_ERROR)
                return
            if (flags & FLAG_ACK) == 0:
                var pl = List[UInt8](capacity=8)
                append_bytes(pl, Span(self.io.rbuf)[p : p + 8])
                self._frame(FRAME_PING, FLAG_ACK, 0, Span(pl))
        elif ftype == FRAME_RST_STREAM:
            if length != 4 or sid == 0:
                self.conn_error(H2_FRAME_SIZE_ERROR)
                return
            var si = self.find(sid)
            if si >= 0:
                self.streams[si].local_closed = True
                self.streams[si].remote_closed = True
                self.events.append(H2Event(EV_RESET, sid))
        elif ftype == FRAME_GOAWAY:
            self.io.close_after_flush = self.open_streams() == 0
        elif ftype == FRAME_PUSH_PROMISE:
            self.conn_error(H2_PROTOCOL_ERROR)
        # PRIORITY and unknown frame types are ignored

    def _header_block_done(mut self):
        var sid = self.hdr_sid
        var hs: List[Header]
        try:
            hs = self.dec.decode(Span(self.hdr_block))
        except:
            self.conn_error(H2_COMPRESSION_ERROR)
            return
        self.hdr_block = List[UInt8]()
        var si = self.find(sid)
        if si >= 0:
            # trailers from the client
            if self.hdr_end_stream:
                self.streams[si].remote_closed = True
                self.events.append(H2Event(EV_END, sid))
            else:
                self._stream_error(sid, H2_PROTOCOL_ERROR)
            return
        if sid <= self.last_peer_stream:
            self.conn_error(H2_PROTOCOL_ERROR)
            return
        self.last_peer_stream = sid
        if self.open_streams() >= self.cfg.max_concurrent_streams or self.goaway_sent:
            self.send_rst(sid, H2_REFUSED_STREAM)
            self.rst_n += 1  # SEC-020: refused-stream floods count as resets
            if self.rst_n > _MAX_RST_PER_SEC:
                self.conn_error(H2_ENHANCE_YOUR_CALM)
            return
        var s = SrvStream(sid, self.peer_initial_window, self.cfg.initial_window)
        s.req_headers = hs^
        s.remote_closed = self.hdr_end_stream
        self.streams.append(s^)
        self.events.append(H2Event(EV_HEADERS, sid))
        if self.hdr_end_stream:
            self.events.append(H2Event(EV_END, sid))
