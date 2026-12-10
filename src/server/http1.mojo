"""HTTP/1.1 server (SRV-100..): request parsing, keep-alive, pipelining,
Content-Length and chunked bodies, `Expect: 100-continue`, size limits,
gzip request bodies, idle/slowloris timeouts, connection limit.

Handlers are a generic parameter (no dynamic dispatch):

    struct Echo(HttpHandler):
        def handle(mut self, req: HttpRequest, mut resp: HttpResponse) raises:
            resp.body = req.body.copy()

    var srv = HttpServer[Echo](Echo(), "127.0.0.1", 0)
    # one loop can poll several servers: fds() / poll_fds() / service()
"""

from mojo_otel.h2.hpack import Header
from mojo_otel.server.conn import ConnIO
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
from mojo_otel.server.tls import ALPN_HTTP1, TlsCtx
from mojo_otel.budget import budget_available, budget_release, budget_reserve
from mojo_otel.zlib import gzip_compress, gzip_decompress


trait HttpHandler(Deinitable, Movable):
    def handle(mut self, req: HttpRequest, mut resp: HttpResponse) raises:
        ...


struct HttpRequest(Movable):
    var method: String
    var target: String  # request-target as sent
    var path: String  # target without the query string
    var query: String
    var minor: Int  # HTTP/1.<minor>
    var headers: List[Header]  # names lowercased
    var body: List[UInt8]  # de-chunked, gunzipped
    var was_gzip: Bool

    def __init__(out self):
        self.method = String("")
        self.target = String("")
        self.path = String("")
        self.query = String("")
        self.minor = 1
        self.headers = List[Header]()
        self.body = List[UInt8]()
        self.was_gzip = False

    def header(self, name: String) -> String:
        """First value of header `name` (lowercase), or ""."""
        for i in range(len(self.headers)):
            if self.headers[i].name == name:
                return self.headers[i].value
        return String("")

    def has_header(self, name: String) -> Bool:
        for i in range(len(self.headers)):
            if self.headers[i].name == name:
                return True
        return False


struct HttpResponse(Movable):
    var status: Int
    var headers: List[Header]
    var body: List[UInt8]
    var close: Bool  # close the connection after this response
    var gzip: Bool  # compress when the client accepts it

    def __init__(out self):
        self.status = 200
        self.headers = List[Header]()
        self.body = List[UInt8]()
        self.close = False
        self.gzip = False

    def set_header(mut self, name: String, value: String):
        self.headers.append(Header(name.lower(), value))

    def set_text(mut self, text: String):
        self.body = List[UInt8]()
        append_str(self.body, text)


struct HttpConfig(Copyable, Movable):
    var max_header_bytes: Int
    var max_body_bytes: Int  # on the wire (Content-Length / sum of chunks)
    var max_decoded_bytes: Int  # after gunzip
    var max_conns: Int
    var idle_timeout_ms: Int
    var request_timeout_ms: Int  # first byte of a request to its last byte
    var max_wbuf: Int
    var max_requests_per_conn: Int  # 0 = unlimited
    var budget_addr: Int  # SEC-100: shared in-flight decoded-bytes budget, 0 = none

    def __init__(out self):
        self.max_header_bytes = 32768
        self.max_body_bytes = 4194304
        self.max_decoded_bytes = 67108864
        self.max_conns = 1024
        self.idle_timeout_ms = 60000
        self.request_timeout_ms = 30000
        self.max_wbuf = 1048576
        self.max_requests_per_conn = 0
        self.budget_addr = 0


