"""usage: check_collector_out.py FILE N. Validates what the real collector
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
assert len(recs) == n, (len(recs), n)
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
