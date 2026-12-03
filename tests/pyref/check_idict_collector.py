"""usage: check_idict_collector.py N. E2E-IDICT-001: compares what the real
collector decoded (/tmp/otelcol_idict_{logs,traces,metrics}.jsonl) exactly with
the data of tests/pyref/idict_data.mojo (mirrored here). Attribute lists
compare order-insensitively; exemplars per data point compare in canonical
order (rows are sorted by value)."""
import json, sys, os
sys.path.insert(0, os.path.dirname(__file__))
from check_dict_lib import BASE, attrs_of

n = int(sys.argv[1])
BIG = [-(1 << 63), (1 << 63) - 1, -1, 0, 42]
big = lambda i: BIG[i % 5]


def lines(sig):
    for line in open(f"/tmp/otelcol_idict_{sig}.jsonl"):
        yield json.loads(line)


def val(v):
    if "stringValue" in v: return ("s", v["stringValue"])
    if "intValue" in v: return ("i", int(v["intValue"]))
    raise AssertionError(v)


def attrs(a):
    d = {x["key"]: val(x["value"]) for x in a or []}
    assert len(d) == len(a or []), a
    return d


I = lambda v: ("i", v)
S = lambda v: ("s", v)

recs = []
for m in lines("logs"):
    for rl in m["resourceLogs"]:
        assert S("mojo-idict") == val(next(a["value"] for a in rl["resource"]["attributes"] if a["key"] == "service.name"))
        for sl in rl["scopeLogs"]:
            recs += sl["logRecords"]
assert len(recs) == n, len(recs)
for i, r in enumerate(recs):
    assert r.get("severityNumber", 0) == i * 7, r
    want = I(i * 1000003 - 300000000) if i % 3 == 0 else I(big(i)) if i % 3 == 1 else S(f"line {i}")
    assert val(r["body"]) == want, (i, r["body"], want)
    assert int(r["timeUnixNano"]) == BASE + i
    assert attrs(r["attributes"]) == {"n": I(i % 4 * 1000000), "w": I(big(i + 2)), "dyn": I(i)}, (i, r["attributes"])

spans = []
for m in lines("traces"):
    for rs in m["resourceSpans"]:
        for ss in rs["scopeSpans"]:
            spans += ss["spans"]
assert len(spans) == n, len(spans)
for i, s in enumerate(spans):
    st = s.get("status", {})
    code = st.get("code", 0)
    code = {"STATUS_CODE_UNSET": 0, "STATUS_CODE_OK": 1, "STATUS_CODE_ERROR": 2}.get(code, code)
    assert code == i % 3, (i, st)
    assert st.get("message", "") == ("boom" if i % 3 == 2 else ""), (i, st)
    assert s["name"] == f"op.{i % 7}"
    assert attrs(s["attributes"]) == {k: (S(v) if isinstance(v, str) else I(v)) for k, v in attrs_of(i).items()}, (i, s["attributes"])

ms = []
for m in lines("metrics"):
    for rm in m["resourceMetrics"]:
        for sm in rm["scopeMetrics"]:
            ms += sm["metrics"]
assert len(ms) == n, len(ms)
ident = lambda ln, seed: bytes((seed * 16 + j) & 255 for j in range(ln)).hex()
canon = lambda e: (("i" if "i" in e else "d" if "d" in e else "-"), e.get("i", e.get("d", 0)), e["time"], json.dumps(e["attrs"], sort_keys=True))
for k, m in enumerate(ms):
    assert m["name"] == "im", m
    dps = m["gauge"]["dataPoints"]
    assert len(dps) == 1
    p = dps[0]
    assert int(p["asInt"]) == k and int(p["timeUnixNano"]) == BASE + k
    assert attrs(p["attributes"]) == {"n": I(k % 5), "w": I(big(k))}, p["attributes"]
    want = [dict(i=big(k), time=BASE + k, attrs={}, tid=ident(16, k % 3 + 1), sid=ident(8, k % 3 + 1)),
            dict(d=(k % 3) * 0.5, time=BASE + k + 1, attrs={})]
    if k % 4 == 0:
        want.append(dict(time=BASE + k + 2, attrs={}))
    want.append(dict(i=big(k + 1), time=BASE + k + 3, attrs={"x": I(k)}))
    got = []
    for e in p["exemplars"]:
        g = dict(time=int(e["timeUnixNano"]), attrs=attrs(e.get("filteredAttributes")))
        if "asInt" in e: g["i"] = int(e["asInt"])
        if "asDouble" in e: g["d"] = e["asDouble"]
        if "traceId" in e:
            g["tid"], g["sid"] = e["traceId"].lower(), e["spanId"].lower()
        got.append(g)
    assert sorted(got, key=canon) == sorted(want, key=canon), (k, got, want)
print("check_idict_collector ok", n)