def reason_phrase(code: Int) -> String:
    if code == 100:
        return "Continue"
    if code == 200:
        return "OK"
    if code == 201:
        return "Created"
    if code == 202:
        return "Accepted"
    if code == 204:
        return "No Content"
    if code == 301:
        return "Moved Permanently"
    if code == 304:
        return "Not Modified"
    if code == 400:
        return "Bad Request"
    if code == 401:
        return "Unauthorized"
    if code == 403:
        return "Forbidden"
    if code == 404:
        return "Not Found"
    if code == 405:
        return "Method Not Allowed"
    if code == 408:
        return "Request Timeout"
    if code == 411:
        return "Length Required"
    if code == 413:
        return "Payload Too Large"
    if code == 415:
        return "Unsupported Media Type"
    if code == 417:
        return "Expectation Failed"
    if code == 429:
        return "Too Many Requests"
    if code == 431:
        return "Request Header Fields Too Large"
    if code == 500:
        return "Internal Server Error"
    if code == 501:
        return "Not Implemented"
    if code == 502:
        return "Bad Gateway"
    if code == 503:
        return "Service Unavailable"
    if code == 504:
        return "Gateway Timeout"
    if code == 206:
        return "Partial Content"
    if code == 302:
        return "Found"
    if code == 303:
        return "See Other"
    if code == 307:
        return "Temporary Redirect"
    if code == 308:
        return "Permanent Redirect"
    if code == 409:
        return "Conflict"
    if code == 410:
        return "Gone"
    if code == 418:
        return "I'm a teapot"
    if code == 422:
        return "Unprocessable Entity"
    return "Status"


comptime _ST_HEAD = 0
comptime _ST_BODY = 1
comptime _ST_CHUNK_SIZE = 2
comptime _ST_CHUNK_DATA = 3
comptime _ST_CHUNK_CRLF = 4
comptime _ST_TRAILERS = 5
comptime _ST_FAILED = 6

# step() results
comptime STEP_NEED = 0  # need more input
comptime STEP_REQUEST = 1  # self.req is complete
comptime STEP_FAILED = 2  # error response queued, connection closing


def _lower(s: String) -> String:
    return s.lower()


def _bytes_str(buf: List[UInt8], a: Int, b: Int) -> String:
    var o = List[UInt8](capacity=b - a)
    for i in range(a, b):
        o.append(buf[i])
    return String(unsafe_from_utf8=Span(o))


def _is_ws(b: UInt8) -> Bool:
    return b == 32 or b == 9


def _hex_val(b: UInt8) -> Int:
    if b >= 48 and b <= 57:
        return Int(b) - 48
    if b >= 97 and b <= 102:
        return Int(b) - 87
    if b >= 65 and b <= 70:
        return Int(b) - 55
    return -1


def _has_token(value: String, token: String) -> Bool:
    """Comma separated list contains `token` (case-insensitive)."""
    var parts = value.lower().split(",")
    for p in parts:
        if String(p.strip()) == token:
            return True
    return False


