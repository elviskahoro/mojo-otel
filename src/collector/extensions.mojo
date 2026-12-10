"""Extensions (COL-100..COL-109, COL-1100..COL-1219): HTTP extensions on the
shared poll loop.

`health_check`: `GET <path>` answers 200 `{"status":"Server available",...}`;
    settings: `endpoint` (127.0.0.1:13133; localhost since the real collector v0.104), `path` (/), `response_body`
    (`{healthy, unhealthy}` or one string), `check_collector_pipeline`
    (`enabled`, `interval` 5m, `exporter_failure_threshold` 5): 503
    `Server not available` while more than `threshold` exporter delivery
    attempts failed within `interval`.
`zpages`: `endpoint` (127.0.0.1:55679); `/debug/servicez`, `/debug/pipelinez`,
    `/debug/extensionz` (HTML tables, JSON with `?format=json` or
    `Accept: application/json`) and `/debug/runtime` (pid, RSS, fds, uptime).
`http_forwarder`: `ingress: {endpoint (localhost:6060), tls: {cert_file, key_file},
    max_request_body_size (20 MiB)}`, `egress: {endpoint (required, http[s]://host:port;
    its path is ignored as in the Collector), headers (set on every forwarded request),
    timeout (10s), tls: {ca_file, insecure_skip_verify}}`. Each ingress request goes to
    the egress origin with the same method, path, raw query, headers (hop-by-hop ones
    stripped, `Via` set) and body; the upstream status, headers and body come back,
    502 with the error text when the upstream cannot be reached. See docs/collector.md.
Self metrics (Prometheus text at /metrics, `service.telemetry.metrics`) are
served by the same server type: see telemetry.mojo."""

from std.ffi import external_call
from std.os import listdir
from std.utils import Variant

from mojo_otel.collector.config import ComponentDef, Kind
from mojo_otel.collector.engine import Engine
from mojo_otel.collector.netrecv import split_endpoint
from mojo_otel.collector.tellog import COLLECTOR_NAME, COLLECTOR_VERSION
from mojo_otel.collector.telemetry import (
    process_cpu_seconds,
    process_rss_bytes,
    render_metrics,
)
from mojo_otel.collector.util import (
    find_at,
    lower,
    mono_ms,
    split_on,
    starts_with,
    sub,
    trim,
)
from mojo_otel.collector.yaml import Node
from mojo_otel.otlp.json import json_string
from mojo_otel.http.client import HttpClient
from mojo_otel.server.tls import ALPN_HTTP1, TlsCtx
from mojo_otel.server.http1 import (
    HttpConfig,
    HttpHandler,
    HttpRequest,
    HttpResponse,
    HttpServer,
)
from mojo_otel.server.sock import PollFd

comptime MODE_HEALTH = 0
comptime MODE_METRICS = 1
comptime MODE_ZPAGES = 2
comptime MODE_FORWARD = 3


def _engine(addr: Int) -> Pointer[Engine, MutAnyOrigin]:
    return Pointer[Engine, MutAnyOrigin](unsafe_from_address=addr)


def _esc(s: String) -> String:
    var o = String("")
    for c in s.as_bytes():
        if c == 60:
            o += "&lt;"
        elif c == 62:
            o += "&gt;"
        elif c == 38:
            o += "&amp;"
        else:
            o += chr(Int(c))
    return o


def _table(title: String, heads: List[String], rows: List[List[String]]) -> String:
    var h = "<h2>" + _esc(title) + "</h2><table border=1 cellpadding=4><tr>"
    for i in range(len(heads)):
        h += "<th>" + _esc(heads[i]) + "</th>"
    h += "</tr>"
    for r in range(len(rows)):
        h += "<tr>"
        for c in range(len(rows[r])):
            h += "<td>" + _esc(rows[r][c]) + "</td>"
        h += "</tr>"
    return h + "</table>"


def _page(title: String, body: String) -> String:
    return (
        "<!DOCTYPE html><html><head><title>"
        + _esc(title)
        + "</title></head><body><h1>"
        + _esc(title)
        + "</h1>"
        + body
        + "</body></html>"
    )


