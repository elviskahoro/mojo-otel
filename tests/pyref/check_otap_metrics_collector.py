"""usage: check_otap_metrics_collector.py FILE NBATCHES [NRICH]. Compares what the real
collector decoded from OTAP (file exporter JSON) exactly with the reference
metrics, in order, including resource, scope, metadata and data points."""
import json, sys, os
sys.path.insert(0, os.path.dirname(__file__))
from check_otap_metrics_data import metrics as expected, rich

def anyv(v):
    if "stringValue" in v: return v["stringValue"]
    if "intValue" in v: return int(v["intValue"])
    if "doubleValue" in v: return v["doubleValue"]
    if "boolValue" in v: return v["boolValue"]
    raise AssertionError(v)

def attrs(lst): return {a["key"]: anyv(a["value"]) for a in lst or []}

got, res = [], []
for line in open(sys.argv[1]):
    for rm in json.loads(line)["resourceMetrics"]:
        res.append(attrs(rm["resource"].get("attributes")))
        for sm in rm["scopeMetrics"]:
            assert sm["scope"]["name"] == "mojo-otel" and sm["scope"]["version"] == "0.1.0", sm["scope"]
            got += sm["metrics"]
assert all(r == {"service.name": "mojo-demo"} for r in res), res

want = []
for b in range(int(sys.argv[2])):
    want += expected(b)
for b in range(int(sys.argv[3]) if len(sys.argv) > 3 else 0):
    want += rich(b)
assert len(got) == len(want), (len(got), len(want))

KEY = {"gauge": "gauge", "sum": "sum", "histogram": "histogram",
       "exp_histogram": "exponentialHistogram", "summary": "summary"}


def num(p, e):
    out = {"time": int(p["timeUnixNano"]), "start": int(p.get("startTimeUnixNano", 0)),
           "attrs": attrs(p.get("attributes"))}
    if "asInt" in p: out["int"] = int(p["asInt"])
    if "asDouble" in p: out["double"] = p["asDouble"]
    return out

def common(p, wp):
    assert int(p["timeUnixNano"]) == wp["time"], (p, wp)
    assert int(p.get("startTimeUnixNano", 0)) == wp.get("start", 0), (p, wp)
    assert attrs(p.get("attributes")) == wp["attrs"], (p, wp)
    assert p.get("flags", 0) == wp.get("flags", 0), (p, wp)
    ges, wes = p.get("exemplars", []), wp.get("exemplars", [])
    assert len(ges) == len(wes), (ges, wes)
    # exemplar rows are sorted by value (spec 6.4.3): compare per data point
    # in canonical order, not input order.
    ges = sorted(ges, key=lambda e: (("asInt" in e, "asDouble" in e), float(e.get("asInt", e.get("asDouble", 0))), int(e["timeUnixNano"])))
    wes = sorted(wes, key=lambda e: (("int" in e, "double" in e), float(e.get("int", e.get("double", 0))), e["time"]))
    for ge, we in zip(ges, wes):
        assert int(ge["timeUnixNano"]) == we["time"], (ge, we)
        assert attrs(ge.get("filteredAttributes")) == we["attrs"], (ge, we)
        assert ge.get("spanId") == we["span"] and ge.get("traceId") == we["trace"], (ge, we)
        assert ("asInt" in ge) == ("int" in we) and ("asDouble" in ge) == ("double" in we), (ge, we)
        if "int" in we: assert int(ge["asInt"]) == we["int"], (ge, we)
        if "double" in we: assert ge["asDouble"] == we["double"], (ge, we)


def buckets(b):
    return (int(b.get("offset", 0)), [int(x) for x in b.get("bucketCounts", [])])


for g, w in zip(got, want):
    assert g["name"] == w["name"], (g, w)
    assert g.get("description", "") == w["desc"], (g, w)
    assert g.get("unit", "") == w["unit"], (g, w)
    kind = w["kind"]
    assert [k for k in ("gauge", "sum", "histogram", "exponentialHistogram", "summary") if k in g] == [KEY[kind]], g
    body = g[KEY[kind]]
    dps = body["dataPoints"]
    assert len(dps) == len(w["points"]), (g, w)
    if kind not in ("gauge", "summary"):
        assert body["aggregationTemporality"] == w["temp"], body
    if kind == "sum":
        assert body.get("isMonotonic", False) == w["mono"], body
    for p, wp in zip(dps, w["points"]):
        common(p, wp)
        if kind == "summary":
            assert int(p.get("count", 0)) == wp["count"] and p.get("sum", 0.0) == wp["sum"], (p, wp)
            qv = [(q.get("quantile", 0.0), q.get("value", 0.0)) for q in p.get("quantileValues", [])]
            assert qv == wp["quantiles"], (qv, wp)
        elif kind == "exp_histogram":
            assert int(p["count"]) == wp["count"] and p["sum"] == wp["sum"], (p, wp)
            assert p.get("scale", 0) == wp["scale"] and int(p.get("zeroCount", 0)) == wp["zero"], (p, wp)
            assert p.get("zeroThreshold", 0.0) == wp["zthr"], (p, wp)
            assert buckets(p.get("positive", {})) == wp["pos"], (p, wp)
            assert buckets(p.get("negative", {})) == wp["neg"], (p, wp)
            assert p.get("min") == wp.get("min") and p.get("max") == wp.get("max"), (p, wp)
        elif kind == "histogram":
            assert int(p["count"]) == wp["count"], (p, wp)
            assert p["sum"] == wp["sum"]
            assert [int(x) for x in p["bucketCounts"]] == wp["buckets"]
            assert p["explicitBounds"] == wp["bounds"]
            assert p.get("min") == wp.get("min") and p.get("max") == wp.get("max"), (p, wp)
        else:
            n = num(p, w)
            assert n.get("int") == wp.get("int") and n.get("double") == wp.get("double"), (n, wp)
print("check_otap_metrics_collector ok", len(got), "metrics")
