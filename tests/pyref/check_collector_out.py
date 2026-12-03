"""usage: check_collector_out.py FILE N [M]. Validates what the real collector
decoded from OTAP: record bodies, attributes, resource, timestamps."""
import json, sys
recs, res = [], []
for line in open(sys.argv[1]):
    for rl in json.loads(line)["resourceLogs"]:
        res.append(rl["resource"]["attributes"])
        for sl in rl["scopeLogs"]:
            assert sl["scope"]["name"] == "mojo-otel"
            recs += sl["logRecords"]
n = int(sys.argv[2])
m = int(sys.argv[3]) if len(sys.argv) > 3 else 0
assert len(recs) == n + m, (len(recs), n, m)
nested, recs = recs[n:], recs[:n]
assert all({"key": "service.name", "value": {"stringValue": "mojo-demo"}} in r for r in res)
for i, r in enumerate(recs):
    assert r["body"]["stringValue"] == f"hello {i}", r
    assert r["severityText"] == "INFO"
    assert int(r["timeUnixNano"]) == 1_700_000_000_000_000_000 + i
    attrs = {a["key"]: a["value"] for a in r["attributes"]}
    assert attrs == {"n": {"intValue": str(i)}, "ok": {"boolValue": True},
                     "f": {"doubleValue": 0.5 * i}, "s": {"stringValue": f"v{i % 3}"},
                     "y": {"bytesValue": "Af8="}}, attrs
print("check_collector_out ok", n)

if m:
    # OTAP-CBOR-004: nested map/array attrs and bodies, decoded by the collector
    sys.path.insert(0, __import__("os").path.dirname(__file__))
    from check_otap_cbor import expect_attrs, expect_body, from_json_any, to_json_any

    def norm(v):
        """The collector decodes CBOR maps into Go maps: key order is random,
        so compare kvlists order-insensitively (array order still matters)."""
        if isinstance(v, dict):
            if "kvlistValue" in v:
                vals = [{"key": e["key"], "value": norm(e["value"])} for e in v["kvlistValue"]["values"]]
                return {"kvlistValue": {"values": sorted(vals, key=lambda e: e["key"])}}
            if "arrayValue" in v:
                return {"arrayValue": {"values": [norm(e) for e in v["arrayValue"]["values"]]}}
        return v
    for i, r in enumerate(nested):
        got = {a["key"]: from_json_any(a["value"]) for a in r["attributes"]}
        assert got == expect_attrs(i), (i, got)
        assert from_json_any(r["body"]) == expect_body(i), (i, r["body"])
        assert norm(r["body"]) == norm(to_json_any(expect_body(i))), (i, r["body"])
    print("check_collector_out nested ok", m)
