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
from mojo_otel.grpc.client import GrpcChannel
from mojo_otel.h2.hpack import Header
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
            raise Error(
                "debug: verbosity must be basic, normal or detailed, got '" + v + "'"
            )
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
            self._emit(
                'Logs {"resource logs": '
                + String(len(batch.logs))
                + ', "log records": '
                + String(batch.log_count())
                + "}"
            )
        if batch.span_count() > 0:
            self._emit(
                'Traces {"resource spans": '
                + String(len(batch.spans))
                + ', "spans": '
                + String(batch.span_count())
                + "}"
            )
        if batch.point_count() > 0:
            self._emit(
                'Metrics {"resource metrics": '
                + String(len(batch.metrics))
                + ', "data points": '
                + String(batch.point_count())
                + "}"
            )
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
            raise Error(
                "otlphttp: compression must be gzip or none, got '" + comp + "'"
            )
        var enc = n.str_("encoding", "proto")
        if enc != "proto" and enc != "json":
            raise Error("otlphttp: encoding must be proto or json, got '" + enc + "'")
        var tls = n.get("tls")
        var ex = HttpExporter(
            ep,
            comp,
            tls.str_("ca_file"),
            not tls.bool_("insecure_skip_verify", False),
            enc == "proto",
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
                ok = self.sender.send_bytes(
                    self.logs_url, Span(b), self._ctype(), self.headers
                )
            else:
                var j = encode_log_groups(batch.logs)
                ok = self.sender.send_bytes(
                    self.logs_url, j.as_bytes(), self._ctype(), self.headers
                )
            if not ok:
                raise Error("otlphttp: logs request failed")
        if batch.span_count() > 0 and self.traces_url != "":
            var ok: Bool
            if self.proto:
                var b = encode_traces_request(batch.spans)
                ok = self.sender.send_bytes(
                    self.traces_url, Span(b), self._ctype(), self.headers
                )
            else:
                var j = encode_trace_groups(batch.spans)
                ok = self.sender.send_bytes(
                    self.traces_url, j.as_bytes(), self._ctype(), self.headers
                )
            if not ok:
                raise Error("otlphttp: traces request failed")
        if batch.point_count() > 0 and self.metrics_url != "":
            var ok: Bool
            if self.proto:
                var b = encode_metrics_request(batch.metrics)
                ok = self.sender.send_bytes(
                    self.metrics_url, Span(b), self._ctype(), self.headers
                )
            else:
                var j = encode_metric_groups(batch.metrics)
                ok = self.sender.send_bytes(
                    self.metrics_url, j.as_bytes(), self._ctype(), self.headers
                )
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


def _b64enc(s: String) -> String:
    var t = (
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".as_bytes()
    )
    var d = s.as_bytes()
    var o = List[UInt8]()
    var i = 0
    while i < len(d):
        var n = (
            (Int(d[i]) << 16)
            | ((Int(d[i + 1]) << 8) if i + 1 < len(d) else 0)
            | (Int(d[i + 2]) if i + 2 < len(d) else 0)
        )
        o.append(t[(n >> 18) & 63])
        o.append(t[(n >> 12) & 63])
        o.append(t[(n >> 6) & 63] if i + 1 < len(d) else 61)
        o.append(t[n & 63] if i + 2 < len(d) else 61)
        i += 3
    return String(unsafe_from_utf8=o)


comptime LOGS_UNARY = "/opentelemetry.proto.collector.logs.v1.LogsService/Export"
comptime TRACES_UNARY = "/opentelemetry.proto.collector.trace.v1.TraceService/Export"
comptime METRICS_UNARY = (
    "/opentelemetry.proto.collector.metrics.v1.MetricsService/Export"
)


struct OtapExporter(Exporter):
    """`otelarrow`: OTAP over gRPC via src/otap/*exporter.mojo.

    Settings: endpoint (host:port), tls.{insecure,ca_file,insecure_skip_verify},
    compression (none|gzip|zstd|zstdarrow1..10), headers (map, sent as gRPC
    metadata), timeout (socket/request timeout), keepalive (accepted, unused),
    auth.authenticator (a `basicauth` extension with client_auth, sent as an
    Authorization header), arrow.{num_streams, disable_downgrade,
    max_stream_lifetime (default 30s), prioritizer (fifo|leastloaded[N]),
    wait_for_reconnect, zstd (accepted)}; sending_queue and retry_on_failure
    are handled by the engine slot.

    `num_streams` streams are opened per signal. Sends are synchronous, so
    `fifo` always uses the first stream and `leastloaded` rotates round-robin;
    extra streams add reconnect isolation, not parallelism. A stream older
    than max_stream_lifetime is closed gracefully before the next send. When
    the server answers UNIMPLEMENTED for the Arrow service the exporter
    downgrades to unary OTLP gRPC (unless disable_downgrade) and stays
    downgraded. wait_for_reconnect makes a failing stream retry 10x longer
    before the batch is failed back to the engine's retry/queue."""

    var logs: List[OtapLogExporter]
    var traces: List[OtapTraceExporter]
    var metrics: List[OtapMetricExporter]
    var host: String
    var port: Int
    var use_tls: Bool
    var ca_file: String
    var verify: Bool
    var compression: String
    var headers: List[Header]
    var timeout_secs: Int
    var disable_downgrade: Bool
    var downgraded: Bool
    var leastloaded: Bool
    var rr: Int
    var unary_sent: Int

    def __init__(
        out self,
        host: String,
        port: Int,
        use_tls: Bool,
        ca_file: String,
        compression: String,
        verify: Bool = True,
        num_streams: Int = 1,
        max_lifetime_ms: Int = 30000,
        timeout_secs: Int = 30,
        disable_downgrade: Bool = False,
        leastloaded: Bool = False,
        wait_for_reconnect: Bool = False,
        var headers: List[Header] = List[Header](),
    ):
        self.logs = List[OtapLogExporter]()
        self.traces = List[OtapTraceExporter]()
        self.metrics = List[OtapMetricExporter]()
        self.host = host
        self.port = port
        self.use_tls = use_tls
        self.ca_file = ca_file
        self.verify = verify
        self.compression = compression
        self.timeout_secs = timeout_secs
        self.disable_downgrade = disable_downgrade
        self.downgraded = False
        self.leastloaded = leastloaded
        self.rr = 0
        self.unary_sent = 0
        var res = Resource()
        var big = 1 << 30
        var retries = 30 if wait_for_reconnect else 3
        for _ in range(num_streams):
            var l = OtapLogExporter(
                host,
                port,
                res,
                use_tls,
                ca_file,
                verify,
                big,
                retries,
                1,
                compression=compression,
            )
            var t = OtapTraceExporter(
                host,
                port,
                res,
                use_tls,
                ca_file,
                verify,
                big,
                retries,
                1,
                compression=compression,
            )
            var m = OtapMetricExporter(
                host,
                port,
                res,
                use_tls,
                ca_file,
                verify,
                big,
                retries,
                1,
                compression=compression,
            )
            l.stream.max_lifetime_ms = max_lifetime_ms
            t.stream.max_lifetime_ms = max_lifetime_ms
            m.stream.max_lifetime_ms = max_lifetime_ms
            l.stream.timeout_secs = timeout_secs
            t.stream.timeout_secs = timeout_secs
            m.stream.timeout_secs = timeout_secs
            for k in range(len(headers)):
                l.stream.metadata.append(headers[k].copy())
                t.stream.metadata.append(headers[k].copy())
                m.stream.metadata.append(headers[k].copy())
            self.logs.append(l^)
            self.traces.append(t^)
            self.metrics.append(m^)
        self.headers = headers^

    def add_header(mut self, name: String, value: String):
        self.headers.append(Header(name, value))
        for i in range(len(self.logs)):
            self.logs[i].stream.metadata.append(Header(name, value))
            self.traces[i].stream.metadata.append(Header(name, value))
            self.metrics[i].stream.metadata.append(Header(name, value))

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
        elif (
            comp != ""
            and comp != "gzip"
            and comp != "zstd"
            and not starts_with(comp, "zstdarrow")
        ):
            raise Error(
                "otelarrow: compression must be none, gzip or zstd, got '" + comp + "'"
            )
        var ar = n.get("arrow")
        var ns = ar.int_("num_streams", 1)
        if ns < 1:
            raise Error("otelarrow: arrow.num_streams must be >= 1")
        var pr = ar.str_("prioritizer", "fifo")
        if pr != "fifo" and not starts_with(pr, "leastloaded"):
            raise Error(
                "otelarrow: arrow.prioritizer must be fifo or leastloaded, got '"
                + pr
                + "'"
            )
        var life = ar.dur_ms("max_stream_lifetime", 30000)
        var hd = List[Header]()
        var h = n.get("headers")
        if not h.is_null():
            if not h.is_map():
                raise Error("otelarrow: 'headers' must be a map")
            for i in range(len(h.keys)):
                hd.append(Header(h.keys[i].lower(), h.at(i).text))
        var to = n.dur_ms("timeout", 30000) // 1000
        return OtapExporter(
            hp[0],
            hp[1],
            tls_on,
            tls.str_("ca_file"),
            comp,
            not tls.bool_("insecure_skip_verify", False),
            ns,
            life,
            to if to > 0 else 30,
            ar.bool_("disable_downgrade", False),
            starts_with(pr, "leastloaded"),
            ar.bool_("wait_for_reconnect", False),
            hd^,
        )

    def _pick(mut self) -> Int:
        var n = len(self.logs)
        if not self.leastloaded or n == 1:
            return 0
        self.rr = (self.rr + 1) % n
        return self.rr

    def _unary(mut self, path: String, body: List[UInt8]) raises:
        var ch = GrpcChannel(
            self.host,
            self.port,
            self.use_tls,
            self.verify,
            self.ca_file,
            timeout_secs=self.timeout_secs,
            compression=self.compression,
        )
        ch.start_call(path, self.timeout_secs * 1000, self.headers)
        ch.send_message(Span(body), True)
        var resp = List[UInt8]()
        _ = ch.recv_message(resp)
        ch.wait_status()
        var code = ch.status_code
        var msg = ch.status_message
        ch.close()
        if code != 0:
            raise Error(
                "otelarrow: unary OTLP gRPC status " + String(code) + ": " + msg
            )
        self.unary_sent += 1

    def _arrow_failed(mut self, unimpl: Bool, what: String) raises -> Bool:
        """True: downgrade and resend as unary; raises when not allowed."""
        if unimpl:
            if self.disable_downgrade:
                raise Error(
                    "otelarrow: server has no Arrow service (UNIMPLEMENTED) and"
                    " disable_downgrade is set"
                )
            self.downgraded = True
            return True
        raise Error("otelarrow: " + what + " dropped by the OTAP stream")

    def consume(mut self, batch: Batch) raises:
        var k = self._pick()
        if batch.log_count() > 0:
            var sent = False
            if not self.downgraded:
                for g in range(len(batch.logs)):
                    if len(batch.logs[g].records) == 0:
                        continue
                    var gi = -1
                    for q in range(len(self.logs[k].groups)):
                        if resource_same(
                            self.logs[k].groups[q].resource, batch.logs[g].resource
                        ) and self.logs[k].groups[q].scope.same_as(batch.logs[g].scope):
                            gi = q
                            break
                    if gi < 0:
                        gi = self.logs[k].add_group(
                            batch.logs[g].resource, batch.logs[g].scope
                        )
                    for r in range(len(batch.logs[g].records)):
                        self.logs[k].emit_to(gi, batch.logs[g].records[r].copy())
                var d0 = self.logs[k].dropped
                self.logs[k].flush()
                if self.logs[k].dropped > d0 or self.logs[k].stream.unimplemented:
                    _ = self._arrow_failed(self.logs[k].stream.unimplemented, "logs")
                else:
                    sent = True
            if not sent:
                self._unary(LOGS_UNARY, encode_logs_request(batch.logs))
        if batch.span_count() > 0:
            var sent = False
            if not self.downgraded:
                for g in range(len(batch.spans)):
                    if len(batch.spans[g].spans) == 0:
                        continue
                    var gi = -1
                    for q in range(len(self.traces[k].groups)):
                        if resource_same(
                            self.traces[k].groups[q].resource, batch.spans[g].resource
                        ) and self.traces[k].groups[q].scope.same_as(
                            batch.spans[g].scope
                        ):
                            gi = q
                            break
                    if gi < 0:
                        gi = self.traces[k].add_group(
                            batch.spans[g].resource, batch.spans[g].scope
                        )
                    for r in range(len(batch.spans[g].spans)):
                        self.traces[k].emit_to(gi, batch.spans[g].spans[r].copy())
                var d0 = self.traces[k].dropped
                self.traces[k].flush()
                if self.traces[k].dropped > d0 or self.traces[k].stream.unimplemented:
                    _ = self._arrow_failed(self.traces[k].stream.unimplemented, "spans")
                else:
                    sent = True
            if not sent:
                self._unary(TRACES_UNARY, encode_traces_request(batch.spans))
        if batch.point_count() > 0:
            var sent = False
            if not self.downgraded:
                for g in range(len(batch.metrics)):
                    if len(batch.metrics[g].metrics) == 0:
                        continue
                    var gi = -1
                    for q in range(len(self.metrics[k].groups)):
                        if resource_same(
                            self.metrics[k].groups[q].resource,
                            batch.metrics[g].resource,
                        ) and self.metrics[k].groups[q].scope.same_as(
                            batch.metrics[g].scope
                        ):
                            gi = q
                            break
                    if gi < 0:
                        gi = self.metrics[k].add_group(
                            batch.metrics[g].resource, batch.metrics[g].scope
                        )
                    for r in range(len(batch.metrics[g].metrics)):
                        self.metrics[k].emit_to(gi, batch.metrics[g].metrics[r].copy())
                var d0 = self.metrics[k].dropped
                self.metrics[k].flush()
                if self.metrics[k].dropped > d0 or self.metrics[k].stream.unimplemented:
                    _ = self._arrow_failed(
                        self.metrics[k].stream.unimplemented, "metrics"
                    )
                else:
                    sent = True
            if not sent:
                self._unary(METRICS_UNARY, encode_metrics_request(batch.metrics))

    def flush(mut self) raises:
        for i in range(len(self.logs)):
            self.logs[i].flush()
            self.traces[i].flush()
            self.metrics[i].flush()

    def shutdown(mut self) raises:
        for i in range(len(self.logs)):
            self.logs[i].shutdown()
            self.traces[i].shutdown()
            self.metrics[i].shutdown()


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
            raise Error(
                "clickhouse: endpoint must be an http:// or https:// URL, got '"
                + ep
                + "'"
            )
        var comp = n.str_("compression", "gzip")
        if comp == "none":
            comp = ""
        var ttl = n.str_("ttl")
        for b in ttl.as_bytes():  # SEC-042: the TTL is spliced into DDL
            var ok = (
                (b >= 48 and b <= 57)
                or (b >= 65 and b <= 90)
                or (b >= 97 and b <= 122)
                or b == 32
                or b == 46
            )
            if not ok:
                raise Error(
                    "clickhouse: ttl must be a duration or `INTERVAL <n> <UNIT>`"
                )
        if ttl != "" and not starts_with(ttl, "INTERVAL"):
            ttl = "INTERVAL " + String(n.dur_ms("ttl") // 1000) + " SECOND"
        var timeout = n.dur_ms("timeout", 60000) // 1000
        var ex = ClickHouseExporter(
            ep,
            n.str_("database", "default"),
            n.str_("username", "default"),
            n.str_("password"),
            n.str_("table_prefix", "otel"),
            ttl,
            n.bool_("create_schema", True),
            n.bool_("async_insert", True),
            comp,
            n.int_("batch_size", 10000),
            2,
            1000,
            50000,
            timeout if timeout > 0 else 60,
            n.get("tls").str_("ca_file"),
            not n.get("tls").bool_("insecure_skip_verify", False),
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


def exp_add_header_lines(mut v: ExporterVariant, lines: List[String]):
    """Add `name: value` request headers (authenticator output) to an exporter
    that sends HTTP or gRPC requests (otlphttp, otelarrow)."""
    for i in range(len(lines)):
        if v.isa[HttpExporter]():
            v[HttpExporter].headers.append(lines[i])
        elif v.isa[OtapExporter]():
            var c = find_at(lines[i], ": ")
            if c > 0:
                v[OtapExporter].add_header(
                    sub(lines[i], 0, c), sub(lines[i], c + 2, lines[i].byte_length())
                )
