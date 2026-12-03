"""usage: check_stream_collector.py FILE N: every record "hello i" (i<N) is in
the collector output exactly once with intact attributes (order-insensitive:
the collector processes concurrent batches in parallel)."""
import json, sys
recs = []
for line in open(sys.argv[1]):
    for rl in json.loads(line)["resourceLogs"]:
        assert {"key": "service.name", "value": {"stringValue": "mojo-demo"}} in rl["resource"]["attributes"]
        for sl in rl["scopeLogs"]: recs += sl["logRecords"]
n = int(sys.argv[2])
assert len(recs) == n, (len(recs), n)
recs.sort(key=lambda r: int(r["timeUnixNano"]))
for i, r in enumerate(recs):
    assert r["body"]["stringValue"] == f"hello {i}", r
    assert int(r["timeUnixNano"]) == 1_700_000_000_000_000_000 + i
    a = {x["key"]: x["value"] for x in r["attributes"]}
    assert a["n"] == {"intValue": str(i)} and a["y"] == {"bytesValue": "Af8="}, a
print("check_stream_collector ok", n)
