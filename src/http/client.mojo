"""Minimal HTTP/1.1 client for OTLP/HTTP (HTTP-001..).

Only what a telemetry sender needs: POST with a body, Content-Length and
chunked responses, request gzip (`compression="gzip"`), transparent gzip
response decoding, and:

- `HttpClient`: keep-alive connection reuse per origin with a transparent
  reconnect when the server closed the idle connection;
- HTTP proxies: explicit `proxy=` or `HTTP_PROXY` / `HTTPS_PROXY` /
  `NO_PROXY` (and lowercase) from the environment. Plain http goes through the
  proxy with an absolute-URI request line; https uses a CONNECT tunnel. As in
  Go, loopback destinations bypass environment proxies;
- `post()`: the original one-shot call (one connection, `Connection: close`).
"""

from std.os import getenv
from std.time import monotonic

from mojo_otel.mem import Buf
from mojo_otel.net import Conn
from mojo_otel.zlib import gzip_compress, gzip_decompress

comptime MAX_RESPONSE_SIZE = 64 * 1024 * 1024


struct HttpErrorKind:
    """Programmatic error categories (issue #99).

    Existing call sites raise `Error(String)`, so kinds are recovered
    from the message with `classify_http_error` / `http_error_kind`
    instead of matching on human-readable text at call sites.
    """

    comptime UNKNOWN = 0
    comptime DNS = 1
    comptime CONNECT = 2
    comptime TLS = 3
    comptime TIMEOUT = 4
    comptime RESET = 5
    comptime PROTOCOL = 6
    comptime TOO_LARGE = 7
    comptime REDIRECT_LOOP = 8
    comptime CANCELLED = 9


def classify_http_error(message: String) -> Int:
    """Map an error message to an `HttpErrorKind` value."""
    var m = message.lower()
    if m.find("too many redirects") or m.find("redirect loop"):
        return HttpErrorKind.REDIRECT_LOOP
    if m.find("too large") or m.find("response too large"):
        return HttpErrorKind.TOO_LARGE
    if m.find("cancelled") or m.find("canceled"):
        return HttpErrorKind.CANCELLED
    if m.find("deadline") or m.find("timed out") or m.find("timeout"):
        return HttpErrorKind.TIMEOUT
    if m.find("dns:") or m.find("cannot resolve") or m.find("getaddrinfo"):
        return HttpErrorKind.DNS
    if m.find("tls:") or m.find("handshake") or m.find("certificate"):
        return HttpErrorKind.TLS
    if (
        m.find("connection closed")
        or m.find("reset")
        or m.find("broken pipe")
        or m.find("eof")
    ):
        return HttpErrorKind.RESET
    if m.find("connect to") or m.find("connect failed"):
        return HttpErrorKind.CONNECT
    if m.find("http:") or m.find("h2:") or m.find("proxy:"):
        return HttpErrorKind.PROTOCOL
    return HttpErrorKind.UNKNOWN


def http_error_kind(e: Error) -> Int:
    """`HttpErrorKind` for a caught error, without string matching by hand."""
    return classify_http_error(String(e))


struct Response(Movable):
    var status: Int
    var headers: List[String]  # "name: value", names lowercased
    var trailers: List[String]  # chunked/h2 trailers, names lowercased
    var body: List[UInt8]
    var keep_alive: Bool  # the connection may be reused
    var http_version: String  # "1.1" | "2" | "" when unknown

    def __init__(out self):
        self.keep_alive = False
        self.status = 0
        self.headers = List[String]()
        self.trailers = List[String]()
        self.body = List[UInt8]()
        self.http_version = ""

    def header(self, name: String) -> String:
        var prefix = name.lower() + ":"
        for h in self.headers:
            if h.startswith(prefix):
                return String(h[byte = prefix.byte_length() :].strip())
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
        var authority = rest if not slash else String(rest[byte = : slash.value()])
        self.path = "/" if not slash else String(rest[byte = slash.value() :])
        var colon = authority.rfind(":")
        if colon:
            self.host = String(authority[byte = : colon.value()])
            self.port = Int(String(authority[byte = colon.value() + 1 :]))
        else:
            self.host = authority


def _find_header_end(buf: List[UInt8]) -> Int:
    var n = len(buf)
    if n < 4:
        return -1
    for i in range(n - 3):
        if buf[i] == 13 and buf[i + 1] == 10 and buf[i + 2] == 13 and buf[i + 3] == 10:
            return i
    return -1


def _head(s: String, n: Int) -> String:
    return String(s[byte=:n])


def _tail(s: String, n: Int) -> String:
    return String(s[byte=n:])


