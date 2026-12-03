"""usage: check_tracer_collector.py OUT.jsonl MANIFEST. Checks the collector's
decoded spans against what the Tracer API produced (SDK-TRACE-020)."""
import json, sys

def val(v):
    (k, x), = v.items()
    return int(x) if k == "intValue" else x

def attrs(lst):
    return {a["key"]: val(a["value"]) for a in lst or []}

want, win = {}, None
for line in open(sys.argv[2]):
    p = line.split()
    if p[0] == "WINDOW":
        win = (int(p[1]), int(p[2]))
    else:
        name = " ".join(p[:-3])
        want[name] = dict(trace=p[-3], span=p[-2], parent="" if p[-1] == "-" else p[-1])

got = {}
for line in open(sys.argv[1]):
    for rs in json.loads(line)["resourceSpans"]:
        assert attrs(rs["resource"]["attributes"])["service.name"] == "tracer-e2e"
        for ss in rs["scopeSpans"]:
            for s in ss["spans"]:
                got[s["name"]] = s
assert sorted(got) == sorted(want), (sorted(got), sorted(want))
for n, w in want.items():
    s = got[n]
    assert s["traceId"] == w["trace"], (n, s["traceId"])
    assert s["spanId"] == w["span"], n
    assert s.get("parentSpanId", "") == w["parent"], (n, s.get("parentSpanId"))
    st, en = int(s["startTimeUnixNano"]), int(s["endTimeUnixNano"])
    assert win[0] <= st <= en <= win[1], (n, st, en, win)
    for e in s.get("events", []):
        assert st <= int(e["timeUnixNano"]) <= en, (n, "event time")

# OTLP JSON kinds: 1 internal 2 server 3 client 4 producer 5 consumer
kinds = {"GET /orders": 2, "db.query": 3, "serialize": 1, "handle": 5, "failing": 4}
for n, k in kinds.items():
    assert got[n].get("kind", 0) == k, (n, got[n].get("kind"))

r = got["GET /orders"]
assert attrs(r["attributes"]) == {"http.method": "GET", "http.status_code": 200,
                                  "cache.hit": False, "ratio": 0.75}, r["attributes"]
assert r["status"]["code"] in (1, "STATUS_CODE_OK"), r["status"]
(ev,) = r["events"]
assert ev["name"] == "cache.miss" and attrs(ev["attributes"]) == {"key": "user:1"}
(lk,) = r["links"]
assert lk["traceId"] == "4bf92f3577b34da6a3ce929d0e0e4736" and lk["spanId"] == "00f067aa0ba902b7"
assert attrs(lk["attributes"]) == {"link.reason": "follows-from"}

d = got["db.query"]
assert attrs(d["attributes"]) == {"db.system": "postgres"}
assert d["status"]["code"] in (2, "STATUS_CODE_ERROR") and d["status"]["message"] == "connection reset"
(ev,) = d["events"]
assert ev["name"] == "exception"
assert attrs(ev["attributes"]) == {"exception.type": "IOError", "exception.message": "connection reset"}

assert attrs(got["serialize"]["attributes"]) == {"bytes": 1024}
h = got["handle"]
assert h["traceState"] == "congo=t61rcWkgMzE" and attrs(h["attributes"]) == {"msg.id": 42}
f = got["failing"]
assert f["status"]["code"] in (2, "STATUS_CODE_ERROR") and f["status"]["message"] == "kaboom"
assert f["events"][0]["name"] == "exception"
assert "parentSpanId" not in f or f["parentSpanId"] == ""
print("check_tracer_collector ok", len(got))