def _fd_count() -> Int:
    try:
        return len(listdir("/proc/self/fd"))
    except:
        pass
    try:
        return len(listdir("/dev/fd"))  # macOS
    except:
        return -1


def _hop_by_hop(n: String) -> Bool:
    """Per-connection headers a proxy must not forward (RFC 9110 7.6.1)."""
    return (
        n == "connection"
        or n == "keep-alive"
        or n == "proxy-authenticate"
        or n == "proxy-authorization"
        or n == "proxy-connection"
        or n == "te"
        or n == "trailer"
        or n == "transfer-encoding"
        or n == "upgrade"
    )


def _origin(url: String) -> String:
    var sch = find_at(url, "://") + 3
    var slash = find_at(url, "/", sch)
    return url if slash < 0 else sub(url, 0, slash)


def _redact_url(url: String) -> String:
    """SEC-102: `scheme://user:pass@host/..` -> `scheme://REDACTED@host/..`, so error
    bodies never echo credentials configured as userinfo in the egress endpoint."""
    var sch = find_at(url, "://")
    if sch < 0:
        return url
    var start = sch + 3
    var slash = find_at(url, "/", start)
    var auth_end = url.byte_length() if slash < 0 else slash
    var at = -1
    for i in range(start, auth_end):
        if url.as_bytes()[i] == 64:
            at = i
    if at < 0:
        return url
    return sub(url, 0, start) + "REDACTED" + sub(url, at, url.byte_length())


def _is_downgrade(prev: String, nxt: String) -> Bool:
    """SEC-102: a redirect from https to http."""
    return starts_with(lower(prev), "https://") and starts_with(lower(nxt), "http://")


def _resolve(base: String, loc: String) -> String:
    """`loc` (a Location header) against the URL `base`."""
    if starts_with(loc, "http://") or starts_with(loc, "https://"):
        return loc
    var o = _origin(base)
    if starts_with(loc, "//"):
        return sub(o, 0, find_at(o, ":") + 1) + loc
    if starts_with(loc, "/"):
        return o + loc
    var path = sub(base, o.byte_length(), base.byte_length())
    var q = find_at(path, "?")
    if q >= 0:
        path = sub(path, 0, q)
    var last = path.byte_length()
    while last > 0 and path.as_bytes()[last - 1] != 47:
        last -= 1
    return o + sub(path, 0, last if last > 0 else 0) + (loc if last > 0 else "/" + loc)


def _drop(lines: List[String], name: String) -> List[String]:
    var out = List[String]()
    for l in lines:
        if not starts_with(lower(l), name + ":"):
            out.append(l)
    return out^