def _b64(data: Span[UInt8, _]) -> String:
    var tbl = String(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    ).as_bytes()
    var o = List[UInt8]()
    var i = 0
    var n = len(data)
    while i < n:
        var b0 = Int(data[i])
        var b1 = Int(data[i + 1]) if i + 1 < n else 0
        var b2 = Int(data[i + 2]) if i + 2 < n else 0
        o.append(tbl[b0 >> 2])
        o.append(tbl[((b0 & 3) << 4) | (b1 >> 4)])
        o.append(tbl[((b1 & 15) << 2) | (b2 >> 6)] if i + 1 < n else UInt8(61))
        o.append(tbl[b2 & 63] if i + 2 < n else UInt8(61))
        i += 3
    return String(unsafe_from_utf8=Span(o))


struct ProxyConfig(Copyable, Movable):
    """Parsed proxy URL (`[http://][user:pass@]host[:port]`)."""

    var host: String
    var port: Int
    var auth: String  # "Basic ..." value, or ""

    def __init__(out self):
        self.host = ""
        self.port = 0
        self.auth = ""

    def __init__(out self, url: String) raises:
        var rest = url
        if rest.startswith("http://"):
            rest = _tail(rest, 7)
        elif Bool(rest.find("://")):
            raise Error("proxy: unsupported scheme in " + url)
        var slash = rest.find("/")
        if slash:
            rest = _head(rest, slash.value())
        self.auth = ""
        var at = rest.rfind("@")
        if at:
            var cred = String(rest[byte = : at.value()])
            self.auth = "Basic " + _b64(cred.as_bytes())
            rest = _tail(rest, at.value() + 1)
        self.port = 80
        var colon = rest.rfind(":")
        if colon:
            self.host = String(rest[byte = : colon.value()])
            self.port = Int(String(rest[byte = colon.value() + 1 :]))
        else:
            self.host = rest
        if self.host.byte_length() == 0:
            raise Error("proxy: empty host in " + url)


def _is_loopback(host: String) -> Bool:
    return (
        host == "localhost"
        or host == "::1"
        or host == "[::1]"
        or host.startswith("127.")
    )


def no_proxy_matches(no_proxy: String, host: String) -> Bool:
    """NO_PROXY semantics: "*", exact host, or domain suffix (`.x.com`,
    `x.com`, `*.x.com` match `a.x.com` and `x.com`); `:port` is ignored."""
    for part in no_proxy.split(","):
        var e = String(part.strip()).lower()
        if e.byte_length() == 0:
            continue
        if e == "*":
            return True
        var colon = e.rfind(":")
        if colon and not Bool(e.find("]")):
            e = _head(e, colon.value())
        if e.startswith("*."):
            e = _tail(e, 1)
        if e.startswith("."):
            e = _tail(e, 1)
        if e.byte_length() == 0:
            continue
        var h = host.lower()
        if h == e or h.endswith("." + e):
            return True
    return False


def resolve_proxy(
    tls: Bool,
    host: String,
    http_proxy: String,
    https_proxy: String,
    no_proxy: String,
) -> String:
    """Proxy URL for a destination ("" = direct). Pure; see `env_proxy`."""
    if _is_loopback(host) or no_proxy_matches(no_proxy, host):
        return ""
    return https_proxy if tls else http_proxy


def _env2(upper: String, lower: String) -> String:
    var v = getenv(upper)
    if v.byte_length() == 0:
        v = getenv(lower)
    return v


def env_proxy(tls: Bool, host: String) -> String:
    """Proxy for a destination from HTTP_PROXY/HTTPS_PROXY/NO_PROXY."""
    return resolve_proxy(
        tls,
        host,
        _env2("HTTP_PROXY", "http_proxy"),
        _env2("HTTPS_PROXY", "https_proxy"),
        _env2("NO_PROXY", "no_proxy"),
    )


def _read_head(mut conn: Conn, mut buf: List[UInt8], chunk: Buf) raises -> Int:
    """Read until the blank line ends the header block; returns its offset
    (-1 on EOF before that)."""
    var header_end = _find_header_end(buf)
    while header_end < 0:
        var n = conn.recv_some(chunk.addr(), 16384)
        if n == 0:
            break
        for i in range(n):
            buf.append(chunk.get(i))
        header_end = _find_header_end(buf)
    return header_end


def _parse_head(buf: List[UInt8], header_end: Int) raises -> Response:
    """Parse a response head block (status line + headers, names lowered)."""
    var resp = Response()
    var head_text = String(from_utf8_lossy=Span(buf)[:header_end])
    var lines = head_text.split("\r\n")
    var status_line = lines[0]
    var sp = status_line.split(" ")
    if len(sp) < 2:
        raise Error("http: bad status line: " + status_line)
    var version = String(sp[0])
    resp.http_version = String(version[byte=5:]) if version.startswith(
        "HTTP/"
    ) else version
    resp.status = Int(sp[1])
    for i in range(1, len(lines)):
        var l = lines[i]
        var c = l.find(":")
        if c and c.value() > 0:
            resp.headers.append(
                String(l[byte = : c.value()]).lower()
                + ":"
                + String(l[byte = c.value() + 1 :])
            )
    return resp^


