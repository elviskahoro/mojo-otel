"""Exporters (COL-030..COL-039): debug, file, otlphttp, otelarrow, nop and the
`clickhouse` adapter.

Exporter contract (what a pending exporter must satisfy):

    consume(batch) raises   deliver the whole batch synchronously. Return normally
                            only if it was delivered; raise on failure. A failed
                            consume must leave no partial state: the pipeline
                            retries with the same batch (retry_on_failure).
    flush() raises          push out anything buffered internally
    shutdown() raises       flush and release connections

`ExporterVariant` is the tagged union the registry builds from the config.
"""

from std.utils import Variant

from mojo_otel.collector.batch import Batch, resource_same
from mojo_otel.collector.config import ComponentDef
from mojo_otel.collector.yaml import Node
from mojo_otel.clickhouse.exporter import ClickHouseExporter
from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.otlp.http_send import HttpSender
from mojo_otel.otlp.json import encode_log_groups
from mojo_otel.otlp.json_metrics import encode_metric_groups
from mojo_otel.otlp.json_traces import encode_trace_groups
from mojo_otel.otlp.proto_logs import encode_logs_request
from mojo_otel.otlp.proto_metrics import encode_metrics_request
from mojo_otel.otlp.proto_traces import encode_traces_request
from mojo_otel.sdk.types import Resource, Scope
from mojo_otel.collector.util import find_at, getenv_opt, starts_with, sub


trait Exporter(Movable):
    def consume(mut self, batch: Batch) raises:
        ...

    def flush(mut self) raises:
        ...

    def shutdown(mut self) raises:
        ...


def batch_json_lines(batch: Batch) -> List[String]:
    """One OTLP/JSON ExportXServiceRequest per signal present (the real file
    exporter's line format)."""
    var out = List[String]()
    if batch.log_count() > 0:
        out.append(encode_log_groups(batch.logs))
    if batch.span_count() > 0:
        out.append(encode_trace_groups(batch.spans))
    if batch.point_count() > 0:
        out.append(encode_metric_groups(batch.metrics))
    return out^


struct DebugExporter(Exporter):
    """`debug`: verbosity basic|normal print a one-line summary per batch,
    `detailed` also prints the OTLP/JSON. Output is also kept in `lines`."""

    var verbosity: String
    var quiet: Bool
    var lines: List[String]

    def __init__(out self, verbosity: String = "basic", quiet: Bool = False):
        self.verbosity = verbosity
        self.quiet = quiet
        self.lines = List[String]()

    @staticmethod
    def from_config(n: Node) raises -> DebugExporter:
        var v = n.str_("verbosity", "basic")
        if v != "basic" and v != "normal" and v != "detailed":
            raise Error("debug: verbosity must be basic, normal or detailed, got '" + v + "'")
        return DebugExporter(v)

    def _emit(mut self, s: String):
        # SOAK-001: `lines` kept every line ever printed (with `detailed`, every
        # batch's JSON): unbounded growth in a long-running collector. Keep the
        # most recent 256.
        if len(self.lines) >= 256:
            _ = self.lines.pop(0)
        self.lines.append(s)
        if not self.quiet:
            print(s)

    def consume(mut self, batch: Batch) raises:
        if batch.log_count() > 0:
            self._emit('Logs {"resource logs": ' + String(len(batch.logs)) + ', "log records": ' + String(batch.log_count()) + "}")
        if batch.span_count() > 0:
            self._emit('Traces {"resource spans": ' + String(len(batch.spans)) + ', "spans": ' + String(batch.span_count()) + "}")
        if batch.point_count() > 0:
            self._emit('Metrics {"resource metrics": ' + String(len(batch.metrics)) + ', "data points": ' + String(batch.point_count()) + "}")
        if self.verbosity == "detailed":
            var js = batch_json_lines(batch)
            for i in range(len(js)):
                self._emit(js[i])

    def flush(mut self) raises:
        pass

    def shutdown(mut self) raises:
        pass


