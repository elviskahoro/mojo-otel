"""SDK-METER-001 counter monotonicity / negative rejection.
SDK-METER-002 attribute order canonicalisation.
SDK-METER-003 histogram buckets, sum, count, min, max, default bounds.
SDK-METER-004 delta vs cumulative across collections.
SDK-METER-005 observable callbacks (counter, up-down, gauge; delta of observed).
SDK-METER-006 cardinality overflow (otel.metric.overflow=true).
SDK-METER-007 MetricReader force_flush / maybe_collect / shutdown."""

from mojo_otel.sdk.meter import *
from mojo_otel.sdk.metrics import Metric, Temporality
from mojo_otel.sdk.types import AnyValue, KeyValue
from tests.pyref.harness import check


def kv(k: String, v: String) -> List[KeyValue]:
    var l = List[KeyValue]()
    l.append(KeyValue(k, AnyValue(v)))
    return l^


def two(k1: String, v1: String, k2: String, v2: String) -> List[KeyValue]:
    var l = List[KeyValue]()
    l.append(KeyValue(k1, AnyValue(v1)))
    l.append(KeyValue(k2, AnyValue(v2)))
    return l^


struct Obs(ObserveCallbacks):
    var n: Int

    def __init__(out self, h: Observable, g: Observable):
        self.n = 0
        self.h = h.copy()
        self.g = g.copy()

    var h: Observable
    var g: Observable

    def observe(mut self, mut o: Observer) raises:
        self.n += 10
        o.observe(self.h, self.n, kv("k", "v"))
        o.observe(self.g, Float64(self.n) / 4.0)


struct Cap(MetricExporter):
    var got: List[Metric]
    var flushes: Int
    var down: Bool

    def __init__(out self):
        self.got = List[Metric]()
        self.flushes = 0
        self.down = False

    def emit(mut self, var m: Metric) raises:
        self.got.append(m^)

    def flush(mut self) raises:
        self.flushes += 1

    def shutdown(mut self) raises:
        self.down = True


