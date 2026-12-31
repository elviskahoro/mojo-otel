"""One-call setup (TEL-*): logs, traces and metrics over OTAP to one endpoint.

    var t = Telemetry("localhost", 4317, "my-service")
    t.logger.info("started")
    var span = t.tracer("app").start_span("work")
    span.end()
    t.shutdown()
"""

from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.otap.trace_exporter import OtapTraceExporter
from mojo_otel.sdk.logger import Logger, now_unix_nano
from mojo_otel.sdk.meter import MeterProvider, MetricReader, NoCallbacks, Meter
from mojo_otel.sdk.tracer import Tracer, TracerProvider
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Severity


struct Telemetry(Movable):
    var logger: Logger[OtapLogExporter]
    var traces: TracerProvider[OtapTraceExporter]
    var meters: MeterProvider
    var reader: MetricReader[OtapMetricExporter, NoCallbacks]
    var background_interval_ms: Int
    var last_tick: UInt64

    def __init__(
        out self,
        host: String,
        port: Int,
        service_name: String,
        use_tls: Bool = False,
        ca_file: String = "",
        verify: Bool = True,
        batch_size: Int = 512,
        max_inflight: Int = 1,
        min_log_severity: Int = Severity.INFO,
        background_interval_ms: Int = 0,
        dict_parent_span_id: Bool = True,
    ):
        """`background_interval_ms > 0` enables interval flushing driven by
        `tick()` (cooperative; no thread, see docs/decisions.md)."""
        var res = Resource()
        res.attributes.append(KeyValue("service.name", AnyValue(service_name)))
        # Semconv resource attributes (pinned 1.37.0; see docs/telemetry.md).
        res.attributes.append(KeyValue("telemetry.sdk.name", AnyValue("mojo-otel")))
        res.attributes.append(KeyValue("telemetry.sdk.language", AnyValue("mojo")))
        res.attributes.append(KeyValue("telemetry.sdk.version", AnyValue("0.1.0")))
        self.logger = Logger(
            OtapLogExporter(
                host,
                port,
                res,
                use_tls,
                ca_file,
                verify,
                batch_size,
                max_inflight=max_inflight,
            ),
            min_log_severity,
        )
        self.traces = TracerProvider(
            OtapTraceExporter(
                host,
                port,
                res,
                use_tls,
                ca_file,
                verify,
                batch_size,
                max_inflight=max_inflight,
                dict_parent_span_id=dict_parent_span_id,
            ),
            batch_size=batch_size,
        )
        self.meters = MeterProvider()
        self.reader = MetricReader(
            OtapMetricExporter(
                host,
                port,
                res,
                use_tls,
                ca_file,
                verify,
                batch_size,
                max_inflight=max_inflight,
            ),
            NoCallbacks(),
            UInt64(background_interval_ms) * 1_000_000 if background_interval_ms
            > 0 else UInt64(60_000_000_000),
        )
        self.background_interval_ms = background_interval_ms
        self.last_tick = now_unix_nano()

    def tick(mut self, now: UInt64 = 0) raises -> Bool:
        """Cooperative background export: call from the application's loop.
        When `background_interval_ms` has elapsed since the last tick, flush
        logs and spans and collect/export metrics (`maybe_collect`). Returns
        True if a flush ran. Does nothing when the interval is 0."""
        if self.background_interval_ms <= 0:
            return False
        var t = now if now != 0 else now_unix_nano()
        if t - self.last_tick < UInt64(self.background_interval_ms) * 1_000_000:
            return False
        self.last_tick = t
        self.logger.flush()
        self.traces.flush()
        _ = self.reader.maybe_collect(self.meters, t)
        return True

    def tracer(
        mut self, name: String, version: String = ""
    ) -> Tracer[OtapTraceExporter]:
        return self.traces.tracer(name, version)

    def meter(self, name: String) -> Meter:
        return self.meters.meter(name)

    def flush(mut self) raises:
        self.logger.flush()
        self.traces.flush()
        self.reader.force_flush(self.meters)

    def shutdown(mut self) raises:
        self.logger.flush()
        self.traces.shutdown()
        self.reader.shutdown(self.meters)
