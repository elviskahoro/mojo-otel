"""General-purpose HTTP client (issue #99): one call site over HTTP/1.1
and HTTP/2, picked per origin.

Placement decision (issue open question 1): this lives in `mojo_otel.http`
beside the OTLP client, sharing `net`/h2/TLS/zstd, rather than a new
`mojo-http` package. The OTLP `HttpClient` keeps its exact legacy
behaviour; `GeneralHttpClient` delegates HTTP/1.1 to it and HTTP/2 to
`H2Client.open_call` machinery.

Protocol choice per origin:
- TLS: ALPN offers `h2, http/1.1`; `h2` when negotiated, else HTTP/1.1
  (a fresh 1.1 connection; the probe connection is closed).
- Plaintext: HTTP/1.1, unless `ClientConfig.allow_h2c` (prior knowledge).

Errors raise `Error(String)` like the rest of the codebase; callers
classify them with `http_error_kind` (`HttpErrorKind`) instead of
matching message text. Cookies are the caller's job (open question 4).
Concurrency is the single-threaded cooperative model used everywhere
here: h2 multiplexes on one pooled connection, 1.1 uses the keep-alive
pool; there is no async API.
"""

from std.ffi import external_call
from std.time import monotonic

from mojo_otel.h2.client import H2Client
from mojo_otel.h2.hpack import Header
from mojo_otel.http.client import (
    HttpClient,
    HttpErrorKind,
    Response,
    ResponseStream,
    Url,
    classify_http_error,
    http_error_kind,
)
from mojo_otel.zlib import gzip_compress
from mojo_otel.zstd import zstd_compress


struct ClientConfig(Movable):
    var connect_timeout_secs: Int
    var read_timeout_secs: Int
    var deadline_secs: Int  # overall, 0 = none
    var max_redirects: Int
    var max_response_bytes: Int  # buffered cap, 0 = legacy/no cap
    var verify: Bool
    var ca_file: String
    var proxy: String  # "" = environment
    var use_env_proxy: Bool
    var keep_alive: Bool
    var allow_h2c: Bool  # plaintext prior-knowledge HTTP/2
    var prefer_h2: Bool
    var request_compression: String  # "", "gzip", or "zstd" (non-empty bodies)

    def __init__(
        out self,
        connect_timeout_secs: Int = 10,
        read_timeout_secs: Int = 30,
        deadline_secs: Int = 0,
        max_redirects: Int = 5,
        max_response_bytes: Int = 0,
        verify: Bool = True,
        ca_file: String = "",
        proxy: String = "",
        use_env_proxy: Bool = True,
        keep_alive: Bool = True,
        allow_h2c: Bool = False,
        prefer_h2: Bool = True,
        request_compression: String = "",
    ):
        self.connect_timeout_secs = connect_timeout_secs
        self.read_timeout_secs = read_timeout_secs
        self.deadline_secs = deadline_secs
        self.max_redirects = max_redirects
        self.max_response_bytes = max_response_bytes
        self.verify = verify
        self.ca_file = ca_file
        self.proxy = proxy
        self.use_env_proxy = use_env_proxy
        self.keep_alive = keep_alive
        self.allow_h2c = allow_h2c
        self.prefer_h2 = prefer_h2
        self.request_compression = request_compression


struct HttpRequest(Movable):
    var method: String
    var url: String
    var headers: List[String]  # "name: value"
    var body: List[UInt8]

    def __init__(
        out self,
        method: String,
        url: String,
        var headers: List[String] = List[String](),
        var body: List[UInt8] = List[UInt8](),
    ):
        self.method = method
        self.url = url
        self.headers = headers^
        self.body = body^


struct HttpResponse(Movable):
    var status: Int
    var headers: List[String]  # "name: value", names lowercased
    var trailers: List[String]
    var body: List[UInt8]
    var http_version: String  # "1.1" | "2"

    def __init__(out self):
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


def _header_name(line: String) -> String:
    var c = line.find(":")
    if c:
        return String(line[byte = : c.value()]).strip().lower()
    return ""


def _header_value(line: String) -> String:
    var c = line.find(":")
    if c:
        var v = String(line[byte = c.value() + 1 :])
        return String(v.strip())
    return ""


def _is_redirect(status: Int) -> Bool:
    return status in (301, 302, 303, 307, 308)


def _is_idempotent(method: String) -> Bool:
    return method in ("GET", "HEAD", "PUT", "DELETE", "OPTIONS")