struct H1Conn(Movable):
    var io: ConnIO
    var state: Int
    var req: HttpRequest
    var remaining: Int
    var body_total: Int
    var scan: Int
    var req_started: Int  # 0 when no request is in flight
    var served: Int
    var sent_continue: Bool
    var reserved: Int  # budget bytes held by the request being handled
    var cfg: HttpConfig

    def __init__(out self, var io: ConnIO, cfg: HttpConfig):
        self.io = io^
        self.state = _ST_HEAD
        self.req = HttpRequest()
        self.remaining = 0
        self.body_total = 0
        self.scan = 0
        self.req_started = 0
        self.served = 0
        self.sent_continue = False
        self.reserved = 0
        self.cfg = cfg.copy()

    def fail(mut self, code: Int, msg: String):
        var body = msg + "\n"
        var o = String("HTTP/1.1 ") + String(code) + " " + reason_phrase(code) + "\r\n"
        o += "content-type: text/plain\r\ncontent-length: " + String(body.byte_length())
        o += "\r\nconnection: close\r\n\r\n" + body
        append_str(self.io.wbuf, o)
        self.io.close_after_flush = True
        self.state = _ST_FAILED

    def _find_head_end(mut self) -> Int:
        var i = self.io.rpos + self.scan
        var n = len(self.io.rbuf)
        while i + 3 < n:
            if (
                self.io.rbuf[i] == 13
                and self.io.rbuf[i + 1] == 10
                and self.io.rbuf[i + 2] == 13
                and self.io.rbuf[i + 3] == 10
            ):
                return i
            i += 1
        self.scan = max(0, n - 3 - self.io.rpos)
        return -1

    def _find_crlf(self, start: Int) -> Int:
        var i = start
        var n = len(self.io.rbuf)
        while i + 1 < n:
            if self.io.rbuf[i] == 13 and self.io.rbuf[i + 1] == 10:
                return i
            i += 1
        return -1

    def _parse_head(mut self, end: Int) -> Bool:
        """Parse rbuf[rpos:end]; on a bad request queue the error, return False."""
        var buf = self.io.rbuf.unsafe_ptr()
        var pos = self.io.rpos
        # SEC-001: bare CR / bare LF / NUL anywhere in the head is a framing
        # ambiguity (proxies disagree on where a header ends): reject it.
        for i in range(pos, min(end + 4, len(self.io.rbuf))):
            var c = self.io.rbuf[i]
            if (
                c == 0
                or (c == 10 and (i == pos or self.io.rbuf[i - 1] != 13))
                or (
                    c == 13
                    and (i + 1 >= len(self.io.rbuf) or self.io.rbuf[i + 1] != 10)
                )
            ):
                self.fail(400, "bad control character in request head")
                return False
        # request line
        var e = pos
        while e < end and self.io.rbuf[e] != 13:
            e += 1
        var sp1 = -1
        var sp2 = -1
        for i in range(pos, e):
            if self.io.rbuf[i] == 32:
                if sp1 < 0:
                    sp1 = i
                elif sp2 < 0:
                    sp2 = i
        if sp1 <= pos or sp2 <= sp1 + 1 or sp2 + 1 >= e:
            self.fail(400, "malformed request line")
            return False
        self.req.method = _bytes_str(self.io.rbuf, pos, sp1)
        self.req.target = _bytes_str(self.io.rbuf, sp1 + 1, sp2)
        var ver = _bytes_str(self.io.rbuf, sp2 + 1, e)
        if ver == "HTTP/1.1":
            self.req.minor = 1
        elif ver == "HTTP/1.0":
            self.req.minor = 0
        else:
            self.fail(400, "unsupported HTTP version")
            return False
        var q = self.req.target.find("?")
        if q:
            self.req.path = String(self.req.target[byte = 0 : q.value()])
            self.req.query = String(self.req.target[byte = q.value() + 1 :])
        else:
            self.req.path = self.req.target
        # header lines
        pos = e + 2
        while pos < end + 2:
            var le = pos
            while le < end + 2 and self.io.rbuf[le] != 13:
                le += 1
            if le == pos:
                break
            if _is_ws(self.io.rbuf[pos]):
                self.fail(400, "obsolete line folding")
                return False
            var colon = -1
            for i in range(pos, le):
                if self.io.rbuf[i] == 58:
                    colon = i
                    break
            if colon <= pos:
                self.fail(400, "malformed header")
                return False
            for i in range(pos, colon):
                if _is_ws(self.io.rbuf[i]):
                    self.fail(400, "space in header name")
                    return False
            var vs = colon + 1
            while vs < le and _is_ws(self.io.rbuf[vs]):
                vs += 1
            var ve = le
            while ve > vs and _is_ws(self.io.rbuf[ve - 1]):
                ve -= 1
            self.req.headers.append(
                Header(
                    _bytes_str(self.io.rbuf, pos, colon).lower(),
                    _bytes_str(self.io.rbuf, vs, ve),
                )
            )
            pos = le + 2
        _ = buf
        return True

    def _begin_body(mut self) -> Bool:
        """Decide body framing after the head; False if an error was queued."""
        var te = self.req.header("transfer-encoding")
        var te_count = 0
        for i in range(len(self.req.headers)):
            if self.req.headers[i].name == "transfer-encoding":
                te_count += 1
        if te_count > 1:  # SEC-002: ambiguous framing
            self.fail(400, "duplicate transfer-encoding")
            return False
        var cl_seen = False
        var cl = -1
        for i in range(len(self.req.headers)):
            if self.req.headers[i].name == "content-length":
                var v = self.req.headers[i].value
                var n = 0
                if v.byte_length() == 0 or v.byte_length() > 15:
                    self.fail(400, "bad content-length")
                    return False
                for b in v.as_bytes():
                    if b < 48 or b > 57:
                        self.fail(400, "bad content-length")
                        return False
                    n = n * 10 + Int(b) - 48
                if cl_seen and n != cl:
                    self.fail(400, "conflicting content-length")
                    return False
                cl_seen = True
                cl = n
        var expect = self.req.header("expect").lower()
        if expect.byte_length() > 0 and expect != "100-continue":
            self.fail(417, "unsupported expectation")
            return False
        var ce = self.req.header("content-encoding").lower()
        if ce.byte_length() > 0 and ce != "gzip" and ce != "identity":
            self.fail(415, "unsupported content-encoding")
            return False
        if te.byte_length() > 0:
            if cl_seen:
                self.fail(400, "both transfer-encoding and content-length")
                return False
            if te.lower() != "chunked":
                self.fail(501, "unsupported transfer-encoding")
                return False
            self.state = _ST_CHUNK_SIZE
            self.body_total = 0
        elif cl_seen and cl > 0:
            if cl > self.cfg.max_body_bytes:
                self.fail(413, "request body too large")
                return False
            self.state = _ST_BODY
            self.remaining = cl
        else:
            self.state = _ST_HEAD
            return True
        if expect == "100-continue" and self.req.minor >= 1 and not self.sent_continue:
            self.sent_continue = True
            append_str(self.io.wbuf, "HTTP/1.1 100 Continue\r\n\r\n")
        return True

    def _finish_request(mut self) -> Int:
        """Body complete: decode content-encoding. Returns a step result."""
        self.state = _ST_HEAD
        self.scan = 0
        self.sent_continue = False
        var ba = self.cfg.budget_addr
        if self.req.header("content-encoding").lower() == "gzip":
            # SEC-100: inflate at most what is left of the server-wide budget
            var cap = min(self.cfg.max_decoded_bytes, budget_available(ba))
            try:
                var out = gzip_decompress(Span(self.req.body), cap)
                self.req.body = out^
                self.req.was_gzip = True
            except e:
                var m = String(e)
                if m.find("exceeds limit"):
                    if cap < self.cfg.max_decoded_bytes:
                        _ = budget_reserve(ba, cap + 1)  # counts the refusal
                        self.fail(429, "server decode memory budget exhausted")
                    else:
                        self.fail(413, "decompressed body too large")
                else:
                    self.fail(400, "bad gzip body")
                return STEP_FAILED
        var n = len(self.req.body)
        if not budget_reserve(ba, n):
            self.fail(429, "server decode memory budget exhausted")
            return STEP_FAILED
        self.reserved = n
        return STEP_REQUEST

    def step(mut self) -> Int:
        """Advance parsing as far as the buffered bytes allow."""
        while True:
            if self.state == _ST_FAILED:
                return STEP_FAILED
            if self.state == _ST_HEAD:
                # skip stray CRLFs between requests
                while self.io.unread() > 0 and (
                    self.io.rbuf[self.io.rpos] == 13 or self.io.rbuf[self.io.rpos] == 10
                ):
                    self.io.consume(1)
                if self.io.unread() == 0:
                    self.req_started = 0
                    return STEP_NEED
                if self.req_started == 0:
                    self.req_started = now_ms()
                var end = self._find_head_end()
                if end < 0:
                    if self.io.unread() > self.cfg.max_header_bytes:
                        self.fail(431, "request header too large")
                        return STEP_FAILED
                    return STEP_NEED
                if end - self.io.rpos > self.cfg.max_header_bytes:
                    self.fail(431, "request header too large")
                    return STEP_FAILED
                self.req = HttpRequest()
                if not self._parse_head(end):
                    return STEP_FAILED
                self.io.consume(end + 4 - self.io.rpos)
                self.scan = 0
                if not self._begin_body():
                    return STEP_FAILED
                if self.state == _ST_HEAD:
                    return self._finish_request()
            elif self.state == _ST_BODY:
                var k = min(self.remaining, self.io.unread())
                if k > 0:
                    append_bytes(
                        self.req.body,
                        Span(self.io.rbuf)[self.io.rpos : self.io.rpos + k],
                    )
                    self.io.consume(k)
                    self.remaining -= k
                if self.remaining > 0:
                    return STEP_NEED
                return self._finish_request()
            elif self.state == _ST_CHUNK_SIZE:
                var le = self._find_crlf(self.io.rpos)
                if le < 0:
                    if self.io.unread() > 4096:
                        self.fail(400, "bad chunk size")
                        return STEP_FAILED
                    return STEP_NEED
                var n = 0
                var digits = 0
                var i = self.io.rpos
                while i < le:
                    var h = _hex_val(self.io.rbuf[i])
                    if h < 0:
                        break
                    n = n * 16 + h
                    digits += 1
                    if digits > 12:
                        self.fail(400, "bad chunk size")
                        return STEP_FAILED
                    i += 1
                if digits == 0 or (
                    i < le and self.io.rbuf[i] != 59 and not _is_ws(self.io.rbuf[i])
                ):
                    self.fail(400, "bad chunk size")
                    return STEP_FAILED
                self.io.consume(le + 2 - self.io.rpos)
                if n == 0:
                    self.state = _ST_TRAILERS
                    self.remaining = 0
                else:
                    self.body_total += n
                    if self.body_total > self.cfg.max_body_bytes:
                        self.fail(413, "request body too large")
                        return STEP_FAILED
                    self.remaining = n
                    self.state = _ST_CHUNK_DATA
            elif self.state == _ST_CHUNK_DATA:
                var k = min(self.remaining, self.io.unread())
                if k > 0:
                    append_bytes(
                        self.req.body,
                        Span(self.io.rbuf)[self.io.rpos : self.io.rpos + k],
                    )
                    self.io.consume(k)
                    self.remaining -= k
                if self.remaining > 0:
                    return STEP_NEED
                self.state = _ST_CHUNK_CRLF
            elif self.state == _ST_CHUNK_CRLF:
                if self.io.unread() < 2:
                    return STEP_NEED
                if (
                    self.io.rbuf[self.io.rpos] != 13
                    or self.io.rbuf[self.io.rpos + 1] != 10
                ):
                    self.fail(400, "bad chunk terminator")
                    return STEP_FAILED
                self.io.consume(2)
                self.state = _ST_CHUNK_SIZE
            elif self.state == _ST_TRAILERS:
                var le = self._find_crlf(self.io.rpos)
                if le < 0:
                    if self.io.unread() > self.cfg.max_header_bytes:
                        self.fail(431, "trailers too large")
                        return STEP_FAILED
                    return STEP_NEED
                var empty = le == self.io.rpos
                # SEC-003: cap the total trailer size (remaining is unused here)
                self.remaining += le + 2 - self.io.rpos
                if self.remaining > self.cfg.max_header_bytes:
                    self.fail(431, "trailers too large")
                    return STEP_FAILED
                self.io.consume(le + 2 - self.io.rpos)
                if empty:
                    return self._finish_request()
            else:
                return STEP_FAILED

    def wants_keep_alive(self) -> Bool:
        var c = self.req.header("connection")
        if _has_token(c, "close"):
            return False
        if self.req.minor == 0:
            return _has_token(c, "keep-alive")
        return True

    def send_response(mut self, mut resp: HttpResponse, extra_close: Bool):
        self.served += 1
        var keep = self.wants_keep_alive() and not resp.close and not extra_close
        if (
            self.cfg.max_requests_per_conn > 0
            and self.served >= self.cfg.max_requests_per_conn
        ):
            keep = False
        var is_head = self.req.method == "HEAD"
        var no_body = resp.status == 204 or resp.status == 304 or resp.status < 200
        var gz = False
        if (
            resp.gzip
            and len(resp.body) >= 256
            and not no_body
            and _has_token(self.req.header("accept-encoding"), "gzip")
        ):
            try:
                var z = gzip_compress(Span(resp.body))
                resp.body = z^
                gz = True
            except:
                gz = False
        var o = (
            String("HTTP/1.1 ")
            + String(resp.status)
            + " "
            + reason_phrase(resp.status)
            + "\r\n"
        )
        for i in range(len(resp.headers)):
            var n = resp.headers[i].name
            if n == "content-length" or n == "connection" or n == "transfer-encoding":
                continue
            o += resp.headers[i].name + ": " + resp.headers[i].value + "\r\n"
        if gz:
            o += "content-encoding: gzip\r\nvary: accept-encoding\r\n"
        if not no_body:
            o += "content-length: " + String(len(resp.body)) + "\r\n"
        if not keep:
            o += "connection: close\r\n"
        elif self.req.minor == 0:
            o += "connection: keep-alive\r\n"
        o += "\r\n"
        append_str(self.io.wbuf, o)
        if not is_head and not no_body:
            append_bytes(self.io.wbuf, Span(resp.body))
        if not keep:
            self.io.close_after_flush = True
            self.state = _ST_FAILED
        self.req_started = 0


