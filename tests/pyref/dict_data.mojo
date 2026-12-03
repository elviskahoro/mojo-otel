"""Reference data for the dictionary-encoding tests; mirrors
tests/pyref/check_dict_lib.py. Record/span/point `i` has 3 attributes: a
repeating key (`k{i%10}` -> `v{i%5}`), a unique key (`dyn.{i}` -> int i) and a
unique string value (`s` -> `val-{i}`), so the attribute `key` dictionary
overflows u8 after 256 records and the `str` dictionary grows steadily."""

from mojo_otel.sdk.metrics import Metric, NumberDataPoint
from mojo_otel.sdk.trace import Span, SpanKind
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord
from tests.pyref.metrics_data import ident

comptime BASE = 1_700_000_000_000_000_000


def dict_attrs(i: Int) -> List[KeyValue]:
    var a = List[KeyValue]()
    a.append(KeyValue("k" + String(i % 10), AnyValue("v" + String(i % 5))))
    a.append(KeyValue("dyn." + String(i), AnyValue(i)))
    a.append(KeyValue("s", AnyValue("val-" + String(i))))
    return a^


def dict_log(i: Int) -> LogRecord:
    var r = LogRecord("line " + String(i))
    r.time_unix_nano = UInt64(BASE + i)
    r.severity_text = "INFO" if i % 3 != 0 else "WARN"
    r.attributes = dict_attrs(i)
    return r^


def dict_span(i: Int) raises -> Span:
    var sp = Span(
        "op." + String(i % 7), ident(16, i // 4), ident(8, i), SpanKind.SERVER
    )
    sp.start_time_unix_nano = UInt64(BASE + i * 1000)
    sp.end_time_unix_nano = UInt64(BASE + i * 1000 + 500)
    if i % 2 == 1:
        sp.parent_span_id = ident(8, i - 1)
    sp.attributes = dict_attrs(i)
    return sp^


def dict_metric(i: Int) -> Metric:
    var g = Metric.gauge("m." + String(i % 5))
    g.description = "d." + String(i % 2)
    g.unit = "u"
    var p = NumberDataPoint(i, UInt64(BASE + i))
    p.attributes = dict_attrs(i)
    g.number_points.append(p^)
    return g^
