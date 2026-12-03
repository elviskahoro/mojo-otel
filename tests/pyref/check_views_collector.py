"""usage: check_views_collector.py METRICS_JSONL TRACES_JSONL"""
import json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import expref

def anyv(v):
    for k in ("stringValue", "doubleValue", "boolValue"):
        if k in v: return v[k]
    return int(v["intValue"])

mets = {}  # name -> list of metrics over all batches (last batch wins below)
for line in open(sys.argv[1]):
    for rm in json.loads(line)["resourceMetrics"]:
        a = {x["key"]: anyv(x["value"]) for x in rm["resource"].get("attributes", [])}
        assert a == {"service.name": "views-e2e"}, a
        for sm in rm["scopeMetrics"]:
            for m in sm["metrics"]:
                mets.setdefault(m["name"], []).append(m)
names = set(mets)
want = {"requests_total", "requests_last", "duration_ms", "lat_wide", "lat_tiny", "lat_zthr", "lat_ex"}
assert not (names & {"reqs", "secret", "dur"}), names           # renamed / dropped
assert want <= names, (want - names, names)
def last(n): return mets[n][0]   # first export carries the data

def attrs(p): return {x["key"]: anyv(x["value"]) for x in p.get("attributes", [])}
def temp(s): return {"AGGREGATION_TEMPORALITY_DELTA": 1, "AGGREGATION_TEMPORALITY_CUMULATIVE": 2}.get(s, s)

# traces: span ids for exemplar linking
spans = {}
for line in open(sys.argv[2]):
    for rs in json.loads(line)["resourceSpans"]:
        for ss in rs["scopeSpans"]:
            for s in ss["spans"]:
                spans[s["name"]] = (s["traceId"], s["spanId"])
assert "handle" in spans, spans
tid, sid = spans["handle"]

# requests_total: renamed, described, attribute allow-list merged series
m = last("requests_total")
assert m["unit"] == "{request}" and m["description"] == "Requests served", m
assert m["sum"]["isMonotonic"] is True and temp(m["sum"]["aggregationTemporality"]) == 2
pts = {attrs(p)["route"]: p for p in m["sum"]["dataPoints"]}
assert set(pts) == {"/a", "/b"} and all(set(attrs(p)) == {"route"} for p in pts.values()), pts
assert int(pts["/a"]["asInt"]) == 7 and int(pts["/b"]["asInt"]) == 5
# exemplar: trace linked, dropped attribute (user) becomes a filtered attribute
for p in pts.values():
    ex = p["exemplars"]
    assert len(ex) == 1, ex
    assert ex[0]["traceId"] == tid and ex[0]["spanId"] == sid, (ex, tid, sid)
    fa = {x["key"]: anyv(x["value"]) for x in ex[0]["filteredAttributes"]}
    assert set(fa) == {"user"} and fa["user"] in ("u1", "u2", "u3"), fa
    assert int(ex[0]["asInt"]) in (3, 4, 5) and int(ex[0]["timeUnixNano"]) > 0

# second stream of the same instrument: last value gauge
g = last("requests_last")["gauge"]["dataPoints"]
assert sorted(int(p["asInt"]) for p in g) == [3, 4, 5], g
assert all(set(attrs(p)) == {"route", "user"} for p in g)

# duration_ms: explicit buckets override with aligned exemplars
h = last("duration_ms")["histogram"]
assert last("duration_ms")["unit"] == "ms"
dp = h["dataPoints"][0]
assert [int(x) for x in dp["bucketCounts"]] == [1, 1, 1], dp
assert [float(x) for x in dp["explicitBounds"]] == [10.0, 100.0]
ex = sorted(float(e.get("asDouble", 0)) for e in dp["exemplars"])
assert ex == [5.0, 50.0, 500.0], dp["exemplars"]
assert all(e["traceId"] == tid and e["spanId"] == sid for e in dp["exemplars"])

# exponential histograms vs the Python reference
for name, case in (("lat_wide", "wide"), ("lat_tiny", "tiny"), ("lat_zthr", "zthr")):
    d = last(name)["exponentialHistogram"]
    assert temp(d["aggregationTemporality"]) == 2
    p = d["dataPoints"][0]
    pos, neg = p.get("positive", {}), p.get("negative", {})
    got = dict(
        scale=p["scale"], zero=int(p.get("zeroCount", 0)), count=int(p["count"]),
        sum=p["sum"], min=p["min"], max=p["max"],
        pos_offset=pos.get("offset", 0), pos=[int(x) for x in pos.get("bucketCounts", [])],
        neg_offset=neg.get("offset", 0), neg=[int(x) for x in neg.get("bucketCounts", [])],
    )
    _, ref = expref.case(case)
    expref.compare(name, got, ref)
    print("collector exp histogram", name, "matches reference, scale", ref["scale"])
    assert not p.get("exemplars")

d = last("lat_ex")["exponentialHistogram"]["dataPoints"][0]
assert int(d["count"]) == 2 and len(d["exemplars"]) == 1
e = d["exemplars"][0]
assert e["traceId"] == tid and e["spanId"] == sid and e["asDouble"] in (3.0, 6.0), e
print("collector output ok")
