"""gRPC client over `mojo_otel.h2` (gRPC over HTTP/2 protocol spec).

One call at a time on a channel: 5-byte length-prefixed messages, request
headers (`te: trailers`, `content-type: application/grpc`, `grpc-timeout`),
trailers carrying `grpc-status` / `grpc-message`, bidirectional streaming
and per-call deadlines. Message compression: opt-in `compression="gzip"` on
`GrpcChannel` / `start_call` sends gzip messages (flag byte 1,
`grpc-encoding: gzip`); gzip responses are always decoded transparently
(`grpc-accept-encoding: gzip,zstd,zstdarrow1..10,identity`), bounded by
`max_recv_size`. `compression="zstd"` or `"zstdarrowN"` (N 1..10, the Go
otelarrow names, also the level) sends one zstd frame per message.

Error model: gRPC statuses (including non-OK and DEADLINE_EXCEEDED) are
reported through `status_code` / `status_message` after `recv_message`
returns False; transport failures (connection closed, protocol errors) raise.
"""

from std.ffi import external_call
from std.time import monotonic

from mojo_otel.h2.client import H2Client, header_value, DEADLINE_PREFIX, ERR_CANCEL
from mojo_otel.h2.hpack import Header
from mojo_otel.zlib import gzip_compress, gzip_decompress
from mojo_otel.zstd import (
    zstd_compress,
    zstd_decompress_capped,
    is_zstd_encoding,
    zstd_level_for_encoding,
)

comptime ACCEPT_ENCODING = "gzip,zstd,zstdarrow1,zstdarrow2,zstdarrow3,zstdarrow4,zstdarrow5,zstdarrow6,zstdarrow7,zstdarrow8,zstdarrow9,zstdarrow10,identity"


def _check_compression(comp: String) raises:
    if comp != "" and comp != "gzip" and not is_zstd_encoding(comp):
        raise Error("grpc: unsupported compression " + comp)


def _pack(comp: String, msg: Span[UInt8, _]) raises -> List[UInt8]:
    if comp == "gzip":
        return gzip_compress(msg)
    return zstd_compress(msg, zstd_level_for_encoding(comp))


def _unpack(enc: String, raw: List[UInt8], max_out: Int) raises -> List[UInt8]:
    if enc == "gzip":
        return gzip_decompress(Span(raw), max_out)
    if is_zstd_encoding(enc):
        return zstd_decompress_capped(Span(raw), max_out)
    raise Error("grpc: unsupported grpc-encoding '" + enc + "'")


comptime GRPC_OK = 0
comptime GRPC_CANCELLED = 1
comptime GRPC_UNKNOWN = 2
comptime GRPC_INVALID_ARGUMENT = 3
comptime GRPC_DEADLINE_EXCEEDED = 4
comptime GRPC_NOT_FOUND = 5
comptime GRPC_PERMISSION_DENIED = 7
comptime GRPC_RESOURCE_EXHAUSTED = 8
comptime GRPC_UNIMPLEMENTED = 12
comptime GRPC_INTERNAL = 13
comptime GRPC_UNAVAILABLE = 14
comptime GRPC_UNAUTHENTICATED = 16


def _parse_int(s: String) -> Int:
    var v = 0
    var any = False
    for b in s.as_bytes():
        if b >= 48 and b <= 57:
            v = v * 10 + Int(b) - 48
            any = True
        else:
            return -1
    return v if any else -1


def _hexv(b: UInt8) -> Int:
    if b >= 48 and b <= 57:
        return Int(b) - 48
    if b >= 65 and b <= 70:
        return Int(b) - 55
    if b >= 97 and b <= 102:
        return Int(b) - 87
    return -1


def percent_decode(s: String) -> String:
    """Decode grpc-message percent-encoding."""
    var b = s.as_bytes()
    var o = List[UInt8]()
    var i = 0
    while i < len(b):
        if (
            b[i] == 37
            and i + 2 < len(b) + 0
            and _hexv(b[i + 1]) >= 0
            and _hexv(b[i + 2]) >= 0
        ):
            o.append(UInt8(_hexv(b[i + 1]) * 16 + _hexv(b[i + 2])))
            i += 3
        else:
            o.append(b[i])
            i += 1
    return String(unsafe_from_utf8=Span(o))