def _exchange(
    mut conn: Conn,
    head: String,
    body: Span[UInt8, _],
    decode_gzip: Bool = True,
    head_only: Bool = False,
    max_response_bytes: Int = 0,
) raises -> Response:
    """Send one request and read the complete response (`head_only`: the
    answer to HEAD, which has no body whatever its Content-Length says).
    1xx informational heads are skipped; `max_response_bytes > 0` caps the
    buffered body (0 = the legacy 64 MiB gzip-decode cap only)."""
    conn.send_all(head.as_bytes())
    if len(body) > 0:
        conn.send_all(body)
    var buf = List[UInt8]()
    var chunk = Buf(16384)
    var resp: Response
    var header_end: Int
    while True:
        header_end = _read_head(conn, buf, chunk)
        if header_end < 0:
            raise Error("http: connection closed before response headers")
        resp = _parse_head(buf, header_end)
        if resp.status >= 100 and resp.status < 200 and resp.status != 101:
            var rest = List[UInt8]()
            for i in range(header_end + 4, len(buf)):
                rest.append(buf[i])
            buf = rest^
            continue
        break
    var version = "HTTP/" + resp.http_version

    var raw = List[UInt8]()
    for i in range(header_end + 4, len(buf)):
        raw.append(buf[i])
    var chunked = resp.header("transfer-encoding").lower() == "chunked"
    var clen = -1
    var cl = resp.header("content-length")
    if cl.byte_length() > 0:
        clen = Int(cl)
    var no_body = (
        head_only or resp.status < 200 or resp.status == 204 or resp.status == 304
    )
    if no_body:
        clen = 0
        chunked = False
    var to_eof = clen < 0 and not chunked
    while True:
        if clen >= 0 and len(raw) >= clen:
            break
        if chunked and _chunked_complete(raw):
            break
        var n = conn.recv_some(chunk.addr(), 16384)
        if n == 0:
            if clen >= 0 or chunked:
                raise Error("http: connection closed mid-body")
            break
        for i in range(n):
            raw.append(chunk.get(i))
        if max_response_bytes > 0 and len(raw) > max_response_bytes:
            raise Error("http: response too large (exceeds configured cap)")
    if chunked:
        resp.body = _dechunk(raw)
        resp.trailers = _chunk_trailers(raw)
    elif clen >= 0 and len(raw) > clen:
        var t = List[UInt8](capacity=clen)
        for i in range(clen):
            t.append(raw[i])
        resp.body = t^
    else:
        resp.body = raw^
    var connection = resp.header("connection").lower()
    resp.keep_alive = (
        not to_eof
        and connection != "close"
        and (version == "HTTP/1.1" or connection == "keep-alive")
    )
    if (
        decode_gzip
        and resp.header("content-encoding").lower() == "gzip"
        and len(resp.body) > 0
    ):
        resp.body = gzip_decompress(Span(resp.body), MAX_RESPONSE_SIZE)
    return resp^


def check_head_text(s: String, what: String) raises:
    """SEC-040: refuse CR, LF, NUL and other control bytes (tab excepted) in
    anything written into a request head (configured headers, URL parts, the
    method, proxy credentials): request-header injection / response splitting."""
    for b in s.as_bytes():
        if (b < 32 and b != 9) or b == 127:
            raise Error("http: control character in " + what)


def _connect_tunnel(
    host: String,
    port: Int,
    prx: ProxyConfig,
    verify: Bool,
    ca_file: String,
    timeout_secs: Int,
) raises -> Conn:
    """CONNECT through the proxy, then TLS to the origin over the tunnel."""
    var conn = Conn(prx.host, prx.port, False, verify, ca_file, timeout_secs)
    var target = host + ":" + String(port)
    var req = String()
    req += "CONNECT " + target + " HTTP/1.1\r\n"
    req += "Host: " + target + "\r\n"
    req += "User-Agent: mojo-otel/0.1\r\n"
    if prx.auth.byte_length() > 0:
        req += "Proxy-Authorization: " + prx.auth + "\r\n"
    req += "\r\n"
    conn.send_all(req.as_bytes())
    var buf = List[UInt8]()
    var chunk = Buf(4096)
    var he = _read_head(conn, buf, chunk)
    if he < 0:
        conn.close()
        raise Error("proxy: connection closed during CONNECT")
    var first = String(from_utf8_lossy=Span(buf)[:he]).split("\r\n")[0]
    var sp = first.split(" ")
    if len(sp) < 2 or Int(sp[1]) < 200 or Int(sp[1]) >= 300:
        conn.close()
        raise Error("proxy: CONNECT refused: " + String(first))
    conn.upgrade_tls(host, verify, ca_file)
    return conn^


