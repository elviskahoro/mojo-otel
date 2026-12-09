"""SDK-EXPH-001 exponent mapping at scale <= 0 (powers of two on the upper edge).
SDK-EXPH-002 logarithm mapping at scale > 0.
SDK-EXPH-003 positive/negative/zero counts, zero threshold, min/max/sum/count,
NaN/Inf ignored.
SDK-EXPH-004 scale reduction when exceeding max_size (hand-checked).
SDK-EXPH-005 random inputs (fixed seed) match the Python reference in
tests/pyref/expref.py: scale, offsets, bucket counts, zero count.
SDK-EXPH-006 delta temporality resets the histogram; cumulative keeps it."""

from std.math import inf, nan
from mojo_otel.sdk.exphist import ExpHistState, exp_map_to_index
from mojo_otel.sdk.meter import *
from mojo_otel.sdk.metrics import MetricKind, Temporality
from mojo_otel.sdk.views import View
from tests.pyref.expgen import gen
from tests.pyref.harness import check, sh


def ints(l: List[UInt64]) -> String:
    var s = String("[")
    for i in range(len(l)):
        s += ("," if i > 0 else "") + String(l[i])
    return s + "]"


def run_case(
    name: String,
    seed: Int,
    n: Int,
    emin: Int,
    ecount: Int,
    max_size: Int,
    max_scale: Int,
    zt: Float64,
) raises:
    var p = MeterProvider()
    var v = View("lat")
    v.exponential_histogram(max_size, max_scale, zt)
    p.add_view(v^)
    var h = p.meter("t").histogram(p, "lat")
    var vals = gen(seed, n, emin, ecount)
    for i in range(len(vals)):
        h.record(p, vals[i])
    var ms = p.collect()
    check(len(ms) == 1 and ms[0].kind == MetricKind.EXP_HISTOGRAM, "exp metric")
    ref pt = ms[0].exp_histogram_points[0]
    var js = String('{"scale":') + String(pt.scale) + ',"zero":' + String(pt.zero_count)
    js += ',"count":' + String(pt.count) + ',"sum":' + String(pt.sum)
    js += ',"min":' + String(pt.min) + ',"max":' + String(pt.max)
    js += (
        ',"pos_offset":'
        + String(pt.positive.offset)
        + ',"pos":'
        + ints(pt.positive.bucket_counts)
    )
    js += (
        ',"neg_offset":'
        + String(pt.negative.offset)
        + ',"neg":'
        + ints(pt.negative.bucket_counts)
        + "}"
    )
    var path = "/tmp/exph_" + name + ".json"
    with open(path, "w") as f:
        f.write(js)
    check(
        sh("python3 -I tests/pyref/check_exphist.py " + name + " " + path) == 0,
        "python reference mismatch: " + name,
    )


