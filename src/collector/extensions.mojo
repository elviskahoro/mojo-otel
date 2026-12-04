"""Extensions (COL-100..COL-109, COL-1100..COL-1219): HTTP extensions on the
shared poll loop.

`health_check`: `GET <path>` answers 200 `{"status":"Server available",...}`;
    settings: `endpoint` (0.0.0.0:13133), `path` (/), `response_body`
    (`{healthy, unhealthy}` or one string), `check_collector_pipeline`
    (`enabled`, `interval` 5m, `exporter_failure_threshold` 5): 503
    `Server not available` while more than `threshold` exporter delivery
    attempts failed within `interval`.
`zpages`: `endpoint` (127.0.0.1:55679); `/debug/servicez`, `/debug/pipelinez`,
    `/debug/extensionz` (HTML tables, JSON with `?format=json` or
    `Accept: application/json`) and `/debug/runtime` (pid, RSS, fds, uptime).
Self metrics (Prometheus text at /metrics, `service.telemetry.metrics`) are
served by the same server type: see telemetry.mojo."""

from std.ffi import external_call
from std.os import listdir
from std.utils import Variant

from mojo_otel.collector.config import ComponentDef, Kind
from mojo_otel.collector.engine import Engine
from mojo_otel.collector.netrecv import split_endpoint
from mojo_otel.collector.tellog import COLLECTOR_NAME, COLLECTOR_VERSION
from mojo_otel.collector.telemetry import process_cpu_seconds, process_rss_bytes, render_metrics
from mojo_otel.collector.util import find_at, lower, mono_ms
from mojo_otel.collector.yaml import Node
from mojo_otel.otlp.json import json_string
from mojo_otel.server.http1 import HttpConfig, HttpHandler, HttpRequest, HttpResponse, HttpServer
from mojo_otel.server.sock import PollFd

comptime MODE_HEALTH = 0
comptime MODE_METRICS = 1
comptime MODE_ZPAGES = 2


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
    return "<!DOCTYPE html><html><head><title>" + _esc(title) + "</title></head><body><h1>" + _esc(title) + "</h1>" + body + "</body></html>"