def _http_to_grpc(code: Int) -> Int:
    if code == 400:
        return GRPC_INTERNAL
    if code == 401:
        return GRPC_UNAUTHENTICATED
    if code == 403:
        return GRPC_PERMISSION_DENIED
    if code == 404:
        return GRPC_UNIMPLEMENTED
    if code == 429 or code == 502 or code == 503 or code == 504:
        return GRPC_UNAVAILABLE
    return GRPC_UNKNOWN


struct GrpcCall(Movable):
    """Handle of one multiplexed call (`GrpcChannel.open_call`). Any number of
    calls may be open on one channel; drive each with the channel's `call_*`
    methods. Single-threaded: whichever call waits pumps frames for all."""

    var slot: Int
    var inbuf: List[UInt8]
    var inpos: Int
    var finished: Bool
    var released: Bool
    var status_code: Int  # -1 until finished
    var status_message: String
    var deadline_ns: Int
    var compression: String
    var resp_encoding: String
    var resp_headers: List[Header]
    var trailers: List[Header]
    # REFUSED_STREAM retry: request headers + bytes sent so far, kept only
    # until the first response headers arrive (the server then processed it)
    var replay_on: Bool
    var replay_end: Bool
    var replay: List[UInt8]
    var req_headers: List[Header]
    var retries: Int

    def __init__(
        out self,
        slot: Int,
        deadline_ns: Int,
        compression: String,
        var req_headers: List[Header],
    ):
        self.replay_on = True
        self.replay_end = False
        self.replay = List[UInt8]()
        self.req_headers = req_headers^
        self.retries = 0
        self.slot = slot
        self.inbuf = List[UInt8]()
        self.inpos = 0
        self.finished = False
        self.released = False
        self.status_code = -1
        self.status_message = String("")
        self.deadline_ns = deadline_ns
        self.compression = compression
        self.resp_encoding = String("")
        self.resp_headers = List[Header]()
        self.trailers = List[Header]()