struct FileExporter(Exporter):
    """`file`: append one OTLP/JSON request per line (the real collector's
    file exporter JSON format)."""

    var path: String
    var lines_written: Int

    def __init__(out self, path: String):
        self.path = path
        self.lines_written = 0

    @staticmethod
    def from_config(n: Node) raises -> FileExporter:
        var p = n.str_("path")
        if p == "":
            raise Error("file: 'path' is required")
        var fmt = n.str_("format", "json")
        if fmt != "json":
            raise Error("file: only format json is supported, got '" + fmt + "'")
        var w = getenv_opt("MOJO_OTELCOL_WORKER_ID")
        if w:  # set only in worker processes of a multi-worker run
            p += ".worker-" + w.value()  # one file per worker process
        return FileExporter(p)

    def consume(mut self, batch: Batch) raises:
        var js = batch_json_lines(batch)
        if len(js) == 0:
            return
        with open(self.path, "a") as f:
            for i in range(len(js)):
                f.write(js[i])
                f.write("\n")
        self.lines_written += len(js)

    def flush(mut self) raises:
        pass

    def shutdown(mut self) raises:
        pass


struct HttpExporter(Exporter):
    """`otlphttp`: OTLP/HTTP via the SDK HTTP sender. Settings: `endpoint`
    (base URL; `/v1/{logs,traces,metrics}` is appended), per-signal
    `logs_endpoint` / `traces_endpoint` / `metrics_endpoint` (full URLs, used
    as given), `encoding` (`proto` default, or `json`), `compression`
    (`gzip`|`none`), `headers` (map), `tls.ca_file`, `tls.insecure_skip_verify`
    (`tls.insecure` is accepted: plain `http://` endpoints need no TLS)."""

    var sender: HttpSender
    var proto: Bool
    var logs_url: String
    var traces_url: String
    var metrics_url: String
    var headers: List[String]

    def __init__(
        out self,
        endpoint: String,
        compression: String,
        ca_file: String,
        verify: Bool,
        proto: Bool = False,
    ):
        self.sender = HttpSender(endpoint, 0, ca_file, verify, compression=compression)
        self.proto = proto
        self.logs_url = endpoint + "/v1/logs"
        self.traces_url = endpoint + "/v1/traces"
        self.metrics_url = endpoint + "/v1/metrics"
        self.headers = List[String]()

    @staticmethod
    def _url(s: String) -> String:
        if not starts_with(s, "http://") and not starts_with(s, "https://"):
            return "http://" + s
        return s

    @staticmethod
    def from_config(n: Node) raises -> HttpExporter:
        var ep = n.str_("endpoint")
        var le = n.str_("logs_endpoint")
        var te = n.str_("traces_endpoint")
        var me = n.str_("metrics_endpoint")
        if ep == "" and (le == "" or te == "" or me == ""):
            # like the real exporter: a missing endpoint is only allowed
            # when every signal has its own endpoint
            if ep == "" and le == "" and te == "" and me == "":
                raise Error("otlphttp: 'endpoint' is required")
        if ep != "":
            ep = Self._url(ep)
            while ep.byte_length() > 0 and ep.as_bytes()[ep.byte_length() - 1] == 47:
                ep = sub(ep, 0, ep.byte_length() - 1)
        var comp = n.str_("compression", "")
        if comp == "none" or comp == "":
            comp = ""
        elif comp != "gzip":
            raise Error("otlphttp: compression must be gzip or none, got '" + comp + "'")
        var enc = n.str_("encoding", "proto")
        if enc != "proto" and enc != "json":
            raise Error("otlphttp: encoding must be proto or json, got '" + enc + "'")
        var tls = n.get("tls")
        var ex = HttpExporter(
            ep, comp, tls.str_("ca_file"), not tls.bool_("insecure_skip_verify", False), enc == "proto"
        )
        if le != "":
            ex.logs_url = Self._url(le)
        elif ep == "":
            ex.logs_url = ""
        if te != "":
            ex.traces_url = Self._url(te)
        elif ep == "":
            ex.traces_url = ""
        if me != "":
            ex.metrics_url = Self._url(me)
        elif ep == "":
            ex.metrics_url = ""
        var h = n.get("headers")
        if not h.is_null():
            if not h.is_map():
                raise Error("otlphttp: 'headers' must be a map")
            for i in range(len(h.keys)):
                var k = h.keys[i]
                var v = h.at(i)
                if not v.is_scalar():
                    raise Error("otlphttp: header '" + k + "' must be a string")
                for c in k.as_bytes():
                    if c <= 32 or c == 58 or c >= 127:
                        raise Error("otlphttp: bad header name '" + k + "'")
                for c in v.text.as_bytes():
                    if c == 13 or c == 10:
                        raise Error("otlphttp: header '" + k + "' has a line break")
                ex.headers.append(k + ": " + v.text)
        return ex^

    def _ctype(self) -> String:
        return "application/x-protobuf" if self.proto else "application/json"

    def consume(mut self, batch: Batch) raises:
        if batch.log_count() > 0 and self.logs_url != "":
            var ok: Bool
            if self.proto:
                var b = encode_logs_request(batch.logs)
                ok = self.sender.send_bytes(self.logs_url, Span(b), self._ctype(), self.headers)
            else:
                var j = encode_log_groups(batch.logs)
                ok = self.sender.send_bytes(self.logs_url, j.as_bytes(), self._ctype(), self.headers)
            if not ok:
                raise Error("otlphttp: logs request failed")
        if batch.span_count() > 0 and self.traces_url != "":
            var ok: Bool
            if self.proto:
                var b = encode_traces_request(batch.spans)
                ok = self.sender.send_bytes(self.traces_url, Span(b), self._ctype(), self.headers)
            else:
                var j = encode_trace_groups(batch.spans)
                ok = self.sender.send_bytes(self.traces_url, j.as_bytes(), self._ctype(), self.headers)
            if not ok:
                raise Error("otlphttp: traces request failed")
        if batch.point_count() > 0 and self.metrics_url != "":
            var ok: Bool
            if self.proto:
                var b = encode_metrics_request(batch.metrics)
                ok = self.sender.send_bytes(self.metrics_url, Span(b), self._ctype(), self.headers)
            else:
                var j = encode_metric_groups(batch.metrics)
                ok = self.sender.send_bytes(self.metrics_url, j.as_bytes(), self._ctype(), self.headers)
            if not ok:
                raise Error("otlphttp: metrics request failed")

    def flush(mut self) raises:
        pass

    def shutdown(mut self) raises:
        pass


