"""CPython extension: logs, spans and metrics over OTLP/HTTP (JSON).

    import mojo_otel_python
    t = mojo_otel_python.Telemetry(
        endpoint="https://otlp.example.com",
        service_name="svc",
        environment="production",
        headers_text="x-api-key=secret",
    )
    t.log(20, "message")                    # Python logging level
    t.record_operation("webhook", 0.2, "ok")  # one span + count + duration
    t.flush()                               # POST /v1/{logs,traces,metrics}

Signals are buffered in memory and sent only by `flush`. Each request has a
short timeout and is never retried; a failed export drops that batch, so
telemetry cannot stall or fail its caller.
"""

from std.os import abort
from std.python import PythonObject
from std.python.bindings import PythonModuleBuilder

from mojo_otel.http.client import HttpClient
from mojo_otel.otlp.json import encode_log_groups
from mojo_otel.otlp.json_metrics import encode_metric_groups
from mojo_otel.otlp.json_traces import encode_trace_groups
from mojo_otel.sdk.logger import now_unix_nano
from mojo_otel.sdk.metrics import (
    HistogramDataPoint,
    Metric,
    MetricGroup,
    NumberDataPoint,
    Temporality,
)
from mojo_otel.sdk.trace import Span, SpanGroup, SpanKind, Status, StatusCode
from mojo_otel.sdk.types import (
    AnyValue,
    KeyValue,
    LogGroup,
    LogRecord,
    Resource,
    Scope,
    Severity,
)

comptime _TIMEOUT_SECS = 2
comptime _MAX_BUFFERED = 2048
# Upper bounds (seconds) of the operation-duration histogram buckets.
comptime _BOUNDS = (0.005, 0.025, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0)


def _severity(py_level: Int) -> Int:
    """Map a Python logging level to an OTLP severity number."""
    if py_level >= 50:
        return Severity.FATAL
    if py_level >= 40:
        return Severity.ERROR
    if py_level >= 30:
        return Severity.WARN
    if py_level >= 20:
        return Severity.INFO
    return Severity.DEBUG


def _severity_text(n: Int) -> String:
    if n >= Severity.FATAL:
        return "FATAL"
    if n >= Severity.ERROR:
        return "ERROR"
    if n >= Severity.WARN:
        return "WARN"
    if n >= Severity.INFO:
        return "INFO"
    return "DEBUG"


def _parse_headers(text: String) -> List[String]:
    """Turn "a=b,c=d" into ["a: b", "c: d"]; entries without "=" are skipped."""
    var out = List[String]()
    for part in text.split(","):
        var entry = String(part)
        var found = entry.find("=")
        if not found:
            continue
        var eq = found.value()
        var name = String(entry[byte = 0:eq].strip())
        var value = String(entry[byte = eq + 1 :].strip())
        if name.byte_length() > 0:
            out.append(name + ": " + value)
    return out^