struct GrpcChannel(Movable):
    var h2: H2Client
    var authority: String
    var scheme: String
    var inbuf: List[UInt8]
    var inpos: Int
    var in_call: Bool
    var finished: Bool
    var status_code: Int  # -1 until the call has finished
    var status_message: String
    var deadline_ns: Int
    var compression: String  # "" (identity), "gzip", "zstd" or "zstdarrow1".."zstdarrow10"
    var max_recv_size: Int  # decompressed message size limit

    def __init__(
        out self,
        host: String,
        port: Int,
        use_tls: Bool = False,
        verify: Bool = True,
        ca_file: String = "",
        authority: String = "",
        timeout_secs: Int = 30,
        compression: String = "",
        max_recv_size: Int = 268435456,
    ) raises:
        _check_compression(compression)
        self.compression = compression
        self.max_recv_size = max_recv_size
        self.h2 = H2Client(host, port, use_tls, verify, ca_file, timeout_secs)
        self.authority = (
            authority if authority.byte_length() > 0 else host + ":" + String(port)
        )
        self.scheme = String("https") if use_tls else String("http")
        self.inbuf = List[UInt8]()
        self.inpos = 0
        self.in_call = False
        self.finished = False
        self.status_code = -1
        self.status_message = String("")
        self.deadline_ns = 0

    def start_call(
        mut self,
        path: String,
        deadline_ms: Int = 0,
        metadata: List[Header] = List[Header](),
        compression: String = "",
    ) raises:
        """Open a stream for `path` (e.g. "/pkg.Service/Method").
        `compression="gzip"` overrides the channel default for this call."""
        if compression != "":
            _check_compression(compression)
            self.compression = compression
        var hs = List[Header]()
        hs.append(Header(":method", "POST"))
        hs.append(Header(":scheme", self.scheme))
        hs.append(Header(":path", path))
        hs.append(Header(":authority", self.authority))
        hs.append(Header("content-type", "application/grpc"))
        hs.append(Header("te", "trailers"))
        hs.append(Header("user-agent", "mojo-otel-grpc/0.1"))
        if self.compression != "":
            hs.append(Header("grpc-encoding", self.compression))
        hs.append(Header("grpc-accept-encoding", ACCEPT_ENCODING))
        if deadline_ms > 0:
            if deadline_ms > 99999999:
                hs.append(Header("grpc-timeout", String(deadline_ms // 1000) + "S"))
            else:
                hs.append(Header("grpc-timeout", String(deadline_ms) + "m"))
            self.deadline_ns = Int(monotonic()) + deadline_ms * 1000000
        else:
            self.deadline_ns = 0
        for i in range(len(metadata)):
            hs.append(Header(metadata[i].name, metadata[i].value))
        self.inbuf = List[UInt8]()
        self.inpos = 0
        self.finished = False
        self.status_code = -1
        self.status_message = String("")
        self.h2.deadline_ns = self.deadline_ns
        _ = self.h2.open_stream(hs)
        self.in_call = True

    def send_message(mut self, msg: Span[UInt8, _], end: Bool = False) raises:
        """Send one length-prefixed message; `end` also half-closes."""
        if not self.in_call or self.finished:
            raise Error("grpc: no active call")
        var compress = self.compression != ""
        var packed = _pack(self.compression, msg) if compress else List[UInt8]()
        var body = Span(packed) if compress else msg
        var n = len(body)
        var framed = List[UInt8](capacity=n + 5)
        framed.append(UInt8(1 if compress else 0))
        framed.append(UInt8((n >> 24) & 0xFF))
        framed.append(UInt8((n >> 16) & 0xFF))
        framed.append(UInt8((n >> 8) & 0xFF))
        framed.append(UInt8(n & 0xFF))
        for i in range(n):
            framed.append(body[i])
        try:
            self.h2.send_data(Span(framed), end)
        except e:
            if String(e) == "h2: deadline exceeded":
                self._deadline()
                raise Error("grpc: DEADLINE_EXCEEDED")
            raise e^

    def close_send(mut self) raises:
        """Half-close the request side."""
        if not self.in_call or self.finished:
            return
        self.h2.end_send()

    def _deadline(mut self):
        self.h2.cancel_stream()
        self._finish_with(GRPC_DEADLINE_EXCEEDED, "deadline exceeded")

    def _finish_with(mut self, code: Int, msg: String):
        self.finished = True
        self.in_call = False
        self.status_code = code
        self.status_message = msg

    def _finalize(mut self):
        """Derive the call status once the stream has ended."""
        var hs = (
            self.h2.trailers.copy() if self.h2.got_trailers else self.h2.resp_headers.copy()
        )
        var gs = header_value(hs, "grpc-status")
        if gs.byte_length() > 0:
            var code = _parse_int(gs)
            if code < 0:
                self._finish_with(GRPC_INTERNAL, "invalid grpc-status: " + gs)
                return
            self._finish_with(code, percent_decode(header_value(hs, "grpc-message")))
            return
        if self.h2.reset_code >= 0 and not self.h2.got_headers:
            var rc = self.h2.reset_code
            self._finish_with(
                GRPC_CANCELLED if rc == 8 else GRPC_UNAVAILABLE,
                "stream reset by peer (h2 error " + String(rc) + ")",
            )
            return
        var http = _parse_int(header_value(self.h2.resp_headers, ":status"))
        if http >= 0 and http != 200:
            self._finish_with(_http_to_grpc(http), "http status " + String(http))
            return
        if self.h2.reset_code >= 0:
            self._finish_with(
                GRPC_UNAVAILABLE,
                "stream reset by peer (h2 error " + String(self.h2.reset_code) + ")",
            )
            return
        self._finish_with(GRPC_INTERNAL, "missing grpc-status in response")

    def _take_message(mut self, mut out: List[UInt8]) raises -> Bool:
        var avail = len(self.inbuf) - self.inpos
        if avail < 5:
            return False
        var p = self.inpos
        var flag = Int(self.inbuf[p])
        var n = (
            (Int(self.inbuf[p + 1]) << 24)
            | (Int(self.inbuf[p + 2]) << 16)
            | (Int(self.inbuf[p + 3]) << 8)
            | Int(self.inbuf[p + 4])
        )
        if avail < 5 + n:
            return False
        if flag > 1:
            raise Error("grpc: invalid message compressed-flag")
        if flag == 1:
            var enc = header_value(self.h2.resp_headers, "grpc-encoding")
            var raw = List[UInt8](capacity=n)
            for i in range(n):
                raw.append(self.inbuf[p + 5 + i])
            out = _unpack(enc, raw, self.max_recv_size)
        else:
            out = List[UInt8](capacity=n)
            for i in range(n):
                out.append(self.inbuf[p + 5 + i])
        self.inpos += 5 + n
        if self.inpos > 65536 and self.inpos * 2 > len(self.inbuf):
            var nb = List[UInt8]()
            for i in range(self.inpos, len(self.inbuf)):
                nb.append(self.inbuf[i])
            self.inbuf = nb^
            self.inpos = 0
        return True

    def recv_message(mut self, mut out: List[UInt8]) raises -> Bool:
        """Block for the next message. Returns False once the call has ended;
        then `status_code` / `status_message` hold the result."""
        if self.finished:
            # drain any messages buffered before the end
            return self._take_message(out)
        if not self.in_call:
            raise Error("grpc: no active call")
        while True:
            if self._take_message(out):
                return True
            if self.h2.remote_closed:
                if len(self.h2.data_buf) > 0:
                    for i in range(len(self.h2.data_buf)):
                        self.inbuf.append(self.h2.data_buf[i])
                    self.h2.data_buf.clear()
                    continue
                if len(self.inbuf) - self.inpos > 0:
                    self._finish_with(
                        GRPC_INTERNAL, "truncated message at end of stream"
                    )
                    return False
                self._finalize()
                return False
            try:
                self.h2.pump()
            except e:
                if String(e) == "h2: deadline exceeded":
                    self._deadline()
                    return False
                raise e^
            if len(self.h2.data_buf) > 0:
                for i in range(len(self.h2.data_buf)):
                    self.inbuf.append(self.h2.data_buf[i])
                self.h2.data_buf.clear()

    def wait_status(mut self) raises:
        """Drain remaining messages until the call finishes."""
        var m = List[UInt8]()
        while not self.finished:
            if not self.recv_message(m):
                break

    def cancel(mut self):
        if self.in_call and not self.finished:
            self.h2.cancel_stream()
            self._finish_with(GRPC_CANCELLED, "cancelled by client")

    def unary(
        mut self, path: String, request: Span[UInt8, _], deadline_ms: Int = 0
    ) raises -> List[UInt8]:
        """Unary call helper. Raises Error if the status is not OK."""
        self.start_call(path, deadline_ms)
        self.send_message(request, True)
        var resp = List[UInt8]()
        var got = self.recv_message(resp)
        self.wait_status()
        if self.status_code != GRPC_OK:
            raise Error(
                "grpc: status " + String(self.status_code) + ": " + self.status_message
            )
        if not got:
            raise Error("grpc: no response message")
        return resp^

    # ------------------------------------------------------------------
    # multiplexed calls
    # ------------------------------------------------------------------
    def open_call(
        mut self,
        path: String,
        deadline_ms: Int = 0,
        metadata: List[Header] = List[Header](),
        compression: String = "",
    ) raises -> GrpcCall:
        """Open a call and return its handle; many may be open concurrently.
        Blocks while the peer's MAX_CONCURRENT_STREAMS is reached."""
        var comp = compression if compression != "" else self.compression
        _check_compression(comp)
        var hs = List[Header]()
        hs.append(Header(":method", "POST"))
        hs.append(Header(":scheme", self.scheme))
        hs.append(Header(":path", path))
        hs.append(Header(":authority", self.authority))
        hs.append(Header("content-type", "application/grpc"))
        hs.append(Header("te", "trailers"))
        hs.append(Header("user-agent", "mojo-otel-grpc/0.1"))
        if comp != "":
            hs.append(Header("grpc-encoding", comp))
        hs.append(Header("grpc-accept-encoding", ACCEPT_ENCODING))
        var dl = 0
        if deadline_ms > 0:
            if deadline_ms > 99999999:
                hs.append(Header("grpc-timeout", String(deadline_ms // 1000) + "S"))
            else:
                hs.append(Header("grpc-timeout", String(deadline_ms) + "m"))
            dl = Int(monotonic()) + deadline_ms * 1000000
        for i in range(len(metadata)):
            hs.append(Header(metadata[i].name, metadata[i].value))
        self.h2.deadline_ns = dl
        var slot: Int
        try:
            slot = self.h2.open_call(hs)
        except e:
            if String(e) == DEADLINE_PREFIX:
                raise Error("grpc: DEADLINE_EXCEEDED")
            raise e^
        return GrpcCall(slot, dl, comp, hs^)

    def _call_finish(mut self, mut c: GrpcCall, code: Int, msg: String, rst: Int):
        if not c.released:
            self._call_drain(c)
            self.h2.release_call(c.slot, rst)
            c.released = True
        c.finished = True
        c.status_code = code
        c.status_message = msg

    def _call_drain(mut self, mut c: GrpcCall):
        if c.released:
            return
        ref st = self.h2.streams[c.slot]
        if st.got_headers:
            if c.replay_on:
                c.replay_on = False
                c.replay = List[UInt8]()
                c.req_headers = List[Header]()
            c.resp_headers = st.resp_headers.copy()
            c.resp_encoding = header_value(st.resp_headers, "grpc-encoding")
        if st.got_trailers:
            c.trailers = st.trailers.copy()
        if len(st.data_buf) > 0:
            for i in range(len(st.data_buf)):
                c.inbuf.append(st.data_buf[i])
            st.data_buf.clear()

    def _call_expired(mut self, mut c: GrpcCall):
        self.h2.cancel_on(c.slot)
        self._call_finish(c, GRPC_DEADLINE_EXCEEDED, "deadline exceeded", ERR_CANCEL)

    def call_send(
        mut self, mut c: GrpcCall, msg: Span[UInt8, _], end: Bool = False
    ) raises:
        """Send one length-prefixed message; `end` also half-closes."""
        if c.finished or c.released:
            raise Error("grpc: no active call")
        var compress = c.compression != ""
        var packed = _pack(c.compression, msg) if compress else List[UInt8]()
        var body = Span(packed) if compress else msg
        var n = len(body)
        var framed = List[UInt8](capacity=n + 5)
        framed.append(UInt8(1 if compress else 0))
        framed.append(UInt8((n >> 24) & 0xFF))
        framed.append(UInt8((n >> 16) & 0xFF))
        framed.append(UInt8((n >> 8) & 0xFF))
        framed.append(UInt8(n & 0xFF))
        for i in range(n):
            framed.append(body[i])
        if c.replay_on:
            for i in range(len(framed)):
                c.replay.append(framed[i])
            if end:
                c.replay_end = True
        self.h2.deadline_ns = c.deadline_ns
        try:
            self.h2.send_on(c.slot, Span(framed), end)
        except e:
            if String(e) == DEADLINE_PREFIX:
                self._call_expired(c)
                raise Error("grpc: DEADLINE_EXCEEDED")
            if self._refused(c) and self._call_retry(c):
                return
            if self.h2.streams[c.slot].reset_code >= 0:
                # peer reset this stream: surface via recv/status, not as a
                # connection failure
                raise Error("grpc: stream reset by peer")
            raise e^

    def call_close_send(mut self, mut c: GrpcCall) raises:
        if c.finished or c.released:
            return
        if c.replay_on:
            c.replay_end = True
        self.h2.deadline_ns = c.deadline_ns
        try:
            self.h2.end_send_on(c.slot)
        except e:
            if String(e) == DEADLINE_PREFIX:
                self._call_expired(c)
                raise Error("grpc: DEADLINE_EXCEEDED")
            raise e^

    def _refused(self, c: GrpcCall) -> Bool:
        """The server refused the stream (REFUSED_STREAM, e.g. its concurrent
        stream count lags ours) before processing it: safe to retry."""
        return (
            c.replay_on
            and not c.released
            and self.h2.streams[c.slot].reset_code == 7
            and not self.h2.streams[c.slot].got_headers
        )

    def _call_retry(mut self, mut c: GrpcCall) raises -> Bool:
        if c.retries >= 20:
            return False
        c.retries += 1
        _ = external_call["usleep", Int32](UInt32(2000 * c.retries))
        self.h2.release_call(c.slot, 0)
        self.h2.deadline_ns = c.deadline_ns
        c.slot = self.h2.open_call(c.req_headers)
        if len(c.replay) > 0 or c.replay_end:
            self.h2.send_on(c.slot, Span(c.replay), c.replay_end)
        return True

    def _call_finalize(mut self, mut c: GrpcCall):
        self._call_drain(c)
        var rc = self.h2.streams[c.slot].reset_code
        var got = self.h2.streams[c.slot].got_headers
        var hs = c.trailers.copy() if self.h2.streams[
            c.slot
        ].got_trailers else c.resp_headers.copy()
        var gs = header_value(hs, "grpc-status")
        if gs.byte_length() > 0:
            var code = _parse_int(gs)
            if code < 0:
                self._call_finish(c, GRPC_INTERNAL, "invalid grpc-status: " + gs, 0)
                return
            self._call_finish(
                c, code, percent_decode(header_value(hs, "grpc-message")), 0
            )
            return
        if rc >= 0 and not got:
            self._call_finish(
                c,
                GRPC_CANCELLED if rc == 8 else GRPC_UNAVAILABLE,
                "stream reset by peer (h2 error " + String(rc) + ")",
                0,
            )
            return
        var http = _parse_int(header_value(c.resp_headers, ":status"))
        if http >= 0 and http != 200:
            self._call_finish(c, _http_to_grpc(http), "http status " + String(http), 0)
            return
        if rc >= 0:
            self._call_finish(
                c,
                GRPC_UNAVAILABLE,
                "stream reset by peer (h2 error " + String(rc) + ")",
                0,
            )
            return
        self._call_finish(c, GRPC_INTERNAL, "missing grpc-status in response", 0)

    def _call_take(mut self, mut c: GrpcCall, mut out: List[UInt8]) raises -> Bool:
        var avail = len(c.inbuf) - c.inpos
        if avail < 5:
            return False
        var p = c.inpos
        var flag = Int(c.inbuf[p])
        var n = (
            (Int(c.inbuf[p + 1]) << 24)
            | (Int(c.inbuf[p + 2]) << 16)
            | (Int(c.inbuf[p + 3]) << 8)
            | Int(c.inbuf[p + 4])
        )
        if avail < 5 + n:
            return False
        if flag > 1:
            raise Error("grpc: invalid message compressed-flag")
        if flag == 1:
            var enc = c.resp_encoding
            var raw = List[UInt8](capacity=n)
            for i in range(n):
                raw.append(c.inbuf[p + 5 + i])
            out = _unpack(enc, raw, self.max_recv_size)
        else:
            out = List[UInt8](capacity=n)
            for i in range(n):
                out.append(c.inbuf[p + 5 + i])
        c.inpos += 5 + n
        if c.inpos > 65536 and c.inpos * 2 > len(c.inbuf):
            var nb = List[UInt8]()
            for i in range(c.inpos, len(c.inbuf)):
                nb.append(c.inbuf[i])
            c.inbuf = nb^
            c.inpos = 0
        return True

    def call_recv(mut self, mut c: GrpcCall, mut out: List[UInt8]) raises -> Bool:
        """Block for the next message of this call (other calls' frames are
        buffered meanwhile). False once the call ended; then `c.status_code`."""
        if c.finished:
            return self._call_take(c, out)
        while True:
            self._call_drain(c)
            if self._call_take(c, out):
                return True
            if self.h2.streams[c.slot].remote_closed:
                if self._refused(c) and self._call_retry(c):
                    continue
                if len(c.inbuf) - c.inpos > 0:
                    self._call_finish(
                        c, GRPC_INTERNAL, "truncated message at end of stream", 0
                    )
                    return False
                self._call_finalize(c)
                return False
            self.h2.deadline_ns = c.deadline_ns
            try:
                self.h2.pump()
            except e:
                if String(e) == DEADLINE_PREFIX:
                    self._call_expired(c)
                    return False
                raise e^

    def call_wait(mut self, mut c: GrpcCall) raises:
        """Drain remaining messages until the call finishes."""
        var m = List[UInt8]()
        while not c.finished:
            if not self.call_recv(c, m):
                break

    def call_cancel(mut self, mut c: GrpcCall):
        if not c.finished:
            self._call_finish(c, GRPC_CANCELLED, "cancelled by client", ERR_CANCEL)

    def close(mut self):
        self.h2.close()
