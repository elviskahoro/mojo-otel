"""gRPC client over `mojo_otel.h2` (gRPC over HTTP/2 protocol spec).

One call at a time on a channel: 5-byte length-prefixed messages, request
headers (`te: trailers`, `content-type: application/grpc`, `grpc-timeout`),
trailers carrying `grpc-status` / `grpc-message`, bidirectional streaming
and per-call deadlines. Message compression: opt-in `compression="gzip"` on
`GrpcChannel` / `start_call` sends gzip messages (flag byte 1,
`grpc-encoding: gzip`); gzip responses are always decoded transparently
(`grpc-accept-encoding: gzip,identity`), bounded by `max_recv_size`.

Error model: gRPC statuses (including non-OK and DEADLINE_EXCEEDED) are
reported through `status_code` / `status_message` after `recv_message`
returns False; transport failures (connection closed, protocol errors) raise.
"""

from std.time import monotonic

from mojo_otel.h2.client import H2Client, header_value
from mojo_otel.h2.hpack import Header
from mojo_otel.zlib import gzip_compress, gzip_decompress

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
        if b[i] == 37 and i + 2 < len(b) + 0 and _hexv(b[i + 1]) >= 0 and _hexv(b[i + 2]) >= 0:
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
    var compression: String  # "" (identity) or "gzip"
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
        if compression != "" and compression != "gzip":
            raise Error("grpc: unsupported compression " + compression)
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
            if compression != "gzip":
                raise Error("grpc: unsupported compression " + compression)
            self.compression = compression
        var hs = List[Header]()
        hs.append(Header(":method", "POST"))
        hs.append(Header(":scheme", self.scheme))
        hs.append(Header(":path", path))
        hs.append(Header(":authority", self.authority))
        hs.append(Header("content-type", "application/grpc"))
        hs.append(Header("te", "trailers"))
        hs.append(Header("user-agent", "mojo-otel-grpc/0.1"))
        if self.compression == "gzip":
            hs.append(Header("grpc-encoding", "gzip"))
        hs.append(Header("grpc-accept-encoding", "gzip,identity"))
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
        var compress = self.compression == "gzip"
        var packed = gzip_compress(msg) if compress else List[UInt8]()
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
        var hs = self.h2.trailers.copy() if self.h2.got_trailers else self.h2.resp_headers.copy()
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
            if enc != "gzip":
                raise Error("grpc: unsupported grpc-encoding '" + enc + "'")
            var raw = List[UInt8](capacity=n)
            for i in range(n):
                raw.append(self.inbuf[p + 5 + i])
            out = gzip_decompress(Span(raw), self.max_recv_size)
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
                    self._finish_with(GRPC_INTERNAL, "truncated message at end of stream")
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
            raise Error("grpc: status " + String(self.status_code) + ": " + self.status_message)
        if not got:
            raise Error("grpc: no response message")
        return resp^

    def close(mut self):
        self.h2.close()
