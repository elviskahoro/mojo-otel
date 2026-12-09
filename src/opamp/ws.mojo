"""WebSocket client (RFC 6455) over `net.Conn`, for the OpAMP transport
(OPAMP-020..): HTTP/1.1 upgrade handshake (Sec-WebSocket-Accept verified),
masked client frames, ping/pong, close handshake, fragmented messages, and the
OpAMP message framing (a varint header, 0, before every protobuf).

Reads are driven by the collector's poll loop: `read_messages` is called when
the socket is readable (or TLS has buffered data) and returns whole messages.
Writes and the handshake are blocking with the connection timeout."""

from std.ffi import external_call

from mojo_otel.collector.util import find_at, sub, trim
from mojo_otel.http.client import _b64
from mojo_otel.mem import Buf
from mojo_otel.net import Conn
from mojo_otel.opamp.state import random_bytes

comptime OP_CONT = 0
comptime OP_TEXT = 1
comptime OP_BINARY = 2
comptime OP_CLOSE = 8
comptime OP_PING = 9
comptime OP_PONG = 10
comptime MAX_MESSAGE = 64 * 1024 * 1024
comptime WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def sha1(data: Span[UInt8, _]) -> List[UInt8]:
    """SHA-1 (RFC 3174); only for the WebSocket accept key."""
    var m = UInt64(0xFFFFFFFF)
    var h0 = UInt64(0x67452301)
    var h1 = UInt64(0xEFCDAB89)
    var h2 = UInt64(0x98BADCFE)
    var h3 = UInt64(0x10325476)
    var h4 = UInt64(0xC3D2E1F0)
    var msg = List[UInt8](capacity=len(data) + 72)
    for i in range(len(data)):
        msg.append(data[i])
    msg.append(0x80)
    while len(msg) % 64 != 56:
        msg.append(0)
    var bits = UInt64(len(data)) * 8
    for i in range(8):
        msg.append(UInt8((bits >> UInt64(8 * (7 - i))) & 0xFF))
    var w = List[UInt64](length=80, fill=UInt64(0))
    var off = 0
    while off < len(msg):
        for t in range(16):
            w[t] = (
                (UInt64(msg[off + 4 * t]) << 24)
                | (UInt64(msg[off + 4 * t + 1]) << 16)
                | (UInt64(msg[off + 4 * t + 2]) << 8)
                | UInt64(msg[off + 4 * t + 3])
            )
        for t in range(16, 80):
            var x = w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16]
            w[t] = ((x << 1) | (x >> 31)) & m
        var a = h0
        var b = h1
        var c = h2
        var d = h3
        var e = h4
        for t in range(80):
            var f: UInt64
            var k: UInt64
            if t < 20:
                f = (b & c) | ((~b & m) & d)
                k = 0x5A827999
            elif t < 40:
                f = b ^ c ^ d
                k = 0x6ED9EBA1
            elif t < 60:
                f = (b & c) | (b & d) | (c & d)
                k = 0x8F1BBCDC
            else:
                f = b ^ c ^ d
                k = 0xCA62C1D6
            var tmp = ((((a << 5) | (a >> 27)) & m) + f + e + k + w[t]) & m
            e = d
            d = c
            c = ((b << 30) | (b >> 2)) & m
            b = a
            a = tmp
        h0 = (h0 + a) & m
        h1 = (h1 + b) & m
        h2 = (h2 + c) & m
        h3 = (h3 + d) & m
        h4 = (h4 + e) & m
        off += 64
    var out = List[UInt8]()
    var hs = List[UInt64]()
    hs.append(h0)
    hs.append(h1)
    hs.append(h2)
    hs.append(h3)
    hs.append(h4)
    for i in range(5):
        for j in range(4):
            out.append(UInt8((hs[i] >> UInt64(8 * (3 - j))) & 0xFF))
    return out^


struct Endpoint(Copyable, Movable):
    """`ws|wss|http|https://host[:port][/path]`."""

    var scheme: String
    var tls: Bool
    var host: String
    var port: Int
    var path: String

    def __init__(out self, url: String) raises:
        var i = find_at(url, "://")
        if i < 0:
            raise Error(
                "endpoint '"
                + url
                + "' needs a scheme (ws://, wss://, http:// or https://)"
            )
        self.scheme = sub(url, 0, i).lower()
        if not (
            self.scheme == "ws"
            or self.scheme == "wss"
            or self.scheme == "http"
            or self.scheme == "https"
        ):
            raise Error(
                "endpoint '"
                + url
                + "': unsupported scheme '"
                + self.scheme
                + "' (use ws, wss, http or https)"
            )
        self.tls = self.scheme == "wss" or self.scheme == "https"
        var rest = sub(url, i + 3, url.byte_length())
        var slash = find_at(rest, "/")
        var authority = rest if slash < 0 else sub(rest, 0, slash)
        self.path = String("/") if slash < 0 else sub(rest, slash, rest.byte_length())
        var colon = find_at(authority, ":")
        self.port = 443 if self.tls else 80
        if colon < 0:
            self.host = authority
        else:
            self.host = sub(authority, 0, colon)
            var ps = sub(authority, colon + 1, authority.byte_length())
            try:
                self.port = Int(atol(ps))
            except:
                raise Error("endpoint '" + url + "': bad port '" + ps + "'")
        if self.host == "":
            raise Error("endpoint '" + url + "': missing host")

    def is_ws(self) -> Bool:
        return self.scheme == "ws" or self.scheme == "wss"