def http_origin(url: String) raises -> String:
    var u = Url(url)
    var scheme = String("https://") if u.tls else String("http://")
    return scheme + u.host + ":" + String(u.port)


def resolve_location(current_url: String, location: String) raises -> String:
    """Resolve a redirect `Location` (absolute, scheme-relative,
    absolute-path, or relative-path) against the current URL."""
    if location.startswith("http://") or location.startswith("https://"):
        return location
    var u = Url(current_url)
    var scheme = String("https://") if u.tls else String("http://")
    var authority = u.host + ":" + String(u.port)
    if location.startswith("//"):
        return scheme + String(location[byte=2:])
    if location.startswith("/"):
        return scheme + authority + location
    if location.startswith("?"):
        var q = u.path.find("?")
        var base = u.path if not q else String(u.path[byte = : q.value()])
        return scheme + authority + base + location
    var slash = u.path.rfind("/")
    var dir = String("/") if not slash else String(u.path[byte = : slash.value() + 1])
    var q2 = dir.find("?")
    if q2:
        var cut = String(dir[byte = : q2.value()])
        dir = cut^
    return scheme + authority + dir + location


def _sleep_ms(ms: Int):
    _ = external_call["usleep", Int32](UInt32(ms * 1000))


struct H2ResponseStream(Movable):
    """Streaming HTTP/2 response: `next_chunk` drains one stream with
    flow-control backpressure (see `H2Client.take_on`). Finish with
    `GeneralHttpClient.finish_h2_stream` to return the connection to
    the pool, or `cancel()` to RST_STREAM just this stream."""

    var h2s: List[H2Client]  # one element; popped when returned to the pool
    var slot: Int
    var status: Int
    var headers: List[String]
    var trailers: List[String]
    var done: Bool
    var cancelled: Bool
    var pool_key: String

    def __init__(
        out self,
        var h2: H2Client,
        slot: Int,
        status: Int,
        var headers: List[String],
        pool_key: String,
    ):
        self.h2s = List[H2Client]()
        self.h2s.append(h2^)
        self.slot = slot
        self.status = status
        self.headers = headers^
        self.trailers = List[String]()
        self.done = False
        self.cancelled = False
        self.pool_key = pool_key

    def header(self, name: String) -> String:
        var prefix = name.lower() + ":"
        for h in self.headers:
            if h.startswith(prefix):
                return String(h[byte = prefix.byte_length() :].strip())
        return ""

    def next_chunk(mut self, mut out: List[UInt8]) raises -> Bool:
        if self.cancelled or self.done:
            if self.cancelled:
                raise Error("http: cancelled")
            return False
        var got = self.h2s[0].take_on(self.slot, out)
        if not got:
            self.done = True
            var hs = self.h2s[0].streams[self.slot].trailers.copy()
            self.trailers = List[String]()
            for i in range(len(hs)):
                self.trailers.append(hs[i].name.lower() + ": " + hs[i].value)
        return got

    def cancel(mut self):
        self.h2s[0].cancel_on(self.slot)
        self.cancelled = True
        self.done = True


def _to_h2_headers(req: HttpRequest, u: Url) -> List[Header]:
    var hs = List[Header]()
    hs.append(Header(":method", req.method))
    hs.append(Header(":scheme", String("https") if u.tls else String("http")))
    hs.append(Header(":authority", u.host + ":" + String(u.port)))
    hs.append(Header(":path", u.path))
    for line in req.headers:
        var name = _header_name(line)
        if name.byte_length() == 0:
            continue
        if name in ("host", "connection", "transfer-encoding"):
            continue
        if name == "content-length":
            continue
        hs.append(Header(name, _header_value(line)))
    return hs^


def _from_h2_headers(hs: List[Header], mut status: Int) raises -> List[String]:
    var out = List[String]()
    for i in range(len(hs)):
        var h = hs[i].copy()
        if h.name == ":status":
            status = Int(h.value)
        elif not h.name.startswith(":"):
            out.append(h.name.lower() + ": " + h.value)
    return out^


def _retry_after_ms(resp: HttpResponse) -> Int:
    var v = resp.header("retry-after")
    if v.byte_length() == 0:
        return -1
    var t = v.strip()
    var n = 0
    var any = False
    for b in t.as_bytes():
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return -1
        n = n * 10 + Int(b - UInt8(ord("0")))
        any = True
    return n * 1000 if any else -1