def main() raises:
    var p = MeterProvider()
    var m = p.meter("t")

    # 001
    var c = m.counter(p, "reqs", "1", "requests")
    check(c.add(p, 5), "add")
    check(not c.add(p, -1), "negative rejected")
    check(not c.add(p, Float64(-0.5)), "negative double rejected")
    check(c.add(p, 2), "add2")
    var r = p.collect()
    check(len(r) == 1 and r[0].is_monotonic and r[0].unit == "1", "meta")
    check(r[0].temporality == Temporality.CUMULATIVE, "cum default")
    check(r[0].number_points[0].int_value == 7, "sum 7")
    var ud = m.up_down_counter(p, "inflight")
    ud.add(p, 3)
    ud.add(p, -5)
    r = p.collect()
    check(
        len(r) == 2 and not r[1].is_monotonic and r[1].number_points[0].int_value == -2,
        "updown",
    )
    print("SDK-METER-001 ok")

    # 002
    var p2 = MeterProvider()
    var c2 = p2.meter("t").counter(p2, "c")
    _ = c2.add(p2, 1, two("a", "1", "b", "2"))
    _ = c2.add(p2, 1, two("b", "2", "a", "1"))
    var r2 = p2.collect()
    check(len(r2[0].number_points) == 1, "one series")
    check(r2[0].number_points[0].int_value == 2, "merged")
    check(r2[0].number_points[0].attributes[0].key == "a", "sorted")
    print("SDK-METER-002 ok")

    # 003
    var p3 = MeterProvider()
    var b = List[Float64]()
    b.append(1.0)
    b.append(5.0)
    var h = p3.meter("t").histogram(p3, "lat", "ms", "", b^)
    for v in [0.5, 1.0, 3.0, 5.0, 9.0, 100.0]:
        h.record(p3, v)
    var r3 = p3.collect()
    var hp = r3[0].histogram_points[0].copy()
    check(hp.count == 6 and hp.sum == 118.5, "count/sum")
    check(hp.min == 0.5 and hp.max == 100.0, "min/max")
    check(len(hp.bucket_counts) == 3, "nb")
    check(
        hp.bucket_counts[0] == 2
        and hp.bucket_counts[1] == 2
        and hp.bucket_counts[2] == 2,
        "buckets",
    )
    var h2 = p3.meter("t").histogram(p3, "dflt")
    h2.record(p3, 7.0)
    r3 = p3.collect()
    check(len(r3[1].histogram_points[0].explicit_bounds) == 15, "default bounds")
    check(r3[1].histogram_points[0].bucket_counts[2] == 1, "7 in (5,10]")
    print("SDK-METER-003 ok")

    # 004
    var p4 = MeterProvider()
    p4.set_temporality(InstrumentKind.COUNTER, Temporality.DELTA)
    var dc = p4.meter("t").counter(p4, "d")
    var cc = p4.meter("t").up_down_counter(p4, "u")
    _ = dc.add(p4, 4)
    cc.add(p4, 4)
    var a = p4.collect_at(1000)
    check(
        a[0].temporality == Temporality.DELTA and a[0].number_points[0].int_value == 4,
        "delta1",
    )
    check(
        a[1].temporality == Temporality.CUMULATIVE
        and a[1].number_points[0].int_value == 4,
        "cum1",
    )
    _ = dc.add(p4, 3)
    cc.add(p4, 3)
    var bb = p4.collect_at(2000)
    check(bb[0].number_points[0].int_value == 3, "delta2")
    check(bb[0].number_points[0].start_time_unix_nano == 1000, "delta start")
    check(bb[0].number_points[0].time_unix_nano == 2000, "delta time")
    check(bb[1].number_points[0].int_value == 7, "cum2")
    check(
        bb[1].number_points[0].start_time_unix_nano
        == a[1].number_points[0].start_time_unix_nano,
        "cum start stable",
    )
    var idle = p4.collect_at(3000)
    check(
        len(idle) == 1 and idle[0].number_points[0].int_value == 7, "delta idle omitted"
    )
    print("SDK-METER-004 ok")

    # 005
    var p5 = MeterProvider()
    p5.set_temporality(InstrumentKind.OBSERVABLE_COUNTER, Temporality.DELTA)
    var oc = p5.meter("t").observable_counter(p5, "oc")
    var og = p5.meter("t").observable_gauge(p5, "og")
    var cb = Obs(oc, og)
    var x = p5.collect(cb, 10)
    check(x[0].number_points[0].int_value == 10 and x[0].is_monotonic, "obs1")
    check(x[1].number_points[0].double_value == 2.5, "gauge1")
    x = p5.collect(cb, 20)
    check(x[0].number_points[0].int_value == 10, "obs delta (20-10)")
    check(x[1].number_points[0].double_value == 5.0, "gauge2")
    print("SDK-METER-005 ok")

    # 006
    var p6 = MeterProvider(cardinality_limit=3)
    var c6 = p6.meter("t").counter(p6, "c")
    for i in range(6):
        _ = c6.add(p6, 1, kv("id", String(i)))
    var r6 = p6.collect()
    check(len(r6[0].number_points) == 3, "limit 3 series")
    var ov = r6[0].number_points[2].copy()
    check(
        ov.attributes[0].key == "otel.metric.overflow"
        and ov.attributes[0].value.i == 1,
        "overflow attr",
    )
    check(ov.int_value == 4, "overflow value")
    print("SDK-METER-006 ok")

    # 007
    var p7 = MeterProvider()
    var c7 = p7.meter("t").counter(p7, "c")
    var rd = MetricReader(Cap(), NoCallbacks(), 1000)
    _ = c7.add(p7, 1)
    var t0 = rd.last_collect
    check(not rd.maybe_collect(p7, t0 + 500), "not yet")
    check(rd.maybe_collect(p7, t0 + 1500), "interval elapsed")
    check(len(rd.exporter.got) == 1 and rd.exporter.flushes == 1, "exported")
    rd.force_flush(p7)
    check(len(rd.exporter.got) == 2, "force_flush")
    rd.shutdown(p7)
    check(rd.exporter.down and len(rd.exporter.got) == 3, "shutdown")
    print("SDK-METER-007 ok")