def _split_host_port(ep: String) raises -> Tuple[String, Int]:
    var e = ep
    if starts_with(e, "http://"):
        e = sub(e, 7, e.byte_length())
    elif starts_with(e, "https://"):
        e = sub(e, 8, e.byte_length())
    var c = find_at(e, ":")
    if c < 0:
        raise Error("endpoint '" + ep + "' must be host:port")
    return (sub(e, 0, c), Int(atol(sub(e, c + 1, e.byte_length()))))


struct OtapExporter(Exporter):
    """`otelarrow`: OTAP over gRPC via src/otap/*exporter.mojo. Settings:
    endpoint (host:port), tls.insecure, tls.ca_file, compression."""

    var logs: OtapLogExporter
    var traces: OtapTraceExporter
    var metrics: OtapMetricExporter

    def __init__(out self, host: String, port: Int, use_tls: Bool, ca_file: String, compression: String):
        var res = Resource()
        var big = 1 << 30
        self.logs = OtapLogExporter(host, port, res, use_tls, ca_file, True, big, 1, compression=compression)
        self.traces = OtapTraceExporter(host, port, res, use_tls, ca_file, True, big, 1, compression=compression)
        self.metrics = OtapMetricExporter(host, port, res, use_tls, ca_file, True, big, 1, compression=compression)

    @staticmethod
    def from_config(n: Node) raises -> OtapExporter:
        var ep = n.str_("endpoint")
        if ep == "":
            raise Error("otelarrow: 'endpoint' is required")
        var hp = _split_host_port(ep)
        var tls = n.get("tls")
        var tls_on = starts_with(ep, "https://") or not tls.bool_("insecure", False)
        var comp = n.str_("compression", "")
        if comp == "none":
            comp = ""
        return OtapExporter(hp[0], hp[1], tls_on, tls.str_("ca_file"), comp)

    def consume(mut self, batch: Batch) raises:
        if batch.log_count() > 0:
            for g in range(len(batch.logs)):
                if len(batch.logs[g].records) == 0:
                    continue
                var gi = -1
                for k in range(len(self.logs.groups)):
                    if resource_same(self.logs.groups[k].resource, batch.logs[g].resource) and self.logs.groups[k].scope.same_as(batch.logs[g].scope):
                        gi = k
                        break
                if gi < 0:
                    gi = self.logs.add_group(batch.logs[g].resource, batch.logs[g].scope)
                for r in range(len(batch.logs[g].records)):
                    self.logs.emit_to(gi, batch.logs[g].records[r].copy())
            var d0 = self.logs.dropped
            self.logs.flush()
            if self.logs.dropped > d0:
                raise Error("otelarrow: logs dropped by the OTAP stream")
        if batch.span_count() > 0:
            for g in range(len(batch.spans)):
                if len(batch.spans[g].spans) == 0:
                    continue
                var gi = -1
                for k in range(len(self.traces.groups)):
                    if resource_same(self.traces.groups[k].resource, batch.spans[g].resource) and self.traces.groups[k].scope.same_as(batch.spans[g].scope):
                        gi = k
                        break
                if gi < 0:
                    gi = self.traces.add_group(batch.spans[g].resource, batch.spans[g].scope)
                for r in range(len(batch.spans[g].spans)):
                    self.traces.emit_to(gi, batch.spans[g].spans[r].copy())
            var d0 = self.traces.dropped
            self.traces.flush()
            if self.traces.dropped > d0:
                raise Error("otelarrow: spans dropped by the OTAP stream")
        if batch.point_count() > 0:
            for g in range(len(batch.metrics)):
                if len(batch.metrics[g].metrics) == 0:
                    continue
                var gi = -1
                for k in range(len(self.metrics.groups)):
                    if resource_same(self.metrics.groups[k].resource, batch.metrics[g].resource) and self.metrics.groups[k].scope.same_as(batch.metrics[g].scope):
                        gi = k
                        break
                if gi < 0:
                    gi = self.metrics.add_group(batch.metrics[g].resource, batch.metrics[g].scope)
                for r in range(len(batch.metrics[g].metrics)):
                    self.metrics.emit_to(gi, batch.metrics[g].metrics[r].copy())
            var d0 = self.metrics.dropped
            self.metrics.flush()
            if self.metrics.dropped > d0:
                raise Error("otelarrow: metrics dropped by the OTAP stream")

    def flush(mut self) raises:
        self.logs.flush()
        self.traces.flush()
        self.metrics.flush()

    def shutdown(mut self) raises:
        self.logs.shutdown()
        self.traces.shutdown()
        self.metrics.shutdown()


