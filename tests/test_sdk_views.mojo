"""SDK-VIEW-001 name pattern (* wildcard, case-insensitive) and kind filter.
SDK-VIEW-002 rename / description / unit override.
SDK-VIEW-003 attribute allow-list drops other attributes and merges series.
SDK-VIEW-004 aggregation override (LAST_VALUE, SUM, EXPLICIT_HISTOGRAM,
EXPONENTIAL_HISTOGRAM, DROP).
SDK-VIEW-005 several matching views make several streams; no match keeps the
default stream.
SDK-VIEW-006 a rename is ignored when the pattern has a wildcard."""

from mojo_otel.sdk.meter import *
from mojo_otel.sdk.metrics import Metric, MetricKind, Temporality
from mojo_otel.sdk.types import AnyValue, KeyValue
from mojo_otel.sdk.views import View, glob_match
from tests.pyref.harness import check


def two(a: String, b: String) -> List[KeyValue]:
    var l = List[KeyValue]()
    l.append(KeyValue("a", AnyValue(a)))
    l.append(KeyValue("b", AnyValue(b)))
    return l^


def find(ms: List[Metric], name: String) -> Int:
    for i in range(len(ms)):
        if ms[i].name == name:
            return i
    return -1


def main() raises:
    # 001
    check(glob_match("*", "anything"), "star")
    check(glob_match("http.*.duration", "HTTP.server.Duration"), "mid star, case")
    check(not glob_match("http.*.duration", "http.server.count"), "no match")
    check(
        glob_match("a*b*c", "aXXbYYc") and not glob_match("a*b*c", "aXXbYY"),
        "two stars",
    )
    check(glob_match("exact", "exact") and not glob_match("exact", "exact2"), "exact")
    var p = MeterProvider()
    p.add_view(View("req*", InstrumentKind.COUNTER, "", "viewed"))
    var m = p.meter("t")
    var c = m.counter(p, "reqs")
    var u = m.up_down_counter(p, "reqs_updown")
    _ = c.add(p, 1)
    u.add(p, 1)
    var ms = p.collect()
    check(
        ms[find(ms, "reqs")].description == "viewed"
        and ms[find(ms, "reqs_updown")].description == "",
        "kind filter: only the counter is matched",
    )
    print("SDK-VIEW-001 ok")
    # 002
    var p2 = MeterProvider()
    p2.add_view(View("lat", -1, "latency_seconds", "Request latency", "s"))
    var h = p2.meter("t").histogram(p2, "lat", "ms", "old")
    h.record(p2, 1.0)
    var m2 = p2.collect()
    check(
        len(m2) == 1
        and m2[0].name == "latency_seconds"
        and m2[0].unit == "s"
        and m2[0].description == "Request latency",
        "rename",
    )
    print("SDK-VIEW-002 ok")
    # 003
    var p3 = MeterProvider()
    var v3 = View("hits")
    var keys = List[String]()
    keys.append("a")
    v3.keep_attributes(keys^)
    p3.add_view(v3^)
    var c3 = p3.meter("t").counter(p3, "hits")
    _ = c3.add(p3, 1, two("x", "1"))
    _ = c3.add(p3, 2, two("x", "2"))
    _ = c3.add(p3, 4, two("y", "1"))
    var m3 = p3.collect()
    check(len(m3[0].number_points) == 2, "series merged to 2")
    var sx = 0
    for i in range(len(m3[0].number_points)):
        ref pt = m3[0].number_points[i]
        check(len(pt.attributes) == 1 and pt.attributes[0].key == "a", "only a kept")
        if pt.attributes[0].value.s == "x":
            sx = pt.int_value
    check(sx == 3, "x = 1 + 2")
    print("SDK-VIEW-003 ok")
    # 004
    var p4 = MeterProvider()
    var vl = View("g")
    vl.last_value()
    p4.add_view(vl^)
    var vh = View("e")
    var bs = List[Float64]()
    bs.append(10.0)
    vh.explicit_histogram(bs^)
    p4.add_view(vh^)
    var vs = View("hs")
    vs.sum()
    p4.add_view(vs^)
    var vx = View("x")
    vx.exponential_histogram(8, 4)
    p4.add_view(vx^)
    var vd = View("dropme")
    vd.drop()
    p4.add_view(vd^)
    var mt = p4.meter("t")
    var g = mt.counter(p4, "g")
    var e = mt.counter(p4, "e")
    var hs = mt.histogram(p4, "hs")
    var x = mt.histogram(p4, "x")
    var dr = mt.counter(p4, "dropme")
    _ = g.add(p4, 5)
    _ = g.add(p4, 7)
    _ = e.add(p4, 5)
    _ = e.add(p4, 50)
    hs.record(p4, 1.5)
    hs.record(p4, 2.0)
    x.record(p4, 3.0)
    _ = dr.add(p4, 1)
    var m4 = p4.collect()
    check(len(m4) == 4 and find(m4, "dropme") == -1, "drop removes the stream")
    var ig = find(m4, "g")
    check(
        m4[ig].kind == MetricKind.GAUGE and m4[ig].number_points[0].int_value == 7,
        "last value",
    )
    var ie = find(m4, "e")
    check(m4[ie].kind == MetricKind.HISTOGRAM, "counter as histogram")
    ref hp = m4[ie].histogram_points[0]
    check(
        hp.count == 2
        and hp.bucket_counts[0] == 1
        and hp.bucket_counts[1] == 1
        and len(hp.explicit_bounds) == 1,
        "bounds",
    )
    var ih = find(m4, "hs")
    check(
        m4[ih].kind == MetricKind.SUM
        and m4[ih].is_monotonic
        and m4[ih].number_points[0].double_value == 3.5,
        "histogram as sum",
    )
    var ix = find(m4, "x")
    check(
        m4[ix].kind == MetricKind.EXP_HISTOGRAM
        and m4[ix].exp_histogram_points[0].count == 1,
        "exp histogram",
    )
    print("SDK-VIEW-004 ok")
    # 005
    var p5 = MeterProvider()
    p5.add_view(View("dup", -1, "dup_a"))
    var v5 = View("dup", -1, "dup_b")
    v5.last_value()
    p5.add_view(v5^)
    var c5 = p5.meter("t").counter(p5, "dup")
    var other = p5.meter("t").counter(p5, "other")
    _ = c5.add(p5, 3)
    _ = other.add(p5, 1)
    var m5 = p5.collect()
    check(len(m5) == 3, "two streams for dup plus default for other")
    var ia = find(m5, "dup_a")
    var ib = find(m5, "dup_b")
    check(
        ia >= 0 and ib >= 0 and find(m5, "other") >= 0 and find(m5, "dup") == -1,
        "stream names",
    )
    check(m5[ia].kind == MetricKind.SUM and m5[ib].kind == MetricKind.GAUGE, "kinds")
    print("SDK-VIEW-005 ok")
    # 006
    var p6 = MeterProvider()
    p6.add_view(View("w*", -1, "nope"))
    var c6 = p6.meter("t").counter(p6, "wx")
    _ = c6.add(p6, 1)
    var m6 = p6.collect()
    check(m6[0].name == "wx", "rename ignored with wildcard")
    print("SDK-VIEW-006 ok")