struct ExtHandler(HttpHandler):
    var mode: Int
    var path: String
    var engine_addr: Int
    var started_ms: Int
    var level: Int
    var healthy_body: String
    var unhealthy_body: String
    var check_pipeline: Bool
    var interval_ms: Int
    var threshold: Int
    var samples_t: List[Int]
    var samples_v: List[Int]
    # http_forwarder
    var client: HttpClient
    var egress: String  # scheme://host:port
    var set_names: List[String]  # configured egress headers (lowercase)
    var set_lines: List[String]  # "Name: value"

    def __init__(out self, mode: Int, path: String):
        self.mode = mode
        self.path = path
        self.engine_addr = 0
        self.started_ms = mono_ms()
        self.level = 2
        self.healthy_body = ""
        self.unhealthy_body = ""
        self.check_pipeline = False
        self.interval_ms = 300000
        self.threshold = 5
        self.samples_t = List[Int]()
        self.samples_v = List[Int]()
        self.client = HttpClient()
        self.egress = ""
        self.set_names = List[String]()
        self.set_lines = List[String]()

    def _attempt_failures(self) -> Int:
        var n = 0
        var e = _engine(self.engine_addr)
        for i in range(len(e[].exporters)):
            n += e[].metrics.stats[e[].exporters[i].stat].attempt_fail
        return n

    def sample(mut self, now: Int):
        """Record the cumulative exporter failure count (every loop turn)."""
        if not self.check_pipeline or self.engine_addr == 0:
            return
        self.samples_t.append(now)
        self.samples_v.append(self._attempt_failures())
        # keep one sample at or before the window start as the baseline
        while len(self.samples_t) > 2 and self.samples_t[1] <= now - self.interval_ms:
            _ = self.samples_t.pop(0)
            _ = self.samples_v.pop(0)

    def failures_in_window(self) -> Int:
        if len(self.samples_v) == 0:
            return 0
        return self.samples_v[len(self.samples_v) - 1] - self.samples_v[0]

    def handle(mut self, req: HttpRequest, mut resp: HttpResponse) raises:
        if self.mode == MODE_HEALTH:
            self._health(req, resp)
        elif self.mode == MODE_FORWARD:
            self._forward(req, resp)
        elif self.mode == MODE_METRICS:
            if req.path != "/metrics":
                resp.status = 404
                resp.set_text("not found")
                return
            resp.set_header("content-type", "text/plain; version=0.0.4; charset=utf-8")
            resp.set_text(
                render_metrics(_engine(self.engine_addr), self.level, self.started_ms)
            )
        else:
            self._zpages(req, resp)

    def _forward(mut self, req: HttpRequest, mut resp: HttpResponse) raises:
        var target = req.target
        if not starts_with(target, "/") or starts_with(target, "//"):
            # SEC-041: only origin-form targets are forwarded. `egress + "@h"` would
            # re-point the request at another host (userinfo), and absolute-form /
            # authority-form / `*` targets are not meaningful to relay.
            resp.status = 400
            resp.set_text("bad request target\n")
            return
        var url = self.egress + target
        var via = "HTTP/1.1 " + req.header("host")
        # headers named by Connection are hop-by-hop too
        var conn_tokens = List[String]()
        for t in split_on(req.header("connection"), 44):
            conn_tokens.append(lower(trim(t)))
        var out = List[String]()
        for i in range(len(req.headers)):
            var n = req.headers[i].name
            if (
                _hop_by_hop(n)
                or n == "host"
                or n == "content-length"
                or n == "via"
                or n == "expect"
            ):
                continue
            if n == "content-encoding" and req.was_gzip:
                continue  # the server already inflated the body
            var listed = False
            for t in conn_tokens:
                if t == n:
                    listed = True
            var overridden = False
            for k in self.set_names:
                if k == n:
                    overridden = True
            if listed or overridden:
                continue
            out.append(n + ": " + req.headers[i].value)
        for l in self.set_lines:
            out.append(l)
        out.append("via: " + via)
        try:
            var method = req.method
            var body = req.body.copy()
            var r = self.client.request(method, url, out, Span(body))
            var hops = 0
            while (
                r.status >= 301
                and r.status <= 308
                and r.status != 304
                and r.status != 305
                and r.status != 306
            ):
                var loc = r.header("location")
                if loc == "":
                    break
                hops += 1
                if hops > 10:
                    raise Error("stopped after 10 redirects")
                var prev = url
                url = _resolve(url, loc)
                if _is_downgrade(prev, url):
                    # SEC-102: never follow https -> http (credentials and bodies
                    # would travel in clear text, target chosen by the upstream)
                    raise Error("refusing redirect from https to http")
                if r.status != 307 and r.status != 308:
                    if method != "GET" and method != "HEAD":
                        method = "GET"
                    body = List[UInt8]()
                    out = _drop(out, "content-length")
                    out = _drop(out, "content-type")
                if _origin(url) != _origin(prev):
                    out = _drop(out, "authorization")
                    out = _drop(out, "www-authenticate")
                    out = _drop(out, "cookie")
                    out = _drop(out, "cookie2")
                out = _drop(out, "referer")
                out.append("referer: " + prev)
                r = self.client.request(method, url, out, Span(body))
            resp.status = r.status
            for h in r.headers:
                var c = find_at(h, ":")
                var n = lower(String(h[byte=:c]))
                if _hop_by_hop(n) or n == "content-length" or n == "via":
                    continue
                resp.set_header(n, trim(String(h[byte = c + 1 :])))
            resp.set_header("via", via)
            resp.body = r.body.copy()
        except e:
            resp.status = 502
            resp.set_header("content-type", "text/plain; charset=utf-8")
            resp.set_header("x-content-type-options", "nosniff")
            resp.set_text(
                req.method + ' "' + _redact_url(url) + '": ' + String(e) + "\n"
            )

    def _health(mut self, req: HttpRequest, mut resp: HttpResponse) raises:
        if req.path != self.path:
            resp.status = 404
            resp.set_text("not found")
            return
        var failing = False
        var fails = 0
        if self.check_pipeline and self.engine_addr != 0:
            self.sample(mono_ms())
            fails = self.failures_in_window()
            failing = fails > self.threshold
        if failing:
            resp.status = 503
            resp.set_header("content-type", "application/json")
            if self.unhealthy_body != "":
                resp.set_text(self.unhealthy_body)
            else:
                resp.set_text(
                    '{"status":"Server not available","exporter_failures":'
                    + String(fails)
                    + "}"
                )
            return
        resp.status = 200
        resp.set_header("content-type", "application/json")
        if self.healthy_body != "":
            resp.set_text(self.healthy_body)
        else:
            resp.set_text(
                '{"status":"Server available","uptime_ms":'
                + String(mono_ms() - self.started_ms)
                + "}"
            )

    def _zpages(self, req: HttpRequest, mut resp: HttpResponse) raises:
        var want_json = (
            find_at(req.query, "format=json") >= 0
            or find_at(lower(req.header("accept")), "application/json") >= 0
        )
        var e = _engine(self.engine_addr)
        var up = mono_ms() - self.started_ms
        if req.path == "/debug/servicez":
            var comps = List[List[String]]()
            var j = String(
                '{"version":'
                + json_string(COLLECTOR_VERSION)
                + ',"name":'
                + json_string(COLLECTOR_NAME)
                + ',"uptime_ms":'
                + String(up)
            )
            j += ',"pipelines":['
            for p in range(len(e[].pipelines)):
                j += ("," if p > 0 else "") + json_string(e[].pipelines[p].id)
                var row = List[String]()
                row.append(e[].pipelines[p].id)
                var rs = String("")
                for k in range(len(e[].pipelines[p].receivers)):
                    rs += (", " if k > 0 else "") + e[].metrics.stats[
                        e[].rx_stats[e[].pipelines[p].receivers[k]]
                    ].id
                row.append(rs)
                var ps = String("")
                for k in range(len(e[].pipelines[p].proc_stats)):
                    ps += (", " if k > 0 else "") + e[].metrics.stats[
                        e[].pipelines[p].proc_stats[k]
                    ].id
                row.append(ps)
                var xs = String("")
                for k in range(len(e[].pipelines[p].exporters)):
                    xs += (", " if k > 0 else "") + e[].exporters[
                        e[].pipelines[p].exporters[k]
                    ].id
                row.append(xs)
                comps.append(row^)
            j += "]}"
            if want_json:
                resp.set_header("content-type", "application/json")
                resp.set_text(j)
                return
            var body = (
                "<p>"
                + _esc(COLLECTOR_NAME)
                + " "
                + _esc(COLLECTOR_VERSION)
                + ", uptime "
                + String(up // 1000)
                + "s</p>"
            )
            var heads = List[String]()
            heads.append("Pipeline")
            heads.append("Receivers")
            heads.append("Processors")
            heads.append("Exporters")
            body += _table("Pipelines", heads, comps)
            resp.set_header("content-type", "text/html; charset=utf-8")
            resp.set_text(_page("Service " + COLLECTOR_NAME, body))
            return
        if req.path == "/debug/pipelinez":
            var j = String('{"pipelines":[')
            var rows = List[List[String]]()
            for p in range(len(e[].pipelines)):
                ref pl = e[].pipelines[p]
                j += (
                    ("," if p > 0 else "")
                    + '{"id":'
                    + json_string(pl.id)
                    + ',"signal":"'
                    + (
                        "logs" if pl.signal
                        == 0 else ("traces" if pl.signal == 1 else "metrics")
                    )
                    + '"'
                )
                j += ',"receivers":['
                for k in range(len(pl.receivers)):
                    ref st = e[].metrics.stats[e[].rx_stats[pl.receivers[k]]]
                    j += (
                        ("," if k > 0 else "")
                        + '{"id":'
                        + json_string(st.id)
                        + ',"accepted":'
                        + String(st.accepted)
                        + ',"refused":'
                        + String(st.refused)
                        + "}"
                    )
                    var r = List[String]()
                    r.append(pl.id)
                    r.append("receiver")
                    r.append(st.id)
                    r.append(
                        "accepted "
                        + String(st.accepted)
                        + ", refused "
                        + String(st.refused)
                    )
                    rows.append(r^)
                j += '],"processors":['
                for k in range(len(pl.proc_stats)):
                    ref st = e[].metrics.stats[pl.proc_stats[k]]
                    j += (
                        ("," if k > 0 else "")
                        + '{"id":'
                        + json_string(st.id)
                        + ',"accepted":'
                        + String(st.accepted)
                        + ',"refused":'
                        + String(st.refused)
                        + "}"
                    )
                    var r = List[String]()
                    r.append(pl.id)
                    r.append("processor")
                    r.append(st.id)
                    r.append(
                        "accepted "
                        + String(st.accepted)
                        + ", refused "
                        + String(st.refused)
                    )
                    rows.append(r^)
                j += '],"exporters":['
                for k in range(len(pl.exporters)):
                    ref sl = e[].exporters[pl.exporters[k]]
                    ref st = e[].metrics.stats[sl.stat]
                    j += (
                        ("," if k > 0 else "")
                        + '{"id":'
                        + json_string(sl.id)
                        + ',"accepted":'
                        + String(st.accepted)
                        + ',"sent":'
                        + String(st.sent)
                        + ',"failed":'
                        + String(st.failed)
                    )
                    j += (
                        ',"refused":'
                        + String(st.refused)
                        + ',"queue_size":'
                        + String(len(sl.queue))
                        + ',"queue_capacity":'
                        + String(sl.queue_size if sl.queue_enabled else 0)
                        + "}"
                    )
                    var r = List[String]()
                    r.append(pl.id)
                    r.append("exporter")
                    r.append(sl.id)
                    r.append(
                        "sent "
                        + String(st.sent)
                        + ", failed "
                        + String(st.failed)
                        + ", queue "
                        + String(len(sl.queue))
                        + "/"
                        + String(sl.queue_size if sl.queue_enabled else 0)
                    )
                    rows.append(r^)
                j += "]}"
            j += "]}"
            if want_json:
                resp.set_header("content-type", "application/json")
                resp.set_text(j)
                return
            var heads = List[String]()
            heads.append("Pipeline")
            heads.append("Kind")
            heads.append("Component")
            heads.append("Counters (items)")
            resp.set_header("content-type", "text/html; charset=utf-8")
            resp.set_text(_page("Pipelines", _table("Components", heads, rows)))
            return
        if req.path == "/debug/extensionz":
            var rows = List[List[String]]()
            var j = String('{"extensions":[')
            var first = True
            for i in range(len(e[].metrics.stats)):
                if e[].metrics.stats[i].kind == Kind.EXTENSION:
                    j += ("" if first else ",") + json_string(e[].metrics.stats[i].id)
                    first = False
                    var r = List[String]()
                    r.append(e[].metrics.stats[i].id)
                    rows.append(r^)
            j += "]}"
            if want_json:
                resp.set_header("content-type", "application/json")
                resp.set_text(j)
                return
            var heads = List[String]()
            heads.append("Extension")
            resp.set_header("content-type", "text/html; charset=utf-8")
            resp.set_text(_page("Extensions", _table("Extensions", heads, rows)))
            return
        if req.path == "/debug/runtime":
            var j = (
                '{"pid":'
                + String(Int(external_pid()))
                + ',"rss_bytes":'
                + String(process_rss_bytes())
                + ',"cpu_seconds":'
                + String(process_cpu_seconds())
            )
            j += (
                ',"open_fds":'
                + String(_fd_count())
                + ',"uptime_ms":'
                + String(up)
                + ',"version":'
                + json_string(COLLECTOR_VERSION)
                + "}"
            )
            if want_json:
                resp.set_header("content-type", "application/json")
                resp.set_text(j)
                return
            var rows = List[List[String]]()
            var r1 = List[String]()
            r1.append("rss_bytes")
            r1.append(String(process_rss_bytes()))
            rows.append(r1^)
            var r2 = List[String]()
            r2.append("open_fds")
            r2.append(String(_fd_count()))
            rows.append(r2^)
            var r3 = List[String]()
            r3.append("uptime_ms")
            r3.append(String(up))
            rows.append(r3^)
            var heads = List[String]()
            heads.append("Metric")
            heads.append("Value")
            resp.set_header("content-type", "text/html; charset=utf-8")
            resp.set_text(_page("Runtime", _table("Process", heads, rows)))
            return
        resp.status = 404
        resp.set_text("not found")


def external_pid() -> Int32:
    return external_call["getpid", Int32]()


struct HealthCheck(Movable):
    """The HTTP extension server (health_check, zpages, telemetry /metrics)."""

    var host: String
    var port: Int
    var path: String
    var mode: Int
    var level: Int
    var settings: Node
    var engine_addr: Int
    var srv: List[HttpServer[ExtHandler]]
    var cert: String
    var key: String
    var max_body: Int

    def __init__(out self, host: String, port: Int, path: String):
        self.host = host
        self.port = port
        self.path = path
        self.mode = MODE_HEALTH
        self.level = 2
        self.settings = Node()
        self.engine_addr = 0
        self.srv = List[HttpServer[ExtHandler]]()
        self.cert = ""
        self.key = ""
        self.max_body = 4194304

    @staticmethod
    def forwarder(n: Node) raises -> HealthCheck:
        var ing = n.get("ingress")
        var eg = n.get("egress")
        if eg.is_null() or eg.str_("endpoint") == "":
            raise Error("http_forwarder: egress.endpoint is required")
        var ep = eg.str_("endpoint")
        if not starts_with(ep, "http://") and not starts_with(ep, "https://"):
            raise Error(
                "http_forwarder: egress.endpoint must start with http:// or https://"
            )
        var hp = split_endpoint(
            ing.str_("endpoint", "localhost:6060"), "127.0.0.1", 6060
        )
        var h = HealthCheck(hp[0], hp[1], "")
        h.mode = MODE_FORWARD
        h.settings = n.copy()
        h.cert = ing.get("tls").str_("cert_file")
        h.key = ing.get("tls").str_("key_file")
        if (h.cert == "") != (h.key == ""):
            raise Error("http_forwarder: ingress.tls needs both cert_file and key_file")
        h.max_body = ing.int_("max_request_body_size", 20971520)
        if h.max_body <= 0:
            raise Error("http_forwarder: ingress.max_request_body_size must be > 0")
        if (
            eg.get("tls").str_("cert_file") != ""
            or eg.get("tls").str_("key_file") != ""
        ):
            raise Error(
                "http_forwarder: egress client certificates (tls.cert_file / key_file)"
                " are not supported"
            )
        if eg.dur_ms("timeout", 10000) <= 0:
            raise Error("http_forwarder: egress.timeout must be > 0")
        var hs = eg.get("headers")
        if not hs.is_null() and not hs.is_map():
            raise Error("http_forwarder: egress.headers must be a map")
        return h^

    @staticmethod
    def from_config(n: Node) raises -> HealthCheck:
        var hp = split_endpoint(
            n.str_("endpoint", "127.0.0.1:13133"), "127.0.0.1", 13133
        )
        var h = HealthCheck(hp[0], hp[1], n.str_("path", "/"))
        h.settings = n.copy()
        var cp = n.get("check_collector_pipeline")
        if cp.bool_("enabled", False):
            if cp.dur_ms("interval", 300000) <= 0:
                raise Error(
                    "health_check: check_collector_pipeline.interval must be > 0"
                )
            if cp.int_("exporter_failure_threshold", 5) < 0:
                raise Error("health_check: exporter_failure_threshold must be >= 0")
        return h^

    @staticmethod
    def zpages(n: Node) raises -> HealthCheck:
        var hp = split_endpoint(
            n.str_("endpoint", "127.0.0.1:55679"), "127.0.0.1", 55679
        )
        var h = HealthCheck(hp[0], hp[1], "")
        h.mode = MODE_ZPAGES
        return h^

    @staticmethod
    def metrics(host: String, port: Int, level: Int) -> HealthCheck:
        var h = HealthCheck(host, port, "/metrics")
        h.mode = MODE_METRICS
        h.level = level
        return h^

    def bind(mut self, engine_addr: Int):
        self.engine_addr = engine_addr

    def start(mut self, now_ms: Int) raises:
        var h = ExtHandler(self.mode, self.path)
        var cfg = HttpConfig()
        if self.mode == MODE_FORWARD:
            var eg = self.settings.get("egress")
            var ep = eg.str_("endpoint")
            var sch = find_at(ep, "://") + 3
            var slash = find_at(ep, "/", sch)
            var origin = ep if slash < 0 else sub(ep, 0, slash)
            h.egress = origin
            var secs = (eg.dur_ms("timeout", 10000) + 999) // 1000
            h.client = HttpClient(
                not eg.get("tls").bool_("insecure_skip_verify", False),
                eg.get("tls").str_("ca_file"),
                secs,
            )
            var hs = eg.get("headers")
            if hs.is_map():
                for i in range(hs.size()):
                    var k = hs.keys[i]
                    h.set_names.append(lower(k))
                    h.set_lines.append(k + ": " + hs.at(i).text)
            cfg.max_body_bytes = self.max_body
            cfg.max_decoded_bytes = max(self.max_body, 67108864)
        h.engine_addr = self.engine_addr
        h.level = self.level
        h.started_ms = now_ms
        if self.mode == MODE_HEALTH:
            var rb = self.settings.get("response_body")
            if rb.is_scalar():
                h.healthy_body = rb.text
                h.unhealthy_body = rb.text
            elif rb.is_map():
                h.healthy_body = rb.str_("healthy")
                h.unhealthy_body = rb.str_("unhealthy")
            var cp = self.settings.get("check_collector_pipeline")
            h.check_pipeline = cp.bool_("enabled", False)
            h.interval_ms = cp.dur_ms("interval", 300000)
            h.threshold = cp.int_("exporter_failure_threshold", 5)
        var what = "health_check" if self.mode == MODE_HEALTH else (
            "zpages" if self.mode == MODE_ZPAGES else "telemetry metrics"
        )
        if self.mode == MODE_FORWARD:
            what = "http_forwarder"
        try:
            if self.cert != "":
                self.srv.append(
                    HttpServer[ExtHandler](
                        h^,
                        self.host,
                        self.port,
                        TlsCtx(self.cert, self.key, ALPN_HTTP1),
                        cfg,
                    )
                )
            else:
                self.srv.append(HttpServer[ExtHandler](h^, self.host, self.port, cfg))
        except e:
            raise Error(
                what
                + ": cannot listen on "
                + self.host
                + ":"
                + String(self.port)
                + ": "
                + String(e)
            )

    def fds(self, mut out: List[PollFd]):
        for i in range(len(self.srv)):
            self.srv[i].fds(out)

    def service(mut self, ready: List[PollFd]) raises:
        for i in range(len(self.srv)):
            self.srv[i].handler.sample(mono_ms())
            self.srv[i].service(ready)

    def shutdown(mut self):
        for i in range(len(self.srv)):
            self.srv[i].close()
        self.srv = List[HttpServer[ExtHandler]]()


comptime ExtensionVariant = Variant[HealthCheck]


def build_extension(d: ComponentDef) raises -> ExtensionVariant:
    try:
        if d.type_name == "health_check":
            return ExtensionVariant(HealthCheck.from_config(d.settings))
        if d.type_name == "zpages":
            return ExtensionVariant(HealthCheck.zpages(d.settings))
        if d.type_name == "http_forwarder":
            return ExtensionVariant(HealthCheck.forwarder(d.settings))
    except e:
        raise Error("extension '" + d.id + "': " + String(e))
    raise Error("extension '" + d.id + "': unknown type '" + d.type_name + "'")