struct ResponseStream(Movable):
    """Streaming HTTP/1.1 response (issue #99): headers first via
    `status`/`headers`, then `next_chunk` until it returns False.
    Bodies of any size (SSE, log tails) work with bounded memory:
    only `buf` (one recv window) is held. `trailers` is populated for
    chunked responses once the terminal chunk passes. `cancel()` closes
    the connection; a fully drained keep-alive stream leaves the
    connection reusable (`reusable()`), otherwise close it.
    """

    var conns: List[Conn]  # one element; popped when recycled to the pool
    var buf: List[UInt8]
    var chunk: Buf
    var status: Int
    var headers: List[String]
    var trailers: List[String]
    var http_version: String
    var keep_alive: Bool
    var done: Bool
    var cancelled: Bool
    var chunked: Bool
    var remaining: Int  # Content-Length left; -1 = read-to-EOF
    var chunk_left: Int  # bytes left in current chunk; -1 = need size line
    var in_trailers: Bool
    var max_bytes: Int  # 0 = unlimited
    var seen: Int
    var deadline_ns: Int  # 0 = none
    var pool_key: String  # origin key for returning conn to the pool

    def __init__(
        out self,
        var conn: Conn,
        var head: Response,
        var leftover: List[UInt8],
        max_bytes: Int = 0,
        deadline_ns: Int = 0,
        head_only: Bool = False,
    ) raises:
        var chunked_tmp = head.header("transfer-encoding").lower() == "chunked"
        var cl_tmp = head.header("content-length")
        var conn_hdr = head.header("connection").lower()
        var keep_tmp = (
            not (cl_tmp.byte_length() == 0 and chunked_tmp == False)
            and conn_hdr != "close"
            and (head.http_version == "1.1" or conn_hdr == "keep-alive")
        )
        var status_tmp = head.status
        var version_tmp = head.http_version
        self.status = status_tmp
        self.headers = head.headers.copy()
        self.trailers = List[String]()
        self.http_version = version_tmp
        self.keep_alive = keep_tmp
        self.buf = leftover.copy()
        self.chunk = Buf(16384)
        self.conns = List[Conn]()
        self.conns.append(conn^)
        self.cancelled = False
        self.in_trailers = False
        self.chunk_left = -1
        self.max_bytes = max_bytes
        self.seen = 0
        self.deadline_ns = deadline_ns
        self.pool_key = ""
        self.chunked = chunked_tmp
        self.remaining = -1
        if cl_tmp.byte_length() > 0:
            self.remaining = Int(cl_tmp)
        var no_body = (
            head_only or self.status < 200 or self.status == 204 or self.status == 304
        )
        if no_body:
            self.remaining = 0
            self.chunked = False
        self.done = no_body

    def header(self, name: String) -> String:
        var prefix = name.lower() + ":"
        for h in self.headers:
            if h.startswith(prefix):
                return String(h[byte = prefix.byte_length() :].strip())
        return ""

    def _check_deadline(self) raises:
        if self.deadline_ns > 0 and Int(monotonic()) >= self.deadline_ns:
            raise Error("http: deadline exceeded (timeout)")

    def _fill(mut self) raises -> Bool:
        """Append one recv to `buf`; False at EOF."""
        self._check_deadline()
        var n = self.conns[0].recv_some(self.chunk.addr(), 16384)
        if n == 0:
            return False
        for i in range(n):
            self.buf.append(self.chunk.get(i))
        return True

    def _take_line(mut self, mut line: String) raises -> Bool:
        """Consume one CRLF-terminated line from `buf`; False at EOF."""
        while True:
            var n = len(self.buf)
            var found = -1
            var i = 0
            while i + 1 < n:
                if self.buf[i] == 13 and self.buf[i + 1] == 10:
                    found = i
                    break
                i += 1
            if found >= 0:
                line = String(from_utf8_lossy=Span(self.buf)[:found])
                var rest = List[UInt8](capacity=n - found - 2)
                for j in range(found + 2, n):
                    rest.append(self.buf[j])
                self.buf = rest^
                return True
            if not self._fill():
                if len(self.buf) == 0:
                    return False
                line = String(from_utf8_lossy=Span(self.buf))
                self.buf = List[UInt8]()
                return True

    def _deliver(mut self, mut out: List[UInt8], k: Int) raises -> Bool:
        out = List[UInt8](capacity=k)
        for i in range(k):
            out.append(self.buf[i])
        var rest = List[UInt8](capacity=len(self.buf) - k)
        for i in range(k, len(self.buf)):
            rest.append(self.buf[i])
        self.buf = rest^
        self.seen += k
        if self.max_bytes > 0 and self.seen > self.max_bytes:
            raise Error("http: response too large (exceeds configured cap)")
        return True

    def next_chunk(mut self, mut out: List[UInt8]) raises -> Bool:
        """Next body chunk; False when the body is complete (or empty)."""
        if self.cancelled:
            raise Error("http: cancelled")
        self._check_deadline()
        while not self.done:
            if self.chunked:
                if self.in_trailers:
                    var line = String()
                    if not self._take_line(line):
                        self.done = True
                        break
                    if line.byte_length() == 0:
                        self.done = True
                        break
                    var c = line.find(":")
                    if c and c.value() > 0:
                        var nm = String(line[byte = : c.value()]).lower()
                        var val = String(line[byte = c.value() + 1 :])
                        self.trailers.append(nm + ":" + val)
                    continue
                if self.chunk_left == 0:
                    # Consume the CRLF after chunk data.
                    while len(self.buf) < 2:
                        if not self._fill():
                            raise Error("http: connection closed mid-body")
                    var line = String()
                    _ = self._take_line(line)
                    self.chunk_left = -1
                    continue
                if self.chunk_left < 0:
                    var line = String()
                    if not self._take_line(line):
                        raise Error("http: connection closed mid-body")
                    var size = 0
                    for b in line.as_bytes():
                        if b == UInt8(ord(";")):
                            break
                        var ch = Int(b)
                        if ch >= 48 and ch <= 57:
                            size = size * 16 + (ch - 48)
                        elif ch >= 97 and ch <= 102:
                            size = size * 16 + (ch - 87)
                        elif ch >= 65 and ch <= 70:
                            size = size * 16 + (ch - 55)
                    if size == 0:
                        self.in_trailers = True
                        continue
                    self.chunk_left = size
                if len(self.buf) == 0 and not self._fill():
                    raise Error("http: connection closed mid-body")
                var k = min(self.chunk_left, len(self.buf))
                self.chunk_left -= k
                _ = self._deliver(out, k)
                return True
            elif self.remaining >= 0:
                if self.remaining == 0:
                    self.done = True
                    break
                if len(self.buf) == 0 and not self._fill():
                    raise Error("http: connection closed mid-body")
                var k = min(self.remaining, len(self.buf))
                self.remaining -= k
                _ = self._deliver(out, k)
                return True
            else:  # read to EOF
                if len(self.buf) == 0 and not self._fill():
                    self.done = True
                    break
                var k = len(self.buf)
                _ = self._deliver(out, k)
                return True
        return False

    def cancel(mut self):
        """Abort mid-stream: closes the connection immediately."""
        self.cancelled = True
        self.done = True
        self.conns[0].close()

    def close(mut self):
        self.done = True
        self.conns[0].close()

    def reusable(self) -> Bool:
        return self.done and self.keep_alive and not self.cancelled