def _fd_count() -> Int:
    try:
        return len(listdir("/proc/self/fd"))
    except:
        pass
    try:
        return len(listdir("/dev/fd"))  # macOS
    except:
        return -1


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
        elif self.mode == MODE_METRICS:
            if req.path != "/metrics":
                resp.status = 404
                resp.set_text("not found")
                return
            resp.set_header("content-type", "text/plain; version=0.0.4; charset=utf-8")
            resp.set_text(render_metrics(_engine(self.engine_addr), self.level, self.started_ms))
        else:
            self._zpages(req, resp)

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
                resp.set_text('{"status":"Server not available","exporter_failures":' + String(fails) + "}")
            return
        resp.status = 200
        resp.set_header("content-type", "application/json")
        if self.healthy_body != "":
            resp.set_text(self.healthy_body)
        else:
            resp.set_text('{"status":"Server available","uptime_ms":' + String(mono_ms() - self.started_ms) + "}")

    def _zpages(self, req: HttpRequest, mut resp: HttpResponse) raises:
        var want_json = find_at(req.query, "format=json") >= 0 or find_at(lower(req.header("accept")), "application/json") >= 0
        var e = _engine(self.engine_addr)
        var up = mono_ms() - self.started_ms
        if req.path == "/debug/servicez":
            var comps = List[List[String]]()
            var j = String('{"version":' + json_string(COLLECTOR_VERSION) + ',"name":' + json_string(COLLECTOR_NAME) + ',"uptime_ms":' + String(up))
            j += ',"pipelines":['
            for p in range(len(e[].pipelines)):
                j += ("," if p > 0 else "") + json_string(e[].pipelines[p].id)
                var row = List[String]()
                row.append(e[].pipelines[p].id)
                var rs = String("")
                for k in range(len(e[].pipelines[p].receivers)):
                    rs += (", " if k > 0 else "") + e[].metrics.stats[e[].rx_stats[e[].pipelines[p].receivers[k]]].id
                row.append(rs)
                var ps = String("")
                for k in range(len(e[].pipelines[p].proc_stats)):
                    ps += (", " if k > 0 else "") + e[].metrics.stats[e[].pipelines[p].proc_stats[k]].id
                row.append(ps)
                var xs = String("")
                for k in range(len(e[].pipelines[p].exporters)):
                    xs += (", " if k > 0 else "") + e[].exporters[e[].pipelines[p].exporters[k]].id
                row.append(xs)
                comps.append(row^)
            j += "]}"
            if want_json:
                resp.set_header("content-type", "application/json")
                resp.set_text(j)
                return
            var body = "<p>" + _esc(COLLECTOR_NAME) + " " + _esc(COLLECTOR_VERSION) + ", uptime " + String(up // 1000) + "s</p>"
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
                j += ("," if p > 0 else "") + '{"id":' + json_string(pl.id) + ',"signal":"' + ("logs" if pl.signal == 0 else ("traces" if pl.signal == 1 else "metrics")) + '"'
                j += ',"receivers":['
                for k in range(len(pl.receivers)):
                    ref st = e[].metrics.stats[e[].rx_stats[pl.receivers[k]]]
                    j += ("," if k > 0 else "") + '{"id":' + json_string(st.id) + ',"accepted":' + String(st.accepted) + ',"refused":' + String(st.refused) + "}"
                    var r = List[String]()
                    r.append(pl.id)
                    r.append("receiver")
                    r.append(st.id)
                    r.append("accepted " + String(st.accepted) + ", refused " + String(st.refused))
                    rows.append(r^)
                j += '],"processors":['
                for k in range(len(pl.proc_stats)):
                    ref st = e[].metrics.stats[pl.proc_stats[k]]
                    j += ("," if k > 0 else "") + '{"id":' + json_string(st.id) + ',"accepted":' + String(st.accepted) + ',"refused":' + String(st.refused) + "}"
                    var r = List[String]()
                    r.append(pl.id)
                    r.append("processor")
                    r.append(st.id)
                    r.append("accepted " + String(st.accepted) + ", refused " + String(st.refused))
                    rows.append(r^)
                j += '],"exporters":['
                for k in range(len(pl.exporters)):
                    ref sl = e[].exporters[pl.exporters[k]]
                    ref st = e[].metrics.stats[sl.stat]
                    j += ("," if k > 0 else "") + '{"id":' + json_string(sl.id) + ',"accepted":' + String(st.accepted) + ',"sent":' + String(st.sent) + ',"failed":' + String(st.failed)
                    j += ',"refused":' + String(st.refused) + ',"queue_size":' + String(len(sl.queue)) + ',"queue_capacity":' + String(sl.queue_size if sl.queue_enabled else 0) + "}"
                    var r = List[String]()
                    r.append(pl.id)
                    r.append("exporter")
                    r.append(sl.id)
                    r.append("sent " + String(st.sent) + ", failed " + String(st.failed) + ", queue " + String(len(sl.queue)) + "/" + String(sl.queue_size if sl.queue_enabled else 0))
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
            var j = '{"pid":' + String(Int(external_pid())) + ',"rss_bytes":' + String(process_rss_bytes()) + ',"cpu_seconds":' + String(process_cpu_seconds())
            j += ',"open_fds":' + String(_fd_count()) + ',"uptime_ms":' + String(up) + ',"version":' + json_string(COLLECTOR_VERSION) + "}"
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

    def __init__(out self, host: String, port: Int, path: String):
        self.host = host
        self.port = port
        self.path = path
        self.mode = MODE_HEALTH
        self.level = 2
        self.settings = Node()
        self.engine_addr = 0
        self.srv = List[HttpServer[ExtHandler]]()

    @staticmethod
    def from_config(n: Node) raises -> HealthCheck:
        var hp = split_endpoint(n.str_("endpoint", "0.0.0.0:13133"), "0.0.0.0", 13133)
        var h = HealthCheck(hp[0], hp[1], n.str_("path", "/"))
        h.settings = n.copy()
        var cp = n.get("check_collector_pipeline")
        if cp.bool_("enabled", False):
            if cp.dur_ms("interval", 300000) <= 0:
                raise Error("health_check: check_collector_pipeline.interval must be > 0")
            if cp.int_("exporter_failure_threshold", 5) < 0:
                raise Error("health_check: exporter_failure_threshold must be >= 0")
        return h^

    @staticmethod
    def zpages(n: Node) raises -> HealthCheck:
        var hp = split_endpoint(n.str_("endpoint", "127.0.0.1:55679"), "127.0.0.1", 55679)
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
        var what = "health_check" if self.mode == MODE_HEALTH else ("zpages" if self.mode == MODE_ZPAGES else "telemetry metrics")
        try:
            self.srv.append(HttpServer[ExtHandler](h^, self.host, self.port))
        except e:
            raise Error(what + ": cannot listen on " + self.host + ":" + String(self.port) + ": " + String(e))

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
    except e:
        raise Error("extension '" + d.id + "': " + String(e))
    raise Error("extension '" + d.id + "': unknown type '" + d.type_name + "'")
