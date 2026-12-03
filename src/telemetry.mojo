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
from mojo_otel.sdk.logger import Logger
from mojo_otel.sdk.meter import MeterProvider, MetricReader, NoCallbacks, Meter
from mojo_otel.sdk.tracer import Tracer, TracerProvider
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Severity


struct Telemetry(Movable):
    var logger: Logger[OtapLogExporter]
    var traces: TracerProvider[OtapTraceExporter]
    var meters: MeterProvider
    var reader: MetricReader[OtapMetricExporter, NoCallbacks]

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
    ):
        var res = Resource()
        res.attributes.append(KeyValue("service.name", AnyValue(service_name)))
        self.logger = Logger(
            OtapLogExporter(
                host, port, res, use_tls, ca_file, verify, batch_size,
                max_inflight=max_inflight,
            ),
            min_log_severity,
        )
        self.traces = TracerProvider(
            OtapTraceExporter(
                host, port, res, use_tls, ca_file, verify, batch_size,
                max_inflight=max_inflight,
            ),
            batch_size=batch_size,
        )
        self.meters = MeterProvider()
        self.reader = MetricReader(
            OtapMetricExporter(
                host, port, res, use_tls, ca_file, verify, batch_size,
                max_inflight=max_inflight,
            ),
            NoCallbacks(),
        )

    def tracer(mut self, name: String, version: String = "") -> Tracer[OtapTraceExporter]:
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