struct ChExporter(Exporter):
    """`clickhouse`: ClickStack-schema inserts via src/clickhouse. Settings:
    endpoint (http[s]://host:8123), database, username, password,
    table_prefix (default otel), logs_table_name, traces_table_name, ttl
    (`INTERVAL 3 DAY` or a duration like 72h), create_schema (true),
    async_insert (true), compression (gzip|none), timeout, batch_size (rows
    per INSERT). A consume that fails clears the exporter's buffer so the
    retry resends the whole batch (tables already inserted are re-inserted:
    at-least-once)."""

    var ex: ClickHouseExporter
    var created: Bool

    def __init__(out self, var ex: ClickHouseExporter):
        self.ex = ex^
        self.created = False

    @staticmethod
    def from_config(n: Node) raises -> ChExporter:
        var ep = n.str_("endpoint")
        if ep == "":
            raise Error("clickhouse: 'endpoint' is required (http://host:8123)")
        if not starts_with(ep, "http://") and not starts_with(ep, "https://"):
            raise Error("clickhouse: endpoint must be an http:// or https:// URL, got '" + ep + "'")
        var comp = n.str_("compression", "gzip")
        if comp == "none":
            comp = ""
        var ttl = n.str_("ttl")
        if ttl != "" and not starts_with(ttl, "INTERVAL"):
            ttl = "INTERVAL " + String(n.dur_ms("ttl") // 1000) + " SECOND"
        var timeout = n.dur_ms("timeout", 60000) // 1000
        var ex = ClickHouseExporter(
            ep, n.str_("database", "default"), n.str_("username", "default"), n.str_("password"),
            n.str_("table_prefix", "otel"), ttl, n.bool_("create_schema", True), n.bool_("async_insert", True),
            comp, n.int_("batch_size", 10000), 2, 1000, 50000, timeout if timeout > 0 else 60,
            n.get("tls").str_("ca_file"), not n.get("tls").bool_("insecure_skip_verify", False),
        )
        if n.str_("logs_table_name") != "":
            ex.tables[0] = n.str_("logs_table_name")
        if n.str_("traces_table_name") != "":
            ex.tables[1] = n.str_("traces_table_name")
        return ChExporter(ex^)

    def _discard(mut self):
        for t in range(len(self.ex.bodies)):
            self.ex.bodies[t] = String()
            self.ex.counts[t] = 0

    def consume(mut self, batch: Batch) raises:
        try:
            if batch.log_count() > 0:
                self.ex.export_logs(batch.logs)
            if batch.span_count() > 0:
                self.ex.export_traces(batch.spans)
            if batch.point_count() > 0:
                self.ex.export_metrics(batch.metrics)
            self.ex.flush()
        except e:
            self._discard()
            raise Error("clickhouse: " + String(e))

    def flush(mut self) raises:
        self.ex.flush()

    def shutdown(mut self) raises:
        self.ex.shutdown()


struct NopExporter(Exporter):
    var consumed: Int

    def __init__(out self):
        self.consumed = 0

    def consume(mut self, batch: Batch) raises:
        self.consumed += batch.item_count()

    def flush(mut self) raises:
        pass

    def shutdown(mut self) raises:
        pass


comptime ExporterVariant = Variant[
    DebugExporter, FileExporter, HttpExporter, OtapExporter, ChExporter, NopExporter
]


def build_exporter(d: ComponentDef) raises -> ExporterVariant:
    """Registry: exporter type name -> concrete struct (tagged union)."""
    try:
        if d.type_name == "debug":
            return ExporterVariant(DebugExporter.from_config(d.settings))
        if d.type_name == "file":
            return ExporterVariant(FileExporter.from_config(d.settings))
        if d.type_name == "otlphttp":
            return ExporterVariant(HttpExporter.from_config(d.settings))
        if d.type_name == "otelarrow":
            return ExporterVariant(OtapExporter.from_config(d.settings))
        if d.type_name == "clickhouse":
            return ExporterVariant(ChExporter.from_config(d.settings))
        if d.type_name == "nop":
            return ExporterVariant(NopExporter())
    except e:
        raise Error("exporter '" + d.id + "': " + String(e))
    raise Error("exporter '" + d.id + "': unknown type '" + d.type_name + "'")


def exp_consume(mut v: ExporterVariant, batch: Batch) raises:
    if v.isa[DebugExporter]():
        v[DebugExporter].consume(batch)
    elif v.isa[FileExporter]():
        v[FileExporter].consume(batch)
    elif v.isa[HttpExporter]():
        v[HttpExporter].consume(batch)
    elif v.isa[OtapExporter]():
        v[OtapExporter].consume(batch)
    elif v.isa[ChExporter]():
        v[ChExporter].consume(batch)
    else:
        v[NopExporter].consume(batch)


def exp_shutdown(mut v: ExporterVariant) raises:
    if v.isa[OtapExporter]():
        v[OtapExporter].shutdown()
    elif v.isa[ChExporter]():
        v[ChExporter].shutdown()
