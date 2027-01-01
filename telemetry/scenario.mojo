"""Weaver live-check scenario: emit every IncidentIOSS-registry signal through
the real Mojo sender (SDK + OTLP/HTTP JSON exporters) to a capture receiver.

Built and run by scripts/telemetry_livecheck.py (never by the test suite: it
needs a receiver on $LIVECHECK_PORT, default 14318, and Weaver downstream).
All signal/attribute names come from the generated constants in
src/incidentioss/, so a registry rename that isn't regenerated breaks the
build here, and any drift between the constants and the registry fails
`weaver registry live-check` downstream.
"""

from mojo_otel.incidentioss.attributes import (
    INCIDENTIOSS_ACTOR_KIND,
    INCIDENTIOSS_ACTOR_KIND_AGENT,
    INCIDENTIOSS_ACTOR_KIND_SYSTEM,
    INCIDENTIOSS_ACTOR_NAME,
    INCIDENTIOSS_ALERT_INGEST_ACTION,
    INCIDENTIOSS_ALERT_INGEST_ACTION_CREATED,
    INCIDENTIOSS_ALERT_SOURCE_KIND,
    INCIDENTIOSS_ALERT_SOURCE_KIND_GENERIC,
    INCIDENTIOSS_ALERT_STATUS,
    INCIDENTIOSS_ALERT_STATUS_FIRING,
    INCIDENTIOSS_INCIDENT_EVENT_KIND,
    INCIDENTIOSS_INCIDENT_EVENT_KIND_ACKNOWLEDGED,
    INCIDENTIOSS_INCIDENT_EVENT_KIND_RESOLVED,
    INCIDENTIOSS_INCIDENT_EVENT_KIND_TRIGGERED,
    INCIDENTIOSS_INCIDENT_ID,
    INCIDENTIOSS_INCIDENT_SEVERITY,
    INCIDENTIOSS_INCIDENT_SEVERITY_HIGH,
    INCIDENTIOSS_INSTALLATION_ID,
    INCIDENTIOSS_MCP_TOOL_NAME,
    INCIDENTIOSS_MCP_TOOL_NAME_ACKNOWLEDGE_INCIDENT,
    INCIDENTIOSS_QUEUE_CONSUMER,
    INCIDENTIOSS_QUEUE_OUTCOME,
    INCIDENTIOSS_QUEUE_OUTCOME_PROCESSED,
    INCIDENTIOSS_SPACE_ID,
    INCIDENTIOSS_TRACE_ID,
)
from mojo_otel.incidentioss.events import (
    EVENT_INCIDENTIOSS_ALERT_INGESTED,
    EVENT_INCIDENTIOSS_INCIDENT_LIFECYCLE,
    EVENT_INCIDENTIOSS_MCP_TOOL_INVOKED,
    EVENT_INCIDENTIOSS_QUEUE_MESSAGE,
)
from mojo_otel.incidentioss.signals import (
    METRIC_INCIDENTIOSS_ALERTS_INGESTED,
    METRIC_INCIDENTIOSS_INCIDENTS_LIFECYCLE,
    METRIC_INCIDENTIOSS_MCP_TOOLS_INVOKED,
    METRIC_INCIDENTIOSS_QUEUE_MESSAGES,
)
from mojo_otel.incidentioss.spans import (
    SPAN_INCIDENTIOSS_INGEST_ALERT,
    SPAN_INCIDENTIOSS_WORKER_PROCESS_MESSAGE,
)
from mojo_otel.otlp.http_exporter import HttpLogExporter
from mojo_otel.otlp.http_metric_exporter import HttpMetricExporter
from mojo_otel.otlp.http_trace_exporter import HttpTraceExporter
from mojo_otel.sdk.logger import Logger
from mojo_otel.sdk.meter import MeterProvider, MetricReader, NoCallbacks
from mojo_otel.sdk.tracer import TracerProvider
from mojo_otel.sdk.trace import SpanKind
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource


def _endpoint() -> String:
    return "http://127.0.0.1:14318"


def _tenancy() -> List[KeyValue]:
    var attrs = List[KeyValue]()
    attrs.append(KeyValue(INCIDENTIOSS_INSTALLATION_ID, AnyValue("default")))
    attrs.append(KeyValue(INCIDENTIOSS_SPACE_ID, AnyValue("default")))
    return attrs^