struct GeneralHttpClient(Movable):
    """Unified HTTP/1.1 + HTTP/2 client with per-origin pooling."""

    var cfg: ClientConfig
    var h1: HttpClient
    var h2_keys: List[String]
    var h2_conns: List[H2Client]
    var h2_connects: Int

    def __init__(out self, var cfg: ClientConfig):
        var t = cfg.read_timeout_secs
        if t <= 0:
            t = cfg.connect_timeout_secs
        var verify = cfg.verify
        var ca_file = cfg.ca_file
        var keep_alive = cfg.keep_alive
        var proxy = cfg.proxy
        var use_env_proxy = cfg.use_env_proxy
        var max_resp = cfg.max_response_bytes
        self.cfg = cfg^
        self.h1 = HttpClient(
            verify=verify,
            ca_file=ca_file,
            timeout_secs=t,
            keep_alive=keep_alive,
            proxy=proxy,
            use_env_proxy=use_env_proxy,
            max_response_bytes=max_resp,
        )
        self.h2_keys = List[String]()
        self.h2_conns = List[H2Client]()
        self.h2_connects = 0

    def _deadline_ns(self) -> Int:
        if self.cfg.deadline_secs <= 0:
            return 0
        return Int(monotonic()) + self.cfg.deadline_secs * 1000000000

    def _h2_acquire(mut self, key: String, u: Url) raises -> H2Client:
        for i in range(len(self.h2_keys)):
            if self.h2_keys[i] == key:
                _ = self.h2_keys.pop(i)
                return self.h2_conns.pop(i)
        self.h2_connects += 1
        var t = self.cfg.read_timeout_secs
        if t <= 0:
            t = self.cfg.connect_timeout_secs
        return H2Client(
            u.host,
            u.port,
            use_tls=u.tls,
            verify=self.cfg.verify,
            ca_file=self.cfg.ca_file,
            timeout_secs=t,
            alpn_list="h2,http/1.1" if u.tls else "",
        )

    def _h2_release(mut self, key: String, var h2: H2Client):
        if self.cfg.keep_alive and not h2.goaway_received and not h2.closed:
            self.h2_keys.append(key)
            self.h2_conns.append(h2^)
        else:
            h2.close()

    def _h2_buffered(
        mut self, req: HttpRequest, u: Url, key: String
    ) raises -> HttpResponse:
        var h2 = self._h2_acquire(key, u)
        h2.deadline_ns = self._deadline_ns()
        try:
            var slot = h2.open_call(_to_h2_headers(req, u), len(req.body) == 0)
            if len(req.body) > 0:
                h2.send_on(slot, Span(req.body), True)
            while not h2.streams[slot].remote_closed:
                if h2.streams[slot].reset_code >= 0:
                    if h2.goaway_received:
                        raise Error("h2: connection closed by peer (GOAWAY)")
                    raise Error(
                        "h2: stream reset by peer (code "
                        + String(h2.streams[slot].reset_code)
                        + ")"
                    )
                h2.pump()
            if h2.streams[slot].reset_code >= 0 and not h2.streams[slot].got_headers:
                if h2.goaway_received:
                    raise Error("h2: connection closed by peer (GOAWAY)")
                raise Error(
                    "h2: stream reset by peer (code "
                    + String(h2.streams[slot].reset_code)
                    + ")"
                )
            var resp = HttpResponse()
            resp.http_version = "2"
            var st = 0
            resp.headers = _from_h2_headers(h2.streams[slot].resp_headers, st)
            resp.status = st
            var tst = 0
            resp.trailers = _from_h2_headers(h2.streams[slot].trailers, tst)
            var db = h2.streams[slot].data_buf.copy()
            resp.body = db^
            if (
                self.cfg.max_response_bytes > 0
                and len(resp.body) > self.cfg.max_response_bytes
            ):
                raise Error("http: response too large (exceeds configured cap)")
            h2.release_call(slot)
            self._h2_release(key, h2^)
            return resp^
        except e:
            h2.close()
            raise e^

    def _single(mut self, req: HttpRequest) raises -> HttpResponse:
        var u = Url(req.url)
        var key = http_origin(req.url)
        var body = req.body.copy()
        var headers = req.headers.copy()
        if self.cfg.request_compression.byte_length() > 0 and len(body) > 0:
            if self.cfg.request_compression == "gzip":
                body = gzip_compress(Span(body), 1)
            elif self.cfg.request_compression == "zstd":
                body = zstd_compress(Span(body), 3)
            else:
                raise Error(
                    "http: unsupported compression " + self.cfg.request_compression
                )
            headers.append("Content-Encoding: " + self.cfg.request_compression)
        var mapped = HttpRequest(req.method, req.url, headers^, body^)
        var want_h2 = self.cfg.prefer_h2 and (u.tls or self.cfg.allow_h2c)
        if want_h2:
            if u.tls:
                var probe = self._h2_acquire(key, u)
                if probe.negotiated_alpn() == "h2":
                    self._h2_release(key, probe^)
                    return self._h2_buffered(mapped, u, key)
                probe.close()
                # ALPN fallback: peer chose http/1.1 (or none).
            else:
                return self._h2_buffered(mapped, u, key)
        var r = self.h1.request(req.method, req.url, mapped.headers, Span(mapped.body))
        var resp = HttpResponse()
        resp.status = r.status
        resp.http_version = r.http_version
        resp.headers = r.headers.copy()
        resp.trailers = r.trailers.copy()
        resp.body = r.body.copy()
        return resp^

    def request(mut self, var req: HttpRequest) raises -> HttpResponse:
        """Buffered request with redirect following (cap from config;
        Authorization stripped on cross-origin hops)."""
        var hop = 0
        while True:
            var resp = self._single(req)
            if not _is_redirect(resp.status):
                return resp^
            var loc = resp.header("location")
            if loc.byte_length() == 0:
                return resp^
            if hop >= self.cfg.max_redirects:
                raise Error("http: too many redirects (redirect loop)")
            var next_url = resolve_location(req.url, loc)
            var same_origin = http_origin(next_url) == http_origin(req.url)
            var method = req.method
            var body = List[UInt8]()
            var drop_body = resp.status == 303 and method != "HEAD"
            if resp.status in (301, 302) and method == "POST":
                drop_body = True
            if not drop_body:
                body = req.body.copy()
            if drop_body:
                method = "GET"
            var headers = List[String]()
            for h in req.headers:
                var name = _header_name(h)
                if not same_origin and name == "authorization":
                    continue
                if drop_body and name in (
                    "content-length",
                    "content-type",
                    "content-encoding",
                    "transfer-encoding",
                ):
                    continue
                headers.append(h)
            req = HttpRequest(method, next_url, headers^, body^)
            hop += 1

    def request_with_retry(
        mut self, req: HttpRequest, max_retries: Int, base_backoff_ms: Int = 100
    ) raises -> HttpResponse:
        """`request` with opt-in retries: idempotent methods only, on
        connect/reset/timeout errors and 5xx responses, honouring
        `Retry-After` (delta-seconds) over exponential backoff."""
        var attempt = 0
        while True:
            try:
                var r = self.request(
                    HttpRequest(
                        req.method, req.url, req.headers.copy(), req.body.copy()
                    )
                )
                var retryable_status = r.status >= 500 and r.status < 600
                if not retryable_status or attempt >= max_retries:
                    return r^
                if not _is_idempotent(req.method):
                    return r^
                var wait = _retry_after_ms(r)
                if wait < 0:
                    wait = base_backoff_ms * (1 << attempt)
                _sleep_ms(wait)
                attempt += 1
                continue
            except e:
                var kind = classify_http_error(String(e))
                var retryable = kind in (
                    HttpErrorKind.CONNECT,
                    HttpErrorKind.RESET,
                    HttpErrorKind.TIMEOUT,
                )
                if (
                    not retryable
                    or attempt >= max_retries
                    or not _is_idempotent(req.method)
                ):
                    raise e^
                _sleep_ms(base_backoff_ms * (1 << attempt))
                attempt += 1

    def execute1(
        mut self,
        req: HttpRequest,
        chunked_upload: Bool = False,
        upload_chunks: List[List[UInt8]] = List[List[UInt8]](),
    ) raises -> ResponseStream:
        """Streaming HTTP/1.1 call: headers now, body via `next_chunk`.
        With `chunked_upload`, `upload_chunks` are framed and sent one by
        one instead of `req.body`."""
        return self.h1.execute(
            req.method,
            req.url,
            req.headers,
            Span(req.body),
            chunked_upload,
            upload_chunks,
            self.cfg.max_response_bytes,
            self._deadline_ns(),
        )

    def finish1(mut self, mut stream: ResponseStream):
        self.h1.recycle_stream(stream)

    def execute2(mut self, req: HttpRequest) raises -> H2ResponseStream:
        """Streaming HTTP/2 call (h2c plaintext or ALPN-negotiated TLS):
        headers now, body via `next_chunk` with bounded buffering."""
        var u = Url(req.url)
        var key = http_origin(req.url)
        var h2 = self._h2_acquire(key, u)
        if u.tls and h2.negotiated_alpn() != "h2":
            h2.close()
            raise Error("http: peer did not negotiate h2 over TLS")
        h2.bounded_recv = True
        h2.deadline_ns = self._deadline_ns()
        try:
            var slot = h2.open_call(_to_h2_headers(req, u), len(req.body) == 0)
            if len(req.body) > 0:
                h2.send_on(slot, Span(req.body), True)
            while not h2.streams[slot].got_headers:
                if h2.streams[slot].remote_closed:
                    break
                if h2.streams[slot].reset_code >= 0:
                    raise Error(
                        "h2: stream reset by peer (code "
                        + String(h2.streams[slot].reset_code)
                        + ")"
                    )
                h2.pump()
            var st = 0
            var headers = _from_h2_headers(h2.streams[slot].resp_headers, st)
            return H2ResponseStream(h2^, slot, st, headers^, key)
        except e:
            h2.close()
            raise e^

    def finish_h2_stream(mut self, mut stream: H2ResponseStream):
        """Return a drained h2 stream's connection to the pool (a
        cancelled/reset stream's connection is reused only if the
        stream was individually reset and the connection is healthy)."""
        stream.h2s[0].release_call(stream.slot)
        var key = stream.pool_key
        self._h2_release(key, stream.h2s.pop(0))

    def close(mut self):
        self.h1.close()
        for i in range(len(self.h2_conns)):
            self.h2_conns[i].close()
        self.h2_conns.clear()
        self.h2_keys.clear()

    def __deinit__(deinit self):
        self.h1.close()
        for i in range(len(self.h2_conns)):
            self.h2_conns[i].close()


