"""Reference data for the integer dictionary e2e test (E2E-IDICT-001); mirrored
by tests/pyref/check_idict_collector.py."""

from mojo_otel.sdk.metrics import Exemplar, Metric, NumberDataPoint
from mojo_otel.sdk.trace import Span, SpanKind, Status
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord
from tests.pyref.dict_data import BASE, dict_attrs, dict_span
from tests.pyref.metrics_data import ident

comptime I64_MIN = -9223372036854775807 - 1
comptime I64_MAX = 9223372036854775807


def big(i: Int) -> Int:
    var t = List[Int]()
    t.append(I64_MIN)
    t.append(I64_MAX)
    t.append(-1)
    t.append(0)
    t.append(42)
    return t[i % 5]


def idict_log(i: Int) -> LogRecord:
    """severity_number i*7 (> 256 distinct: Dict u8 -> u16 reset), body int /
    string, three int attributes."""
    var r = LogRecord("x", severity_number=i * 7)
    r.time_unix_nano = UInt64(BASE + i)
    if i % 3 == 0:
        r.set_body(AnyValue(i * 1000003 - 300000000))
    elif i % 3 == 1:
        r.set_body(AnyValue(big(i)))
    else:
        r.set_body(AnyValue("line " + String(i)))
    r.attributes.append(KeyValue("n", AnyValue(i % 4 * 1000000)))
    r.attributes.append(KeyValue("w", AnyValue(big(i + 2))))
    r.attributes.append(KeyValue("dyn", AnyValue(i)))
    return r^


def idict_span(i: Int) raises -> Span:
    var sp = dict_span(i)
    sp.status = Status(i % 3, "boom" if i % 3 == 2 else "")
    return sp^


def idict_metric(n: Int) -> Metric:
    """Gauge with one point and four exemplars: int, double, (no value when
    n % 4 == 0), int with an int filtered attribute. Values repeat across
    points so sorting by value forms delta runs."""
    var g = Metric.gauge("im")
    var p = NumberDataPoint(n, UInt64(BASE + n))
    p.attributes.append(KeyValue("n", AnyValue(n % 5)))
    p.attributes.append(KeyValue("w", AnyValue(big(n))))
    var e1 = Exemplar(big(n), UInt64(BASE + n))
    e1.trace_id = ident(16, n % 3 + 1)
    e1.span_id = ident(8, n % 3 + 1)
    p.exemplars.append(e1^)
    p.exemplars.append(Exemplar(Float64(n % 3) * 0.5, UInt64(BASE + n + 1)))
    if n % 4 == 0:
        var e = Exemplar(0, UInt64(BASE + n + 2))
        e.has_value = False
        p.exemplars.append(e^)
    var e2 = Exemplar(big(n + 1), UInt64(BASE + n + 3))
    e2.filtered_attributes.append(KeyValue("x", AnyValue(n)))
    p.exemplars.append(e2^)
    g.number_points.append(p^)
    return g^