struct HttpServer[H: HttpHandler](Movable):
    var handler: Self.H
    var cfg: HttpConfig
    var listen_fd: Int
    var tls: TlsCtx
    var conns: List[H1Conn]
    var stopping: Bool
    var accepted: Int
    var rejected: Int
    var evicted: Int
    var requests: Int
    var timeouts: Int

    def __init__(
        out self,
        var handler: Self.H,
        host: String,
        port: Int,
        cfg: HttpConfig = HttpConfig(),
    ) raises:
        self.handler = handler^
        self.cfg = cfg.copy()
        self.tls = TlsCtx()
        self.listen_fd = tcp_listen(host, port)
        self.conns = List[H1Conn]()
        self.stopping = False
        self.accepted = 0
        self.rejected = 0
        self.evicted = 0
        self.requests = 0
        self.timeouts = 0

    def __init__(
        out self,
        var handler: Self.H,
        host: String,
        port: Int,
        var tls: TlsCtx,
        cfg: HttpConfig = HttpConfig(),
    ) raises:
        self.handler = handler^
        self.cfg = cfg.copy()
        self.tls = tls^
        self.listen_fd = tcp_listen(host, port)
        self.conns = List[H1Conn]()
        self.stopping = False
        self.accepted = 0
        self.rejected = 0
        self.evicted = 0
        self.requests = 0
        self.timeouts = 0

    def port(self) -> Int:
        return bound_port(self.listen_fd)

    def conn_count(self) -> Int:
        return len(self.conns)

    # ---- multiplexing interface ----------------------------------------

    def fds(self, mut out: List[PollFd]):
        """Append the descriptors (and interest) this server wants polled."""
        if self.listen_fd >= 0:
            out.append(PollFd(self.listen_fd, POLLIN))
        for i in range(len(self.conns)):
            var ev = self.conns[i].io.events()
            if ev != 0:
                out.append(PollFd(self.conns[i].io.fd, ev))

    def has_pending(self) -> Bool:
        """True when service() has work even without poll events."""
        for i in range(len(self.conns)):
            if self.conns[i].io.has_backlog():
                return True
        return False

    def next_timeout_ms(self) -> Int:
        """Max time the loop may sleep in poll before service() must run."""
        if self.has_pending():
            return 0
        if len(self.conns) == 0:
            return -1
        return 100

    def _idlest_conn(self) -> Int:
        """Longest-idle connection that never sent a request byte, or -1."""
        var best = -1
        var best_t = 0
        for i in range(len(self.conns)):
            ref c = self.conns[i]
            # only connections that never completed a request (half-open,
            # silent): a keep-alive client that has been served is kept
            if (
                c.served > 0
                or c.req_started > 0
                or c.io.pending_write() > 0
                or c.io.handshaking
            ):
                continue
            if best < 0 or c.io.last_active < best_t:
                best = i
                best_t = c.io.last_active
        return best

    def _accept_all(mut self, mut n_polled: Int) raises:
        for _ in range(256):
            var fd = accept_fd(self.listen_fd)
            if fd < 0:
                return
            if len(self.conns) >= self.cfg.max_conns and not self.stopping:
                # At the limit: evict the longest-idle connection that never
                # sent a request (half-open) rather than refusing a new client.
                var victim = self._idlest_conn()
                if victim >= 0:
                    self.evicted += 1
                    if victim < n_polled:
                        n_polled -= 1
                    self.conns[victim].io.close()
                    _ = self.conns.pop(victim)
            if len(self.conns) >= self.cfg.max_conns or self.stopping:
                self.rejected += 1
                close_fd(fd)
                continue
            self.accepted += 1
            self.conns.append(H1Conn(ConnIO(fd, self.tls), self.cfg))

    def _drive(mut self, i: Int) raises -> Bool:
        """Parse and answer requests. True when blocked on output (not input)."""
        while True:
            if self.conns[i].io.pending_write() > self.cfg.max_wbuf:
                return True
            if self.conns[i].io.dead or self.conns[i].io.close_after_flush:
                return False
            var st = self.conns[i].step()
            if st != STEP_REQUEST:
                return False
            var resp = HttpResponse()
            var req = HttpRequest()
            swap(req, self.conns[i].req)
            self.requests += 1
            var failed = False
            try:
                self.handler.handle(req, resp)
            except e:
                failed = True
                resp = HttpResponse()
                resp.status = 500
                resp.set_text("handler error: " + String(e))
                resp.set_header("content-type", "text/plain")
            swap(req, self.conns[i].req)
            budget_release(self.cfg.budget_addr, self.conns[i].reserved)
            self.conns[i].reserved = 0
            self.conns[i].send_response(resp, failed or self.stopping)

    def _service_conn(mut self, i: Int, rev: Int) raises:
        if (rev & (POLLERR | POLLNVAL)) != 0:
            self.conns[i].io.dead = True
            return
        if (
            self.conns[i].io.handshaking
            or (rev & (POLLIN | POLLHUP)) != 0
            or self.conns[i].io.has_backlog()
        ):
            self.conns[i].io.pump_read()
        for _ in range(8):
            var blocked = self._drive(i)
            var before = self.conns[i].io.pending_write()
            self.conns[i].io.pump_write()
            if not blocked or self.conns[i].io.pending_write() >= before:
                break

    def _expire(mut self, i: Int, now: Int):
        ref c = self.conns[i]
        if c.io.dead or c.io.close_after_flush:
            if now - c.io.last_active > 5000:
                c.io.dead = True  # peer not reading our final bytes
            return
        if now - c.io.last_active > self.cfg.idle_timeout_ms:
            self.timeouts += 1
            if c.req_started > 0 and c.state != _ST_FAILED:
                c.fail(408, "request timeout")
            else:
                c.io.dead = True
            return
        if c.req_started > 0 and now - c.req_started > self.cfg.request_timeout_ms:
            self.timeouts += 1
            c.fail(408, "request timeout")

    def service(mut self, ready: List[PollFd]) raises:
        """Handle the events in `ready` (a shared poll list) and run timers."""
        # See GrpcServer.service: fds accepted this turn may reuse the number of
        # a connection closed by another server, so they get no stale revents.
        var n_polled = len(self.conns)
        if self.listen_fd >= 0 and (ready_events(ready, self.listen_fd) & POLLIN) != 0:
            self._accept_all(n_polled)
        var now = now_ms()
        var rmap = ready_map(ready)
        var i = 0
        var visited = 0
        while i < len(self.conns):
            var rev = rmap.get(self.conns[i].io.fd, 0) if visited < n_polled else 0
            visited += 1
            self._expire(i, now)
            if (
                rev != 0
                or self.conns[i].io.has_backlog()
                or self.conns[i].io.close_after_flush
            ):
                self._service_conn(i, rev)
            elif self.conns[i].io.pending_write() > 0:
                self.conns[i].io.pump_write()
            ref c = self.conns[i]
            var done = c.io.dead
            if not done and c.io.close_after_flush and c.io.pending_write() == 0:
                done = True
            if not done and c.io.eof and c.io.pending_write() == 0:
                # peer finished sending and everything parsed was answered
                done = True
            if done:
                self.conns[i].io.close()
                _ = self.conns.pop(i)
            else:
                i += 1

    def run_once(mut self, timeout_ms: Int = 50) raises:
        var fds = List[PollFd]()
        self.fds(fds)
        var t = timeout_ms
        if self.has_pending():
            t = 0
        _ = poll_fds(fds, t)
        self.service(fds)

    def run_until(mut self, stop_file: String = "", max_ms: Int = 60000) raises -> Bool:
        """Serve until `stop_file` exists or `self.stopping` (True), or
        `max_ms` elapse (False)."""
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
            self.conns[i].io.close()
        self.conns = List[H1Conn]()
        self.tls.close()