struct SseEvent(Movable):
    var event: String  # "message" when the server sent no event field
    var data: String
    var id: String

    def __init__(out self, event: String, data: String, id: String):
        self.event = event
        self.data = data
        self.id = id


struct SseParser(Movable):
    """Incremental `text/event-stream` parser (issue #99 P2): feed raw
    chunks (from `ResponseStream.next_chunk` or `H2ResponseStream`
    alike) and collect dispatched events. Implements the common
    field rules: `data:` appends a line, `event:`/`id:` set fields,
    comments (`:`-prefixed) and unknown fields are ignored, a blank
    line dispatches. A trailing partial line stays buffered."""

    var buf: String
    var ev_type: String
    var data_lines: String
    var last_id: String
    var has_field: Bool

    def __init__(out self):
        self.buf = ""
        self.ev_type = ""
        self.data_lines = ""
        self.last_id = ""
        self.has_field = False

    def _dispatch(mut self, mut out: List[SseEvent]):
        if not self.has_field:
            return
        var data = self.data_lines
        if data.byte_length() > 0 and data[byte = data.byte_length() - 1] == "\n":
            var cut = String(data[byte = : data.byte_length() - 1])
            data = cut^
        var ev = self.ev_type
        if ev.byte_length() == 0:
            ev = "message"
        out.append(SseEvent(ev, data, self.last_id))
        self.ev_type = ""
        self.data_lines = ""
        self.has_field = False

    def feed(mut self, chunk: Span[UInt8, _], mut out: List[SseEvent]):
        var text = String(from_utf8_lossy=chunk)
        var merged = self.buf + text
        var start = 0
        var i = 0
        var n = merged.byte_length()
        while i < n:
            if merged[byte=i] == "\n":
                var line = String(merged[byte=start:i])
                if (
                    line.byte_length() > 0
                    and line[byte = line.byte_length() - 1] == "\r"
                ):
                    var cut2 = String(line[byte = : line.byte_length() - 1])
                    line = cut2^
                self._line(line, out)
                i += 1
                start = i
            else:
                i += 1
        var rest = String(merged[byte=start:])
        self.buf = rest^

    def _line(mut self, line: String, mut out: List[SseEvent]):
        if line.byte_length() == 0:
            self._dispatch(out)
            return
        if line.startswith(":"):
            return
        var colon = line.find(":")
        var name = line if not colon else String(line[byte = : colon.value()])
        var value = String()
        if colon:
            value = String(line[byte = colon.value() + 1 :])
            if value.startswith(" "):
                var trimmed = String(value[byte=1:])
                value = trimmed^
        if name == "data":
            self.data_lines += value + "\n"
            self.has_field = True
        elif name == "event":
            self.ev_type = value
            self.has_field = True
        elif name == "id":
            if not value.find("\x00"):
                self.last_id = value
                self.has_field = True
