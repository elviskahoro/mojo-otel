"""Logger facade over any log exporter (SDK-LOG-*)."""

from std.ffi import external_call
from std.memory import alloc
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Severity


def now_unix_nano() -> UInt64:
    """Wall-clock nanoseconds since the Unix epoch (CLOCK_REALTIME)."""
    var ts = alloc[Int](2)
    ts[0] = 0
    ts[1] = 0
    _ = external_call["clock_gettime", Int32](Int32(0), ts)
    var ns = UInt64(ts[0]) * 1_000_000_000 + UInt64(ts[1])
    ts.free()
    return ns


trait LogExporter(Movable, Deinitable):
    def emit(mut self, var record: LogRecord) raises:
        ...

    def flush(mut self) raises:
        ...


struct Logger[E: LogExporter](Movable):
    var exporter: Self.E
    var min_severity: Int

    def __init__(out self, var exporter: Self.E, min_severity: Int = Severity.INFO):
        self.exporter = exporter^
        self.min_severity = min_severity

    def log(
        mut self,
        severity: Int,
        severity_text: String,
        body: String,
        var attributes: List[KeyValue] = List[KeyValue](),
    ) raises:
        if severity < self.min_severity:
            return
        var r = LogRecord(body, severity)
        r.severity_text = severity_text
        var now = now_unix_nano()
        r.time_unix_nano = now
        r.observed_time_unix_nano = now
        r.attributes = attributes^
        self.exporter.emit(r^)

    def debug(mut self, body: String) raises:
        self.log(Severity.DEBUG, "DEBUG", body)

    def info(mut self, body: String) raises:
        self.log(Severity.INFO, "INFO", body)

    def warn(mut self, body: String) raises:
        self.log(Severity.WARN, "WARN", body)

    def error(mut self, body: String) raises:
        self.log(Severity.ERROR, "ERROR", body)

    def flush(mut self) raises:
        self.exporter.flush()
