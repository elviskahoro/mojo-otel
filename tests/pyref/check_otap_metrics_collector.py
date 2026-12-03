"""usage: check_otap_metrics_collector.py FILE NBATCHES. Compares what the real
collector decoded from OTAP (file exporter JSON) exactly with the reference
metrics, in order, including resource, scope, metadata and data points."""
import json, sys, os
sys.path.insert(0, os.path.dirname(__file__))
from check_otap_metrics_data import metrics as expected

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
assert len(got) == len(want), (len(got), len(want))

def num(p, e):
    out = {"time": int(p["timeUnixNano"]), "start": int(p.get("startTimeUnixNano", 0)),
           "attrs": attrs(p.get("attributes"))}
    if "asInt" in p: out["int"] = int(p["asInt"])
    if "asDouble" in p: out["double"] = p["asDouble"]
    return out

for g, w in zip(got, want):
    assert g["name"] == w["name"], (g, w)
    assert g.get("description", "") == w["desc"], (g, w)
    assert g.get("unit", "") == w["unit"], (g, w)
    kind = w["kind"]
    assert [k for k in ("gauge", "sum", "histogram") if k in g] == [kind], g
    body = g[kind]
    dps = body["dataPoints"]
    assert len(dps) == len(w["points"]), (g, w)
    if kind != "gauge":
        assert body["aggregationTemporality"] == w["temp"], body
    if kind == "sum":
        assert body.get("isMonotonic", False) == w["mono"], body
    for p, wp in zip(dps, w["points"]):
        if kind == "histogram":
            assert int(p["timeUnixNano"]) == wp["time"] and int(p["startTimeUnixNano"]) == wp["start"]
            assert int(p["count"]) == wp["count"], (p, wp)
            assert p["sum"] == wp["sum"]
            assert [int(x) for x in p["bucketCounts"]] == wp["buckets"]
            assert p["explicitBounds"] == wp["bounds"]
            assert p.get("min") == wp.get("min") and p.get("max") == wp.get("max"), (p, wp)
            assert attrs(p.get("attributes")) == wp["attrs"]
        else:
            n = num(p, w)
            assert n["time"] == wp["time"] and n["start"] == wp.get("start", 0), (n, wp)
            assert n["attrs"] == wp["attrs"], (n, wp)
            assert n.get("int") == wp.get("int") and n.get("double") == wp.get("double"), (n, wp)
print("check_otap_metrics_collector ok", len(got), "metrics")