struct HttpClient(Movable):
    """HTTP/1.1 client with per-origin keep-alive and optional proxying."""

    var verify: Bool
    var ca_file: String
    var timeout_secs: Int
    var max_response_bytes: Int  # buffered-response cap; 0 = legacy (no cap except gzip decode)
    var keep_alive: Bool
    var proxy: String  # explicit proxy URL; "" = decide from the environment
    var use_env_proxy: Bool
    var keys: List[String]
    var conns: List[Conn]
    var connects: Int  # connections opened (observable in tests)
    var reuses: Int  # requests served on a reused connection
    var last_reused: Bool

    def __init__(
        out self,
        verify: Bool = True,
        ca_file: String = "",
        timeout_secs: Int = 10,
        keep_alive: Bool = True,
        proxy: String = "",
        use_env_proxy: Bool = True,
        max_response_bytes: Int = 0,
    ):
        self.verify = verify
        self.ca_file = ca_file
        self.timeout_secs = timeout_secs
        self.max_response_bytes = max_response_bytes
        self.keep_alive = keep_alive
        self.proxy = proxy
        self.use_env_proxy = use_env_proxy
        self.keys = List[String]()
        self.conns = List[Conn]()
        self.connects = 0
        self.reuses = 0
        self.last_reused = False

    def _acquire(mut self, key: String, u: Url, proxy_url: String) raises -> Conn:
        self.last_reused = False
        if self.keep_alive:
            for i in range(len(self.keys)):
                if self.keys[i] == key:
                    _ = self.keys.pop(i)
                    self.last_reused = True
                    return self.conns.pop(i)
        self.connects += 1
        if proxy_url.byte_length() == 0:
            return Conn(
                u.host, u.port, u.tls, self.verify, self.ca_file, self.timeout_secs
            )
        var prx = ProxyConfig(proxy_url)
        if u.tls:
            return _connect_tunnel(
                u.host, u.port, prx, self.verify, self.ca_file, self.timeout_secs
            )
        return Conn(
            prx.host, prx.port, False, self.verify, self.ca_file, self.timeout_secs
        )

    def post(
        mut self,
        url: String,
        body: Span[UInt8, _],
        content_type: String,
        extra_headers: List[String] = List[String](),
        compression: String = "",
        method: String = "POST",
    ) raises -> Response:
        """POST `body` (`method="PUT"` for e.g. the EC2 IMDSv2 token). `compression="gzip"` gzips it (Content-Encoding).
        """
        if compression != "" and compression != "gzip":
            raise Error("http: unsupported compression " + compression)
        var u = Url(url)
        var proxy_url = self.proxy
        if proxy_url.byte_length() == 0 and self.use_env_proxy:
            proxy_url = env_proxy(u.tls, u.host)
        var prx = (
            ProxyConfig(proxy_url) if proxy_url.byte_length() > 0 else ProxyConfig()
        )
        var authority = u.host + ":" + String(u.port)
        check_head_text(
            authority + u.path + method + content_type + prx.auth, "request"
        )
        for h in extra_headers:
            check_head_text(h, "header")
        var plain_proxy = proxy_url.byte_length() > 0 and not u.tls
        var key: String
        if proxy_url.byte_length() == 0:
            key = String("https://") if u.tls else String("http://")
            key += authority
        elif plain_proxy:
            key = "proxy://" + prx.host + ":" + String(prx.port)
        else:
            key = "tunnel://" + prx.host + ":" + String(prx.port) + "/" + authority

        var packed = gzip_compress(body, 1) if compression == "gzip" else List[UInt8]()
        var payload = Span(packed) if compression == "gzip" else body
        var target = u.path
        if plain_proxy:
            target = "http://" + authority + u.path
        var head = String()
        head += method + " " + target + " HTTP/1.1\r\n"
        head += "Host: " + authority + "\r\n"
        head += "User-Agent: mojo-otel/0.1\r\n"
        head += "Content-Type: " + content_type + "\r\n"
        if compression == "gzip":
            head += "Content-Encoding: gzip\r\n"
        head += "Accept-Encoding: gzip\r\n"
        head += "Content-Length: " + String(len(payload)) + "\r\n"
        if plain_proxy and prx.auth.byte_length() > 0:
            head += "Proxy-Authorization: " + prx.auth + "\r\n"
        if not self.keep_alive:
            head += "Connection: close\r\n"
        for h in extra_headers:
            head += h + "\r\n"
        head += "\r\n"

        var conn = self._acquire(key, u, proxy_url)
        var resp: Response
        try:
            resp = _exchange(conn, head, payload, True, False, self.max_response_bytes)
        except e:
            conn.close()
            if not self.last_reused:
                raise e^
            # The idle connection was closed by the server: retry once fresh.
            var fresh = self._acquire_fresh(u, proxy_url)
            conn = fresh^
            try:
                resp = _exchange(
                    conn, head, payload, True, False, self.max_response_bytes
                )
            except e2:
                conn.close()
                raise e2^
        if self.keep_alive and resp.keep_alive:
            self.keys.append(key)
            self.conns.append(conn^)
        else:
            conn.close()
        if self.last_reused:
            self.reuses += 1
        return resp^

    def request(
        mut self,
        method: String,
        url: String,
        headers: List[String],
        body: Span[UInt8, _],
    ) raises -> Response:
        """Any method with exactly the given `Name: value` header lines (a
        reverse proxy: no Accept-Encoding / Content-Type added, the response
        body is returned as the server sent it, gzip included). Host and
        Content-Length are added unless `headers` carries them."""
        var u = Url(url)
        var proxy_url = self.proxy
        if proxy_url.byte_length() == 0 and self.use_env_proxy:
            proxy_url = env_proxy(u.tls, u.host)
        var prx = (
            ProxyConfig(proxy_url) if proxy_url.byte_length() > 0 else ProxyConfig()
        )
        var authority = u.host + ":" + String(u.port)
        check_head_text(authority + u.path + method + prx.auth, "request")
        for h in headers:
            check_head_text(h, "header")
        var plain_proxy = proxy_url.byte_length() > 0 and not u.tls
        var key: String
        if proxy_url.byte_length() == 0:
            key = String("https://") if u.tls else String("http://")
            key += authority
        elif plain_proxy:
            key = "proxy://" + prx.host + ":" + String(prx.port)
        else:
            key = "tunnel://" + prx.host + ":" + String(prx.port) + "/" + authority
        var target = u.path
        if plain_proxy:
            target = "http://" + authority + u.path
        var has_host = False
        var has_len = False
        for h in headers:
            var l = h.lower()
            if l.startswith("host:"):
                has_host = True
            elif l.startswith("content-length:"):
                has_len = True
        var head = method + " " + target + " HTTP/1.1\r\n"
        if not has_host:
            head += "Host: " + authority + "\r\n"
        for h in headers:
            head += h + "\r\n"
        if not has_len and (
            len(body) > 0 or method == "POST" or method == "PUT" or method == "PATCH"
        ):
            head += "Content-Length: " + String(len(body)) + "\r\n"
        if plain_proxy and prx.auth.byte_length() > 0:
            head += "Proxy-Authorization: " + prx.auth + "\r\n"
        if not self.keep_alive:
            head += "Connection: close\r\n"
        head += "\r\n"
        var is_head = method == "HEAD"
        var conn = self._acquire(key, u, proxy_url)
        var resp: Response
        try:
            resp = _exchange(conn, head, body, False, is_head, self.max_response_bytes)
        except e:
            conn.close()
            # Retry on a fresh connection only when an idle one was closed under us
            # (never after a timeout: the request may have been processed).
            var m = String(e)
            if not self.last_reused or not (
                m.find("closed before response headers") or m.find("send failed")
            ):
                raise e^
            var fresh = self._acquire_fresh(u, proxy_url)
            conn = fresh^
            try:
                resp = _exchange(
                    conn, head, body, False, is_head, self.max_response_bytes
                )
            except e2:
                conn.close()
                raise e2^
        if self.keep_alive and resp.keep_alive:
            self.keys.append(key)
            self.conns.append(conn^)
        else:
            conn.close()
        if self.last_reused:
            self.reuses += 1
        return resp^

    def execute(
        mut self,
        method: String,
        url: String,
        headers: List[String],
        body: Span[UInt8, _],
        chunked_upload: Bool = False,
        upload_chunks: List[List[UInt8]] = List[List[UInt8]](),
        max_response_bytes: Int = 0,
        deadline_ns: Int = 0,
    ) raises -> ResponseStream:
        """Streaming call: sends the request (Content-Length `body`, or
        `Transfer-Encoding: chunked` framing each of `upload_chunks` as it
        is written — the body is never concatenated whole), then returns
        once the final response head arrives. Drain the body with
        `ResponseStream.next_chunk`, then `recycle_stream` (or let the
        stream close the connection)."""
        var u = Url(url)
        var proxy_url = self.proxy
        if proxy_url.byte_length() == 0 and self.use_env_proxy:
            proxy_url = env_proxy(u.tls, u.host)
        var prx = (
            ProxyConfig(proxy_url) if proxy_url.byte_length() > 0 else ProxyConfig()
        )
        var authority = u.host + ":" + String(u.port)
        check_head_text(authority + u.path + method + prx.auth, "request")
        for h in headers:
            check_head_text(h, "header")
        var plain_proxy = proxy_url.byte_length() > 0 and not u.tls
        var key: String
        if proxy_url.byte_length() == 0:
            key = String("https://") if u.tls else String("http://")
            key += authority
        elif plain_proxy:
            key = "proxy://" + prx.host + ":" + String(prx.port)
        else:
            key = "tunnel://" + prx.host + ":" + String(prx.port) + "/" + authority
        var target = u.path
        if plain_proxy:
            target = "http://" + authority + u.path
        var has_host = False
        var has_len = False
        var has_te = False
        for h in headers:
            var l = h.lower()
            if l.startswith("host:"):
                has_host = True
            elif l.startswith("content-length:"):
                has_len = True
            elif l.startswith("transfer-encoding:"):
                has_te = True
        var head = method + " " + target + " HTTP/1.1\r\n"
        if not has_host:
            head += "Host: " + authority + "\r\n"
        for h in headers:
            head += h + "\r\n"
        if chunked_upload and not has_te and not has_len:
            head += "Transfer-Encoding: chunked\r\n"
        elif not has_len and (
            len(body) > 0 or method == "POST" or method == "PUT" or method == "PATCH"
        ):
            head += "Content-Length: " + String(len(body)) + "\r\n"
        if not self.keep_alive:
            head += "Connection: close\r\n"
        head += "\r\n"
        var conn = self._acquire(key, u, proxy_url)
        try:
            conn.send_all(head.as_bytes())
            if chunked_upload:
                for ci in range(len(upload_chunks)):
                    var c = upload_chunks[ci].copy()
                    if len(c) == 0:
                        continue
                    var sz = String()
                    var v = len(c)
                    if v == 0:
                        sz = "0"
                    while v > 0:
                        var d = v % 16
                        sz = (
                            String(chr(48 + d)) + sz if d
                            < 10 else String(chr(87 + d)) + sz
                        )
                        v //= 16
                    var frame_head = sz + "\r\n"
                    conn.send_all(frame_head.as_bytes())
                    conn.send_all(Span(c))
                    conn.send_all(String("\r\n").as_bytes())
                conn.send_all(String("0\r\n\r\n").as_bytes())
            elif len(body) > 0:
                conn.send_all(body)
        except e:
            conn.close()
            raise e^
        var buf = List[UInt8]()
        var rchunk = Buf(16384)
        var resp: Response
        var header_end: Int
        while True:
            header_end = _read_head(conn, buf, rchunk)
            if header_end < 0:
                conn.close()
                raise Error("http: connection closed before response headers")
            resp = _parse_head(buf, header_end)
            if resp.status >= 100 and resp.status < 200 and resp.status != 101:
                var rest = List[UInt8]()
                for i in range(header_end + 4, len(buf)):
                    rest.append(buf[i])
                buf = rest^
                continue
            break
        var leftover = List[UInt8]()
        for i in range(header_end + 4, len(buf)):
            leftover.append(buf[i])
        var stream = ResponseStream(
            conn^,
            resp^,
            leftover^,
            max_response_bytes,
            deadline_ns,
            method == "HEAD",
        )
        stream.pool_key = key
        return stream^

    def recycle_stream(mut self, mut stream: ResponseStream):
        """Return a drained stream's connection to the keep-alive pool."""
        if self.keep_alive and stream.reusable():
            var key = stream.pool_key
            self.keys.append(key)
            self.conns.append(stream.conns.pop(0))
        else:
            stream.close()

    def get(
        mut self,
        url: String,
        extra_headers: List[String] = List[String](),
    ) raises -> Response:
        """GET `url` directly (no proxy; used by the prometheus receiver). Each
        entry of `extra_headers` is a full `Name: value` line."""
        var u = Url(url)
        var authority = u.host + ":" + String(u.port)
        check_head_text(authority + u.path, "request")
        for h in extra_headers:
            check_head_text(h, "header")
        var key = String("https://") if u.tls else String("http://")
        key += authority
        var head = String()
        head += "GET " + u.path + " HTTP/1.1\r\n"
        head += "Host: " + authority + "\r\n"
        head += "User-Agent: mojo-otel/0.1\r\n"
        head += "Accept-Encoding: gzip\r\n"
        if not self.keep_alive:
            head += "Connection: close\r\n"
        for h in extra_headers:
            head += h + "\r\n"
        head += "\r\n"
        var conn = self._acquire(key, u, "")
        var resp: Response
        var empty = List[UInt8]()
        try:
            resp = _exchange(
                conn, head, Span(empty), True, False, self.max_response_bytes
            )
        except e:
            conn.close()
            if not self.last_reused:
                raise e^
            var fresh = self._acquire_fresh(u, "")
            conn = fresh^
            try:
                resp = _exchange(
                    conn, head, Span(empty), True, False, self.max_response_bytes
                )
            except e2:
                conn.close()
                raise e2^
        if self.keep_alive and resp.keep_alive:
            self.keys.append(key)
            self.conns.append(conn^)
        else:
            conn.close()
        return resp^

    def _acquire_fresh(mut self, u: Url, proxy_url: String) raises -> Conn:
        var was = self.keep_alive
        self.keep_alive = False
        try:
            var c = self._acquire("", u, proxy_url)
            self.keep_alive = was
            self.last_reused = False
            return c^
        except e:
            self.keep_alive = was
            raise e^

    def __deinit__(deinit self):
        for i in range(len(self.conns)):
            self.conns[i].close()

    def close(mut self):
        for i in range(len(self.conns)):
            self.conns[i].close()
        self.conns.clear()
        self.keys.clear()


