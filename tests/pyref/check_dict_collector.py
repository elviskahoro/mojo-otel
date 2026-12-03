"""usage: check_dict_collector.py N. Validates the collector's decoded output
(/tmp/otelcol_dict_{logs,traces,metrics}.jsonl) against the data of
tests/pyref/dict_data.mojo."""
import json, sys, os
sys.path.insert(0, os.path.dirname(__file__))
from check_dict_lib import BASE, attrs_of

n = int(sys.argv[1])


def lines(sig):
    for line in open(f"/tmp/otelcol_dict_{sig}.jsonl"):
        yield json.loads(line)


def val(v):
    return v["stringValue"] if "stringValue" in v else int(v["intValue"])


def attrs(a):
    return {x["key"]: val(x["value"]) for x in a}


def res_ok(r):
    assert {"key": "service.name", "value": {"stringValue": "mojo-dict"}} in r["attributes"]


recs = []
for m in lines("logs"):
    for rl in m["resourceLogs"]:
        res_ok(rl["resource"])
        for sl in rl["scopeLogs"]:
            assert sl["scope"]["name"] == "mojo-otel"
            recs += sl["logRecords"]
assert len(recs) == n, len(recs)
for i, r in enumerate(recs):
    assert r["body"]["stringValue"] == f"line {i}", r
    assert r["severityText"] == ("INFO" if i % 3 else "WARN"), r
    assert int(r["timeUnixNano"]) == BASE + i
    assert attrs(r["attributes"]) == attrs_of(i), (i, r["attributes"])

mk = lambda ln, seed: bytes((seed * 16 + j) & 255 for j in range(ln)).hex()
spans = []
for m in lines("traces"):
    for rs in m["resourceSpans"]:
        res_ok(rs["resource"])
        for ss in rs["scopeSpans"]:
            spans += ss["spans"]
assert len(spans) == n, len(spans)
hx = lambda s: s.lower()
for i, s in enumerate(spans):
    assert s["name"] == f"op.{i % 7}", s
    assert hx(s["traceId"]) == mk(16, i // 4), (i, s["traceId"])
    assert hx(s["spanId"]) == mk(8, i)
    assert hx(s.get("parentSpanId", "")) == (mk(8, i - 1) if i % 2 else ""), (i, s)
    assert int(s["startTimeUnixNano"]) == BASE + i * 1000
    assert attrs(s["attributes"]) == attrs_of(i), (i, s["attributes"])

ms = []
for m in lines("metrics"):
    for rm in m["resourceMetrics"]:
        res_ok(rm["resource"])
        for sm in rm["scopeMetrics"]:
            ms += sm["metrics"]
assert len(ms) == n, len(ms)
for i, m in enumerate(ms):
    assert m["name"] == f"m.{i % 5}" and m["description"] == f"d.{i % 2}" and m["unit"] == "u", m
    dps = m["gauge"]["dataPoints"]
    assert len(dps) == 1
    assert int(dps[0]["asInt"]) == i and int(dps[0]["timeUnixNano"]) == BASE + i
    assert attrs(dps[0]["attributes"]) == attrs_of(i), (i, dps[0]["attributes"])
print("check_dict_collector ok", n)
