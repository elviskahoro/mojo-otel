"""usage: check_meter_collector.py FILE T0 T1 (unix nanos window)."""
import json, sys
t0, t1 = int(sys.argv[2]) - 1_000_000, int(sys.argv[3]) + 1_000_000

def anyv(v):
    for k in ("stringValue", "doubleValue", "boolValue"):
        if k in v: return v[k]
    return int(v["intValue"])

batches = []  # one list of metrics per export batch
for line in open(sys.argv[1]):
    ms = []
    for rm in json.loads(line)["resourceMetrics"]:
        a = {x["key"]: anyv(x["value"]) for x in rm["resource"].get("attributes", [])}
        assert a == {"service.name": "meter-demo"}, a
        for sm in rm["scopeMetrics"]:
            ms += sm["metrics"]
    batches.append(ms)
flat = [m for b in batches for m in b]
# shutdown() flushes a third time: cumulative counter + gauge only
assert len(flat) == 10, len(flat)
last = {m['name']: m for m in flat[8:]}
assert set(last) == {'meter.requests', 'meter.temp'}, list(last)
assert int(last['meter.requests']['sum']['dataPoints'][0]['asInt']) == 10
assert last['meter.temp']['gauge']['dataPoints'][0]['asDouble'] == 22.5
rounds = [{m["name"]: m for m in flat[:4]}, {m["name"]: m for m in flat[4:8]}]

def pt(m, kind):
    d = m[kind]["dataPoints"]
    assert len(d) == 1, d
    return d[0]

def attrs(p): return {x["key"]: anyv(x["value"]) for x in p.get("attributes", [])}
def tm(p, key="timeUnixNano"):
    v = int(p.get(key, 0)); assert t0 <= v <= t1, (key, v, t0, t1); return v

TEMP_DELTA, TEMP_CUM = 1, 2
def temp(s): return {"AGGREGATION_TEMPORALITY_DELTA": 1, "AGGREGATION_TEMPORALITY_CUMULATIVE": 2}[s] if isinstance(s, str) else s

exp_req, exp_inf, exp_buckets, exp_hist = [7, 10], [3, -2], [[1, 1, 1], [0, 1, 0]], [(555, 3, 5, 500), (20, 1, 20, 20)]
exp_temp = [21.5, 22.5]
times = []
starts = []
for i, r in enumerate(rounds):
    m = r["meter.requests"]
    assert m["unit"] == "1" and m["description"] == "requests"
    assert m["sum"]["isMonotonic"] is True and temp(m["sum"]["aggregationTemporality"]) == TEMP_CUM
    p = pt(m, "sum"); assert int(p["asInt"]) == exp_req[i]
    assert attrs(p) == {"route": "x", "a": 1}, attrs(p)
    ts = tm(p); starts.append(tm(p, "startTimeUnixNano"))
    times.append(ts)

    m = r["meter.inflight"]
    assert m["unit"] == "{req}" and not m["sum"].get("isMonotonic", False)
    assert temp(m["sum"]["aggregationTemporality"]) == TEMP_DELTA
    p = pt(m, "sum"); assert int(p["asInt"]) == exp_inf[i]
    if i == 1: assert tm(p, "startTimeUnixNano") >= 0 and int(p["startTimeUnixNano"]) <= int(p["timeUnixNano"])

    m = r["meter.latency"]
    assert m["unit"] == "ms" and temp(m["histogram"]["aggregationTemporality"]) == TEMP_DELTA
    p = pt(m, "histogram")
    assert [int(x) for x in p["bucketCounts"]] == exp_buckets[i], p
    assert [float(x) for x in p["explicitBounds"]] == [10.0, 100.0]
    s, c, mn, mx = exp_hist[i]
    assert p["sum"] == s and int(p["count"]) == c and p["min"] == mn and p["max"] == mx, p
    tm(p); tm(p, "startTimeUnixNano")

    m = r["meter.temp"]
    assert m["unit"] == "Cel"
    p = pt(m, "gauge"); assert p["asDouble"] == exp_temp[i]; tm(p)

assert starts[0] == starts[1], starts          # cumulative start is stable
assert times[1] > times[0], times
p2 = pt(rounds[1]["meter.latency"], "histogram")
assert int(p2["startTimeUnixNano"]) >= times[0] - 1_000_000_000 and int(p2["startTimeUnixNano"]) <= int(p2["timeUnixNano"])
print("collector output ok")