def post(
    url: String,
    body: Span[UInt8, _],
    content_type: String,
    extra_headers: List[String] = List[String](),
    verify: Bool = True,
    ca_file: String = "",
    timeout_secs: Int = 10,
    compression: String = "",
    proxy: String = "",
) raises -> Response:
    """One-shot POST on a fresh connection (closed afterwards)."""
    var c = HttpClient(verify, ca_file, timeout_secs, keep_alive=False, proxy=proxy)
    return c.post(url, body, content_type, extra_headers, compression)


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


def _chunk_trailers(raw: List[UInt8]) -> List[String]:
    """Trailer lines after the terminal 0 chunk, names lowercased."""
    var out = List[String]()
    var i = 0
    var n = len(raw)
    while i < n:
        var size = 0
        var saw_digit = False
        while i < n and raw[i] != 13:
            var c = Int(raw[i])
            if c >= 48 and c <= 57:
                size = size * 16 + (c - 48)
                saw_digit = True
            elif c >= 97 and c <= 102:
                size = size * 16 + (c - 87)
                saw_digit = True
            elif c >= 65 and c <= 70:
                size = size * 16 + (c - 55)
                saw_digit = True
            i += 1
        i += 2
        if not saw_digit:
            break
        if size == 0:
            while i + 1 < n:
                var j = i
                while j + 1 < n and not (raw[j] == 13 and raw[j + 1] == 10):
                    j += 1
                if j == i:
                    break
                var line = String(from_utf8_lossy=Span(raw)[i:j])
                var cpos = line.find(":")
                if cpos and cpos.value() > 0:
                    var nm = String(line[byte = : cpos.value()]).lower()
                    var val = String(line[byte = cpos.value() + 1 :])
                    out.append(nm + ":" + val)
                i = j + 2
            break
        i += size + 2
    return out^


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
