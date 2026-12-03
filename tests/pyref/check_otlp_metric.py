"""usage: check_otlp_metric.py FILE. Verifies a /v1/metrics request body
(unit test) or a collector JSONL line (e2e, with --e2e) for the hand-built
metrics of the OTLP-METRIC tests."""
import json, sys
e2e = "--e2e" in sys.argv
path = [a for a in sys.argv[1:] if a != "--e2e"][0]
if e2e:
    ms = {}
    for line in open(path):
        for rm in json.loads(line)["resourceMetrics"]:
            for sm in rm["scopeMetrics"]:
                for m in sm["metrics"]:
                    ms[m["name"]] = m
else:
    req = json.load(open(path))
    (rm,) = req["resourceMetrics"]
    assert rm["resource"]["attributes"] == [{"key": "service.name", "value": {"stringValue": "mt"}}]
    (sm,) = rm["scopeMetrics"]
    ms = {m["name"]: m for m in sm["metrics"]}

def temp(v): return {"AGGREGATION_TEMPORALITY_DELTA": 1, "AGGREGATION_TEMPORALITY_CUMULATIVE": 2}.get(v, v)
def f(x): return float(x)

assert sorted(ms) == ["eh", "g", "h", "s", "sm"], sorted(ms)
g = ms["g"]; assert g["unit"] == "By" and g["description"] == "gauge d"
p, = g["gauge"]["dataPoints"]
assert p["asInt"] == "-5"
assert p["timeUnixNano"] == "1700000000000000009"
assert p["attributes"] == [{"key": "a", "value": {"stringValue": "x"}}]
assert int(p.get("flags", 0)) == 1
ex, = p["exemplars"]
assert ex["asInt"] == "42" and ex["timeUnixNano"] == "1700000000000000010"
assert ex["traceId"] == "01" * 16 and ex["spanId"] == "02" * 8
assert ex["filteredAttributes"] == [{"key": "fa", "value": {"boolValue": True}}]

s = ms["s"]["sum"]
assert s["isMonotonic"] is True and temp(s["aggregationTemporality"]) == 1
p, = s["dataPoints"]
assert p["asDouble"] == 2.5 and p["startTimeUnixNano"] == "1700000000000000001"

h = ms["h"]["histogram"]
assert temp(h["aggregationTemporality"]) == 2
p, = h["dataPoints"]
assert p["count"] in ("6", "18446744073709551615"), p["count"]
assert [str(x) for x in p["bucketCounts"]] == ["1", "2", "3"]
assert [f(x) for x in p["explicitBounds"]] == [1.0, 10.0]
assert f(p["sum"]) == 12.25 and f(p["min"]) == 0.5 and f(p["max"]) == 11.0
ex, = p["exemplars"]; assert ex["asDouble"] == 3.5

e = ms["eh"]["exponentialHistogram"]
assert temp(e["aggregationTemporality"]) == 1
p, = e["dataPoints"]
assert p["scale"] == 3 and p["zeroCount"] == "2"
assert p["positive"]["offset"] == -4 and [str(x) for x in p["positive"]["bucketCounts"]] == ["1", "0", "5"]
assert p["negative"]["offset"] == 2 and [str(x) for x in p["negative"]["bucketCounts"]] == ["7"]
assert f(p["sum"]) == -1.5 and f(p["min"]) == -9.0 and f(p["max"]) == 8.0
assert f(p.get("zeroThreshold", 0)) == 0.001

sm_ = ms["sm"]["summary"]["dataPoints"][0]
assert sm_["count"] == "10" and f(sm_["sum"]) == 100.5
q = [(f(x.get("quantile", 0)), f(x.get("value", 0))) for x in sm_["quantileValues"]]
assert q == [(0.0, 1.0), (0.5, 5.0), (1.0, 20.0)], q
print("check_otlp_metric ok")