def _kv(key: String, value: String) -> KeyValue:
    return KeyValue(key, AnyValue(value))


def _log(
    mut logger: Logger[HttpLogExporter],
    event_name: String,
    var attrs: List[KeyValue],
) raises:
    var r = LogRecord("livecheck", 9)
    r.severity_text = "INFO"
    r.event_name = event_name
    r.attributes = attrs^
    logger.exporter.emit(r^)


def main() raises:
    var res = Resource()
    res.attributes.append(_kv("service.name", "incidentioss-livecheck"))
    res.attributes.append(_kv("telemetry.sdk.name", "mojo-otel"))
    res.attributes.append(_kv("telemetry.sdk.language", "mojo"))
    res.attributes.append(_kv("telemetry.sdk.version", "0.1.0"))

    # ---- Logs (events) ----
    var logger = Logger(HttpLogExporter(_endpoint(), res))
    var a1 = _tenancy()
    a1.append(_kv(INCIDENTIOSS_ACTOR_KIND, INCIDENTIOSS_ACTOR_KIND_SYSTEM))
    a1.append(
        _kv(INCIDENTIOSS_ALERT_SOURCE_KIND, INCIDENTIOSS_ALERT_SOURCE_KIND_GENERIC)
    )
    a1.append(_kv(INCIDENTIOSS_ALERT_STATUS, INCIDENTIOSS_ALERT_STATUS_FIRING))
    a1.append(
        _kv(INCIDENTIOSS_ALERT_INGEST_ACTION, INCIDENTIOSS_ALERT_INGEST_ACTION_CREATED)
    )
    a1.append(_kv(INCIDENTIOSS_INCIDENT_SEVERITY, INCIDENTIOSS_INCIDENT_SEVERITY_HIGH))
    a1.append(_kv(INCIDENTIOSS_INCIDENT_ID, "inc_livecheck"))
    _log(logger, EVENT_INCIDENTIOSS_ALERT_INGESTED, a1^)

    for kind in [
        INCIDENTIOSS_INCIDENT_EVENT_KIND_TRIGGERED,
        INCIDENTIOSS_INCIDENT_EVENT_KIND_ACKNOWLEDGED,
        INCIDENTIOSS_INCIDENT_EVENT_KIND_RESOLVED,
    ]:
        var a2 = _tenancy()
        a2.append(_kv(INCIDENTIOSS_ACTOR_KIND, INCIDENTIOSS_ACTOR_KIND_SYSTEM))
        a2.append(_kv(INCIDENTIOSS_ACTOR_NAME, "system"))
        a2.append(_kv(INCIDENTIOSS_INCIDENT_ID, "inc_livecheck"))
        a2.append(_kv(INCIDENTIOSS_INCIDENT_EVENT_KIND, kind))
        a2.append(
            _kv(INCIDENTIOSS_INCIDENT_SEVERITY, INCIDENTIOSS_INCIDENT_SEVERITY_HIGH)
        )
        a2.append(_kv(INCIDENTIOSS_TRACE_ID, "trace_livecheck"))
        _log(logger, EVENT_INCIDENTIOSS_INCIDENT_LIFECYCLE, a2^)

    var a3 = _tenancy()
    a3.append(_kv(INCIDENTIOSS_QUEUE_CONSUMER, "alerts-ingest"))
    a3.append(_kv(INCIDENTIOSS_QUEUE_OUTCOME, INCIDENTIOSS_QUEUE_OUTCOME_PROCESSED))
    _log(logger, EVENT_INCIDENTIOSS_QUEUE_MESSAGE, a3^)

    var a4 = _tenancy()
    a4.append(_kv(INCIDENTIOSS_ACTOR_KIND, INCIDENTIOSS_ACTOR_KIND_AGENT))
    a4.append(_kv(INCIDENTIOSS_ACTOR_NAME, "triage-agent"))
    a4.append(
        _kv(INCIDENTIOSS_MCP_TOOL_NAME, INCIDENTIOSS_MCP_TOOL_NAME_ACKNOWLEDGE_INCIDENT)
    )
    a4.append(_kv(INCIDENTIOSS_TRACE_ID, "trace_livecheck"))
    _log(logger, EVENT_INCIDENTIOSS_MCP_TOOL_INVOKED, a4^)
    logger.flush()

    # ---- Traces (spans) ----
    var traces = TracerProvider(HttpTraceExporter(_endpoint(), res))
    var tr = traces.tracer("livecheck")
    var s1 = tr.start_span(SPAN_INCIDENTIOSS_INGEST_ALERT, SpanKind.SERVER)
    s1.set_attribute(INCIDENTIOSS_INSTALLATION_ID, "default")
    s1.set_attribute(INCIDENTIOSS_SPACE_ID, "default")
    s1.set_attribute(
        INCIDENTIOSS_ALERT_SOURCE_KIND, INCIDENTIOSS_ALERT_SOURCE_KIND_GENERIC
    )
    s1.set_attribute(
        INCIDENTIOSS_ALERT_INGEST_ACTION, INCIDENTIOSS_ALERT_INGEST_ACTION_CREATED
    )
    s1.set_attribute(INCIDENTIOSS_INCIDENT_ID, "inc_livecheck")
    s1.end()
    var s2 = tr.start_span(SPAN_INCIDENTIOSS_WORKER_PROCESS_MESSAGE, SpanKind.CONSUMER)
    s2.set_attribute(INCIDENTIOSS_INSTALLATION_ID, "default")
    s2.set_attribute(INCIDENTIOSS_SPACE_ID, "default")
    s2.set_attribute(INCIDENTIOSS_QUEUE_CONSUMER, "alerts-ingest")
    s2.set_attribute(INCIDENTIOSS_QUEUE_OUTCOME, INCIDENTIOSS_QUEUE_OUTCOME_PROCESSED)
    s2.end()
    traces.flush()
    traces.shutdown()

    # ---- Metrics (counters) ----
    var p = MeterProvider()
    var m = p.meter("livecheck")
    var c1 = m.counter(p, METRIC_INCIDENTIOSS_ALERTS_INGESTED, "1", "alerts ingested")
    var a1m = _tenancy()
    a1m.append(
        _kv(INCIDENTIOSS_ALERT_INGEST_ACTION, INCIDENTIOSS_ALERT_INGEST_ACTION_CREATED)
    )
    a1m.append(
        _kv(INCIDENTIOSS_ALERT_SOURCE_KIND, INCIDENTIOSS_ALERT_SOURCE_KIND_GENERIC)
    )
    c1.add(p, 1, a1m^)
    var c2 = m.counter(p, METRIC_INCIDENTIOSS_INCIDENTS_LIFECYCLE, "1", "lifecycle")
    var a2m = _tenancy()
    a2m.append(
        _kv(
            INCIDENTIOSS_INCIDENT_EVENT_KIND, INCIDENTIOSS_INCIDENT_EVENT_KIND_TRIGGERED
        )
    )
    a2m.append(_kv(INCIDENTIOSS_INCIDENT_SEVERITY, INCIDENTIOSS_INCIDENT_SEVERITY_HIGH))
    c2.add(p, 1, a2m^)
    var c3 = m.counter(p, METRIC_INCIDENTIOSS_QUEUE_MESSAGES, "1", "queue messages")
    var a3m = _tenancy()
    a3m.append(_kv(INCIDENTIOSS_QUEUE_CONSUMER, "alerts-ingest"))
    a3m.append(_kv(INCIDENTIOSS_QUEUE_OUTCOME, INCIDENTIOSS_QUEUE_OUTCOME_PROCESSED))
    c3.add(p, 1, a3m^)
    var c4 = m.counter(p, METRIC_INCIDENTIOSS_MCP_TOOLS_INVOKED, "1", "mcp tools")
    var a4m = _tenancy()
    a4m.append(
        _kv(INCIDENTIOSS_MCP_TOOL_NAME, INCIDENTIOSS_MCP_TOOL_NAME_ACKNOWLEDGE_INCIDENT)
    )
    a4m.append(_kv(INCIDENTIOSS_ACTOR_KIND, INCIDENTIOSS_ACTOR_KIND_AGENT))
    c4.add(p, 1, a4m^)
    var rd = MetricReader(HttpMetricExporter(_endpoint(), res), NoCallbacks(), 1)
    rd.force_flush(p)
    rd.shutdown(p)
    print("livecheck scenario emitted")
