"""Logger facade over any log exporter (SDK-LOG-*)."""

from std.ffi import external_call
from mojo_otel.mem import Buf
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Severity


def now_unix_nano() -> UInt64:
    """Wall-clock ns since the epoch via gettimeofday (microsecond resolution).

    Not `clock_gettime`: that external_call clashes with the stdlib's
    declaration once `std.time` is linked (grpc/client.mojo imports
    `monotonic`), which breaks programs that also use the OTAP exporters."""
    var tv = Buf(16)
    _ = external_call["gettimeofday", Int32](tv.addr(), 0)
    return UInt64(tv.get_int(0)) * 1_000_000_000 + UInt64(tv.get_int(8)) * 1000


trait LogExporter(Deinitable, Movable):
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