struct Telemetry(Movable, Writable):
    var endpoint: String
    var headers: List[String]
    var client: HttpClient
    var resource: Resource
    var logs: LogGroup
    var spans: SpanGroup
    var metrics: MetricGroup
    var counts: Dict[String, Int]
    var seq: UInt64

    def __init__(
        out self,
        endpoint: String,
        service_name: String,
        environment: String,
        headers_text: String,
    ):
        var url = endpoint
        while url.byte_length() > 0 and url.endswith("/"):
            var trimmed = String(url[byte = 0 : url.byte_length() - 1])
            url = trimmed^
        self.endpoint = url
        self.headers = _parse_headers(headers_text)
        self.client = HttpClient(timeout_secs=_TIMEOUT_SECS, keep_alive=True)
        self.resource = Resource()
        self.resource.attributes.append(
            KeyValue("service.name", AnyValue(service_name))
        )
        if environment.byte_length() > 0:
            self.resource.attributes.append(
                KeyValue("deployment.environment", AnyValue(environment))
            )
        var scope = Scope("inbox", "1")
        self.logs = LogGroup(self.resource, scope)
        self.spans = SpanGroup(self.resource, scope)
        self.metrics = MetricGroup(self.resource, scope)
        self.counts = Dict[String, Int]()
        self.seq = now_unix_nano()

    def write_to[W: Writer](self, mut w: W):
        w.write("Telemetry")

    def write_repr_to[W: Writer](self, mut w: W):
        w.write("Telemetry()")

    def _id(mut self, n: Int) -> List[UInt8]:
        """Unique-enough (non-cryptographic) trace/span id bytes."""
        var out = List[UInt8]()
        for _ in range(n):
            self.seq = self.seq * 6364136223846793005 + 1442695040888963407
            out.append(UInt8((self.seq >> 33) & 0xFF))
        return out^

    def add_log(mut self, level: Int, body: String):
        if len(self.logs.records) >= _MAX_BUFFERED:
            return
        var sev = _severity(level)
        var r = LogRecord(body, sev)
        r.severity_text = _severity_text(sev)
        var now = now_unix_nano()
        r.time_unix_nano = now
        r.observed_time_unix_nano = now
        self.logs.records.append(r^)

    def add_operation(mut self, name: String, seconds: Float64, outcome: String):
        var end = now_unix_nano()
        var span_ns = UInt64(seconds * 1e9) if seconds > 0.0 else UInt64(0)
        var start = end - span_ns if end > span_ns else UInt64(0)
        if len(self.spans.spans) < _MAX_BUFFERED:
            var s = Span(name, self._id(16), self._id(8), SpanKind.SERVER)
            s.start_time_unix_nano = start
            s.end_time_unix_nano = end
            s.attributes.append(KeyValue("outcome", AnyValue(outcome)))
            if outcome != "ok":
                s.status = Status(StatusCode.ERROR, outcome)
            self.spans.spans.append(s^)
        var key = name + "\x00" + outcome
        self.counts[key] = self.counts.get(key, 0) + 1
        self._record_duration(name, outcome, seconds, end)

    def _record_duration(
        mut self, name: String, outcome: String, seconds: Float64, now: UInt64
    ):
        """Add one delta histogram point per operation."""
        var hist = Metric.histogram(
            "inbox.operation.duration", Temporality.DELTA
        )
        hist.unit = "s"
        var p = HistogramDataPoint(now)
        p.start_time_unix_nano = now
        p.count = 1
        p.sum = seconds
        p.has_min = True
        p.min = seconds
        p.has_max = True
        p.max = seconds
        comptime n_bounds = len(_BOUNDS)
        var placed = False
        comptime for i in range(n_bounds):
            var bound = _BOUNDS[i]
            p.explicit_bounds.append(bound)
            if not placed and seconds <= bound:
                p.bucket_counts.append(UInt64(1))
                placed = True
            else:
                p.bucket_counts.append(UInt64(0))
        p.bucket_counts.append(UInt64(0) if placed else UInt64(1))
        p.attributes.append(KeyValue("operation", AnyValue(name)))
        p.attributes.append(KeyValue("outcome", AnyValue(outcome)))
        hist.histogram_points.append(p^)
        if len(self.metrics.metrics) < _MAX_BUFFERED:
            self.metrics.metrics.append(hist^)

    def _post(mut self, path: String, payload: String):
        try:
            _ = self.client.post(
                self.endpoint + path,
                payload.as_bytes(),
                "application/json",
                self.headers,
            )
        except:
            pass  # never retried: drop the batch

    def do_flush(mut self):
        if len(self.logs.records) > 0:
            var groups = List[LogGroup]()
            groups.append(self.logs.copy())
            self.logs.records.clear()
            self._post("/v1/logs", encode_log_groups(groups))
        if len(self.spans.spans) > 0:
            var groups = List[SpanGroup]()
            groups.append(self.spans.copy())
            self.spans.spans.clear()
            self._post("/v1/traces", encode_trace_groups(groups))
        if len(self.metrics.metrics) > 0 or len(self.counts) > 0:
            var now = now_unix_nano()
            for entry in self.counts.items():
                var parts = entry.key.split("\x00")
                var m = Metric.sum(
                    "inbox.operation.count", Temporality.DELTA, True
                )
                var dp = NumberDataPoint(entry.value, now)
                dp.start_time_unix_nano = now
                dp.attributes.append(KeyValue("operation", AnyValue(String(parts[0]))))
                dp.attributes.append(KeyValue("outcome", AnyValue(String(parts[1]))))
                m.number_points.append(dp^)
                self.metrics.metrics.append(m^)
            self.counts.clear()
            var groups = List[MetricGroup]()
            groups.append(self.metrics.copy())
            self.metrics.metrics.clear()
            self._post("/v1/metrics", encode_metric_groups(groups))


def _telemetry_init(
    out self: Telemetry, args: PythonObject, kwargs: PythonObject
) raises:
    self = Telemetry(
        String(py=kwargs["endpoint"]),
        String(py=kwargs["service_name"]),
        String(py=kwargs["environment"]),
        String(py=kwargs["headers_text"]),
    )


def _log(py_self: PythonObject, level: PythonObject, msg: PythonObject) raises -> PythonObject:
    var t = py_self.downcast_value_ptr[Telemetry]()
    t[].add_log(Int(py=level), String(py=msg))
    return PythonObject(None)


def _record_operation(
    py_self: PythonObject,
    name: PythonObject,
    seconds: PythonObject,
    outcome: PythonObject,
) raises -> PythonObject:
    var t = py_self.downcast_value_ptr[Telemetry]()
    t[].add_operation(
        String(py=name), Float64(py=seconds), String(py=outcome)
    )
    return PythonObject(None)


def _flush(py_self: PythonObject) raises -> PythonObject:
    var t = py_self.downcast_value_ptr[Telemetry]()
    t[].do_flush()
    return PythonObject(None)


@export
def PyInit_mojo_otel_python() -> PythonObject:
    try:
        var m = PythonModuleBuilder("mojo_otel_python")
        _ = (
            m.add_type[Telemetry]("Telemetry")
            .def_py_init[_telemetry_init]()
            .def_method[_log]("log")
            .def_method[_record_operation]("record_operation")
            .def_method[_flush]("flush")
        )
        return m.finalize()
    except e:
        abort(String("failed to create mojo_otel_python: ", e))