def main() raises:
    # 001
    check(exp_map_to_index(1.0, 0) == -1, "1 -> -1")
    check(exp_map_to_index(2.0, 0) == 0, "2 -> 0")
    check(exp_map_to_index(1.5, 0) == 0, "1.5 -> 0")
    check(exp_map_to_index(4.0, 0) == 1, "4 -> 1")
    check(exp_map_to_index(0.5, 0) == -2, "0.5 -> -2")
    check(exp_map_to_index(5e-324, 0) == -1075, "subnormal min")
    check(exp_map_to_index(16.0, -2) == 0, "16 @ -2 -> 0 (1,16]")
    check(exp_map_to_index(17.0, -2) == 1, "17 @ -2 -> 1 (16,256]")
    check(exp_map_to_index(1.0, -2) == -1, "1 @ -2")
    print("SDK-EXPH-001 ok")
    # 002
    check(exp_map_to_index(2.0, 1) == 1, "2 @1 -> (1.414,2]")
    check(exp_map_to_index(1.0, 1) == -1, "1 @1")
    check(exp_map_to_index(1.5, 1) == 1, "1.5 @1 -> (1.414,2]")
    check(exp_map_to_index(1.2, 1) == 0, "1.2 @1 -> (1,1.414]")
    print("SDK-EXPH-002 ok")
    # 003
    var s = ExpHistState(160, 0, 0.5)
    for x in [1.0, 2.0, 3.0, -1.0, -8.0, 0.0, 0.25, -0.5, 100.0]:
        s.record(x)
    s.record(nan[DType.float64]())
    s.record(inf[DType.float64]())
    check(s.count == 9, "count ignores nan/inf")
    check(s.zero_count == 3, "zero bucket: 0, 0.25, -0.5")
    check(s.sum == 1.0 + 2.0 + 3.0 - 1.0 - 8.0 + 0.0 + 0.25 - 0.5 + 100.0, "sum")
    check(s.min == -8.0 and s.max == 100.0, "min/max")
    var pt = s.to_point(5)
    check(pt.positive.offset == -1, "pos offset")
    # 1 -> -1, 2 -> 0, 3 -> 1, 100 -> 6
    check(
        len(pt.positive.bucket_counts) == 8
        and pt.positive.bucket_counts[0] == 1
        and pt.positive.bucket_counts[7] == 1,
        "pos counts",
    )
    check(
        pt.negative.offset == -1 and len(pt.negative.bucket_counts) == 4,
        "neg window (-1 -> -1, -8 -> 2)",
    )
    check(pt.zero_threshold == 0.5, "zero threshold")
    print("SDK-EXPH-003 ok")
    # 004: max_size 4, scale 0: values 1,2,4,8 -> idx -1..2 fit; 16 -> idx 3 forces scale -1
    var t = ExpHistState(4, 0)
    for x in [1.0, 2.0, 4.0, 8.0]:
        t.record(x)
    check(t.scale == 0 and t.pos_offset == -1 and len(t.pos) == 4, "fits")
    t.record(16.0)
    check(t.scale == -1, "reduced to -1")
    # idx at -1: 1->-1, 2->0, 4->0, 8->1, 16->1  (>>1): -1:1, 0:2, 1:2
    check(
        t.pos_offset == -1
        and len(t.pos) == 3
        and t.pos[0] == 1
        and t.pos[1] == 2
        and t.pos[2] == 2,
        "merged buckets",
    )
    check(t.count == 5, "count")
    print("SDK-EXPH-004 ok")
    # 005
    run_case("wide", 1, 4000, -40, 80, 160, 20, 0.0)
    run_case("tiny", 2, 1500, -8, 16, 4, 3, 0.0)
    run_case("narrow", 3, 800, 3, 1, 160, 20, 0.0)
    run_case("zthr", 4, 2000, -20, 30, 64, 10, 0.001)
    run_case("huge", 5, 3000, -900, 1800, 20, 20, 0.0)
    print("SDK-EXPH-005 ok")
    # 006
    var p = MeterProvider()
    p.set_temporality(InstrumentKind.HISTOGRAM, Temporality.DELTA)
    var v = View("d")
    v.exponential_histogram()
    p.add_view(v^)
    var h = p.meter("t").histogram(p, "d")
    h.record(p, 3.0)
    var m1 = p.collect()
    check(
        m1[0].exp_histogram_points[0].count == 1
        and m1[0].temporality == Temporality.DELTA,
        "delta first",
    )
    h.record(p, 5.0)
    var m2 = p.collect()
    check(
        m2[0].exp_histogram_points[0].count == 1
        and m2[0].exp_histogram_points[0].sum == 5.0,
        "delta resets",
    )
    var p2 = MeterProvider()
    var v2 = View("c")
    v2.exponential_histogram()
    p2.add_view(v2^)
    var h2 = p2.meter("t").histogram(p2, "c")
    h2.record(p2, 3.0)
    _ = p2.collect()
    h2.record(p2, 5.0)
    var m3 = p2.collect()
    check(
        m3[0].exp_histogram_points[0].count == 2
        and m3[0].exp_histogram_points[0].sum == 8.0,
        "cumulative keeps",
    )
    print("SDK-EXPH-006 ok")