def encode_frame(opcode: Int, payload: Span[UInt8, _]) -> List[UInt8]:
    """A masked, FIN client frame."""
    var f = List[UInt8](capacity=len(payload) + 14)
    f.append(UInt8(0x80 | opcode))
    var n = len(payload)
    if n < 126:
        f.append(UInt8(0x80 | n))
    elif n < 65536:
        f.append(UInt8(0x80 | 126))
        f.append(UInt8(n >> 8))
        f.append(UInt8(n & 0xFF))
    else:
        f.append(UInt8(0x80 | 127))
        for i in range(8):
            f.append(UInt8((n >> (8 * (7 - i))) & 0xFF))
    var mask = random_bytes(4)
    for i in range(4):
        f.append(mask[i])
    for i in range(n):
        f.append(payload[i] ^ mask[i & 3])
    return f^


struct WsClient(Movable):
    var conn: Conn
    var rbuf: List[UInt8]
    var frag: List[UInt8]
    var frag_open: Bool
    var closed: Bool
    var close_sent: Bool

    def __init__(
        out self,
        ep: Endpoint,
        headers: List[String],
        verify: Bool = True,
        ca_file: String = "",
        timeout_secs: Int = 5,
    ) raises:
        self.conn = Conn(ep.host, ep.port, ep.tls, verify, ca_file, timeout_secs)
        self.rbuf = List[UInt8]()
        self.frag = List[UInt8]()
        self.frag_open = False
        self.closed = False
        self.close_sent = False
        try:
            self._handshake(ep, headers)
        except e:
            self.conn.close()
            raise e^

    def _handshake(mut self, ep: Endpoint, headers: List[String]) raises:
        var key = _b64(Span(random_bytes(16)))
        var req = String("GET ") + ep.path + " HTTP/1.1\r\n"
        req += "Host: " + ep.host + ":" + String(ep.port) + "\r\n"
        req += "Upgrade: websocket\r\nConnection: Upgrade\r\n"
        req += "Sec-WebSocket-Key: " + key + "\r\nSec-WebSocket-Version: 13\r\n"
        for h in headers:
            req += h + "\r\n"
        req += "\r\n"
        self.conn.send_all(req.as_bytes())
        var buf = Buf(4096)
        var head = List[UInt8]()
        var end = -1
        while end < 0:
            var n = self.conn.recv_some(buf.addr(), 4096)
            if n <= 0:
                raise Error("websocket: connection closed during the handshake")
            for i in range(n):
                head.append(buf.get(i))
            if len(head) > 65536:
                raise Error("websocket: handshake response too large")
            var s = String(from_utf8_lossy=Span(head))
            end = find_at(s, "\r\n\r\n")
        var text = String(from_utf8_lossy=Span(head))
        var lines = sub(text, 0, end).split("\r\n")
        var status = String(lines[0])
        if not (status.startswith("HTTP/1.1 101") or status.startswith("HTTP/1.0 101")):
            raise Error("websocket: upgrade refused: " + status)
        var accept = String("")
        for i in range(1, len(lines)):
            var l = String(lines[i])
            if l.lower().startswith("sec-websocket-accept:"):
                accept = String(trim(sub(l, 21, l.byte_length())))
        var want_in = List[UInt8](key.as_bytes())
        for c in String(WS_GUID).as_bytes():
            want_in.append(c)
        var want = _b64(Span(sha1(Span(want_in))))
        if accept != want:
            raise Error("websocket: bad Sec-WebSocket-Accept")
        # bytes the server sent after the headers belong to the first frames
        var body_start = end + 4
        # `end` indexes the (possibly lossy) String; headers are ASCII so it equals the byte offset
        for i in range(body_start, len(head)):
            self.rbuf.append(head[i])

    def fd(self) -> Int:
        return Int(self.conn.fd)

    def has_buffered(mut self) -> Bool:
        """TLS may hold decrypted bytes the socket no longer signals."""
        if self.conn.tls and self.conn.ssl != 0:
            return Int(self.conn.lib.call["SSL_pending", Int32](self.conn.ssl)) > 0
        return False

    def send_frame(mut self, opcode: Int, payload: Span[UInt8, _]) raises:
        if self.closed:
            raise Error("websocket: connection closed")
        var f = encode_frame(opcode, payload)
        self.conn.send_all(Span(f))

    def send_message(mut self, proto: Span[UInt8, _]) raises:
        """One OpAMP message: binary frame, payload = varint 0 header + protobuf."""
        var p = List[UInt8](capacity=len(proto) + 1)
        p.append(0)
        for i in range(len(proto)):
            p.append(proto[i])
        self.send_frame(OP_BINARY, Span(p))

    def close(mut self):
        """Close handshake (best effort), then the socket."""
        if self.conn.fd >= 0:
            if not self.close_sent and not self.closed:
                try:
                    var code = List[UInt8]()
                    code.append(0x03)
                    code.append(0xE8)  # 1000 normal closure
                    self.send_frame(OP_CLOSE, Span(code))
                except:
                    pass
            self.close_sent = True
            self.closed = True
            self.conn.close()

    def read_messages(mut self, mut out: List[List[UInt8]]) raises:
        """Read what is available (one recv; plus any TLS-buffered data), parse
        complete frames, append complete OpAMP payloads (header stripped) to `out`."""
        var chunk = Buf(65536)
        var more = True
        while more and not self.closed:
            var n = self.conn.recv_some(chunk.addr(), 65536)
            if n <= 0:
                self.closed = True
                break
            for i in range(n):
                self.rbuf.append(chunk.get(i))
            more = self.has_buffered()
        self._parse(out)

    def _parse(mut self, mut out: List[List[UInt8]]) raises:
        var pos = 0
        while True:
            var avail = len(self.rbuf) - pos
            if avail < 2:
                break
            var b0 = Int(self.rbuf[pos])
            var b1 = Int(self.rbuf[pos + 1])
            var fin = (b0 & 0x80) != 0
            var op = b0 & 0x0F
            var masked = (b1 & 0x80) != 0
            var plen = b1 & 0x7F
            var hdr = 2
            if plen == 126:
                if avail < 4:
                    break
                plen = (Int(self.rbuf[pos + 2]) << 8) | Int(self.rbuf[pos + 3])
                hdr = 4
            elif plen == 127:
                if avail < 10:
                    break
                plen = 0
                for i in range(8):
                    plen = (plen << 8) | Int(self.rbuf[pos + 2 + i])
                hdr = 10
            if plen < 0 or plen > MAX_MESSAGE:
                raise Error("websocket: frame too large")
            var mlen = 4 if masked else 0
            if avail < hdr + mlen + plen:
                break
            var payload = List[UInt8](capacity=plen)
            var base = pos + hdr + mlen
            for i in range(plen):
                var c = self.rbuf[base + i]
                if masked:
                    c ^= self.rbuf[pos + hdr + (i & 3)]
                payload.append(c)
            pos += hdr + mlen + plen
            if op >= 8:
                if not fin or plen > 125:
                    raise Error("websocket: bad control frame")
                if op == OP_PING:
                    self.send_frame(OP_PONG, Span(payload))
                elif op == OP_CLOSE:
                    if not self.close_sent:
                        self.close_sent = True
                        var code = List[UInt8]()
                        if len(payload) >= 2:
                            code.append(payload[0])
                            code.append(payload[1])
                        try:
                            self.send_frame(OP_CLOSE, Span(code))
                        except:
                            pass
                    self.closed = True
                    break
                continue  # pong: ignored
            if op == OP_CONT:
                if not self.frag_open:
                    raise Error("websocket: unexpected continuation frame")
            elif op == OP_TEXT or op == OP_BINARY:
                if self.frag_open:
                    raise Error("websocket: new data frame inside a fragmented message")
                self.frag = List[UInt8]()
                self.frag_open = True
            else:
                raise Error("websocket: unknown opcode " + String(op))
            for c in payload:
                self.frag.append(c)
            if len(self.frag) > MAX_MESSAGE:
                raise Error("websocket: message too large")
            if fin:
                self.frag_open = False
                var m = List[UInt8]()
                self.frag = self._take_header(self.frag, m)
                out.append(m^)
        if pos > 0:
            var rest = List[UInt8]()
            for i in range(pos, len(self.rbuf)):
                rest.append(self.rbuf[i])
            self.rbuf = rest^

    def _take_header(
        self, msg: List[UInt8], mut out: List[UInt8]
    ) raises -> List[UInt8]:
        """Strip the OpAMP varint header (must be 0) into `out`; returns the empty fragment buffer.
        """
        var i = 0
        var v = 0
        var shift = 0
        while True:
            if i >= len(msg):
                raise Error("opamp: message without a header")
            var b = Int(msg[i])
            i += 1
            v |= (b & 0x7F) << shift
            shift += 7
            if (b & 0x80) == 0:
                break
        if v != 0:
            raise Error("opamp: unsupported message header " + String(v))
        for k in range(i, len(msg)):
            out.append(msg[k])
        return List[UInt8]()
