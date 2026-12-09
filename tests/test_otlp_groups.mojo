"""OTLP-GROUP-001..003: OTLP/JSON encoders group logs, spans and metrics by
resource and scope (scope attributes, schema URLs, empty groups skipped);
OTLP-EMPTY-001: the empty AnyValue is `{}`; OTAP-SCOPE-001: SDK spans and
metrics carry their tracer/meter scope."""

from std.memory import ArcPointer
from mojo_otel.otlp.json import encode_log_groups
from mojo_otel.otlp.json_metrics import encode_metric_groups
from mojo_otel.otlp.json_traces import encode_trace_groups
from mojo_otel.sdk.meter import MeterProvider
from mojo_otel.sdk.metrics import Metric, MetricGroup, NumberDataPoint
from mojo_otel.sdk.trace import Span, SpanGroup
from mojo_otel.sdk.tracer import InMemorySpanExporter, TracerProvider
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from tests.pyref.harness import check


def count(s: String, sub: String) -> Int:
    var n = 0
    var at = 0
    while True:
        var f = s.find(sub, at)
        if not f:
            return n
        n += 1
        at = f.value() + 1


def main() raises:
    var r1 = Resource()
    r1.attributes.append(KeyValue("service.name", AnyValue("a")))
    r1.schema_url = "https://r"
    var r2 = Resource()
    var s1 = Scope("one", "1")
    s1.attributes.append(KeyValue("k", AnyValue(1)))
    s1.schema_url = "https://s"
    var gs = List[LogGroup]()
    gs.append(LogGroup(r1, s1))
    gs.append(LogGroup(r2, Scope("empty", "0")))
    gs.append(LogGroup(r2, Scope("two", "2")))
    var rec = LogRecord("")
    rec.set_body(AnyValue.empty())
    gs[0].records.append(rec^)
    gs[2].records.append(LogRecord("x"))
    var js = encode_log_groups(gs)
    check(count(js, '"scopeLogs"') == 2, "two non-empty groups")
    check(count(js, '"name":"empty"') == 0, "empty group skipped")
    check(js.find('"body":{}').__bool__(), "empty body is {}")
    check(
        js.find('"attributes":[{"key":"k","value":{"intValue":"1"}}]').__bool__(),
        "scope attrs",
    )
    check(js.find('"schemaUrl":"https://s"').__bool__(), "scope schema url")
    check(js.find('"schemaUrl":"https://r"').__bool__(), "resource schema url")
    print("OTLP-GROUP-001 / OTLP-EMPTY-001 ok")

    var tg = List[SpanGroup]()
    tg.append(SpanGroup(r1, s1))
    tg.append(SpanGroup(r2, Scope("two", "2")))
    var sp = Span("n", List[UInt8](length=16, fill=1), List[UInt8](length=8, fill=2))
    sp.dropped_attributes_count = 4
    sp.flags = 256
    tg[1].spans.append(sp^)
    var tj = encode_trace_groups(tg)
    check(count(tj, '"scopeSpans"') == 1, "span groups")
    check(tj.find('"droppedAttributesCount":4').__bool__(), "dropped attrs")
    check(tj.find('"flags":256').__bool__(), "flags")
    print("OTLP-GROUP-002 ok")

    var mg = List[MetricGroup]()
    mg.append(MetricGroup(r1, s1))
    mg.append(MetricGroup(r2, Scope("two", "2")))
    var m = Metric.gauge("g")
    m.number_points.append(NumberDataPoint(1, UInt64(5)))
    mg[0].metrics.append(m.copy())
    mg[1].metrics.append(m^)
    var mj = encode_metric_groups(mg)
    check(count(mj, '"scopeMetrics"') == 2, "metric groups")
    print("OTLP-GROUP-003 ok")

    var ex = InMemorySpanExporter()
    var spans = ex.spans.copy()
    var tp = TracerProvider(ex^)
    var s = tp.tracer("lib.x", "3.1").start_span("w")
    s.end()
    tp.shutdown()
    check(spans[][0].has_scope and spans[][0].scope.name == "lib.x", "span scope name")
    check(spans[][0].scope.version == "3.1", "span scope version")
    var mp = MeterProvider()
    var c = mp.meter("lib.m", "0.2").counter(mp, "c")
    _ = c.add(mp, 1)
    var ms = mp.collect()
    check(
        ms[0].has_scope
        and ms[0].scope.name == "lib.m"
        and ms[0].scope.version == "0.2",
        "metric scope",
    )
    print("OTAP-SCOPE-001 ok")
