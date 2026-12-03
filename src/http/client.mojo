"""Minimal HTTP/1.1 client for OTLP/HTTP (HTTP-001..).

Only what a telemetry sender needs: POST with a body, Content-Length and
chunked responses, keep-alive off (one connection per request for now).
"""

from mojo_otel.mem import Buf
from mojo_otel.net import Conn


struct Response(Movable):
    var status: Int
    var headers: List[String]  # "name: value", names lowercased
    var body: List[UInt8]

    def __init__(out self):
        self.status = 0
        self.headers = List[String]()
        self.body = List[UInt8]()

    def header(self, name: String) -> String:
        var prefix = name.lower() + ":"
        for h in self.headers:
            if h.startswith(prefix):
                return String(h[byte=prefix.byte_length() :].strip())
        return ""


struct Url(Movable):
    var tls: Bool
    var host: String
    var port: Int
    var path: String

    def __init__(out self, url: String) raises:
        var rest: String
        if url.startswith("https://"):
            self.tls = True
            rest = String(url[byte=8:])
            self.port = 443
        elif url.startswith("http://"):
            self.tls = False
            rest = String(url[byte=7:])
            self.port = 80
        else:
            raise Error("url: unsupported scheme in " + url)
        var slash = rest.find("/")
        var authority = rest if not slash else String(rest[byte=:slash.value()])
        self.path = "/" if not slash else String(rest[byte=slash.value():])
        var colon = authority.rfind(":")
        if colon:
            self.host = String(authority[byte=:colon.value()])
            self.port = Int(String(authority[byte=colon.value() + 1 :]))
        else:
            self.host = authority


def _find_header_end(buf: List[UInt8]) -> Int:
    var n = len(buf)
    if n < 4:
        return -1
    for i in range(n - 3):
        if (
            buf[i] == 13
            and buf[i + 1] == 10
            and buf[i + 2] == 13
            and buf[i + 3] == 10
        ):
            return i
    return -1


def post(
    url: String,
    body: Span[UInt8, _],
    content_type: String,
    extra_headers: List[String] = List[String](),
    verify: Bool = True,
    ca_file: String = "",
    timeout_secs: Int = 10,
) raises -> Response:
    var u = Url(url)
    var conn = Conn(
        u.host, u.port, u.tls, verify, ca_file, timeout_secs
    )
    var head = String()
    head += "POST " + u.path + " HTTP/1.1\r\n"
    head += "Host: " + u.host + ":" + String(u.port) + "\r\n"
    head += "User-Agent: mojo-otel/0.1\r\n"
    head += "Content-Type: " + content_type + "\r\n"
    head += "Content-Length: " + String(len(body)) + "\r\n"
    head += "Connection: close\r\n"
    for h in extra_headers:
        head += h + "\r\n"
    head += "\r\n"
    conn.send_all(head.as_bytes())
    conn.send_all(body)

    var buf = List[UInt8]()
    var chunk = Buf(16384)
    var header_end = -1
    while header_end < 0:
        var n = conn.recv_some(chunk.addr(), 16384)
        if n == 0:
            break
        for i in range(n):
            buf.append(chunk.get(i))
        header_end = _find_header_end(buf)
    if header_end < 0:
        conn.close()
        raise Error("http: connection closed before response headers")

    var resp = Response()
    var head_text = String(from_utf8_lossy=Span(buf)[:header_end])
    var lines = head_text.split("\r\n")
    var status_line = lines[0]
    var sp = status_line.split(" ")
    if len(sp) < 2:
        conn.close()
        raise Error("http: bad status line: " + status_line)
    resp.status = Int(sp[1])
    for i in range(1, len(lines)):
        var l = lines[i]
        var c = l.find(":")
        if c and c.value() > 0:
            resp.headers.append(String(l[byte=:c.value()]).lower() + ":" + String(l[byte=c.value() + 1 :]))

    var raw = List[UInt8]()
    for i in range(header_end + 4, len(buf)):
        raw.append(buf[i])
    var chunked = resp.header("transfer-encoding").lower() == "chunked"
    var clen = -1
    var cl = resp.header("content-length")
    if cl.byte_length() > 0:
        clen = Int(cl)
    while True:
        if clen >= 0 and len(raw) >= clen:
            break
        if chunked and _chunked_complete(raw):
            break
        var n = conn.recv_some(chunk.addr(), 16384)
        if n == 0:
            break
        for i in range(n):
            raw.append(chunk.get(i))
    conn.close()
    if chunked:
        resp.body = _dechunk(raw)
    else:
        resp.body = raw^
    return resp^


def _chunked_complete(raw: List[UInt8]) -> Bool:
    var n = len(raw)
    return (
        n >= 5
        and raw[n - 5] == 48
        and raw[n - 4] == 13
        and raw[n - 3] == 10
        and raw[n - 2] == 13
        and raw[n - 1] == 10
    )


def _dechunk(raw: List[UInt8]) raises -> List[UInt8]:
    var out = List[UInt8]()
    var i = 0
    var n = len(raw)
    while i < n:
        var size = 0
        while i < n and raw[i] != 13:
            var c = Int(raw[i])
            if c >= 48 and c <= 57:
                size = size * 16 + (c - 48)
            elif c >= 97 and c <= 102:
                size = size * 16 + (c - 87)
            elif c >= 65 and c <= 70:
                size = size * 16 + (c - 55)
            i += 1
        i += 2
        if size == 0:
            break
        for _ in range(size):
            if i >= n:
                raise Error("http: truncated chunked body")
            out.append(raw[i])
            i += 1
        i += 2
    return out^
