"""usage: check_otlp_gzip_out.py FILE N. Collector-decoded OTLP/HTTP logs."""
import json, sys
recs = []
for line in open(sys.argv[1]):
    for rl in json.loads(line)["resourceLogs"]:
        assert {"key": "service.name", "value": {"stringValue": "mojo-demo"}} in rl["resource"]["attributes"]
        for sl in rl["scopeLogs"]:
            recs += sl["logRecords"]
assert len(recs) == int(sys.argv[2]), len(recs)
for i, r in enumerate(sorted(recs, key=lambda r: int(r["timeUnixNano"]))):
    assert r["body"]["stringValue"] == f"hello {i}", r
    assert r["severityText"] == "INFO"
    assert int(r["timeUnixNano"]) == 1_700_000_000_000_000_000 + i
    assert {a["key"]: a["value"] for a in r["attributes"]} == {"n": {"intValue": str(i)}}
print("check_otlp_gzip_out ok", len(recs))
