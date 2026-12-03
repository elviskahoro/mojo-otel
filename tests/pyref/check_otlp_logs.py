"""usage: check_otlp_logs.py DIR EXPECTED_REQUESTS EXPECTED_RECORDS"""
import json, sys, glob
d, nreq, nrec = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
bodies = sorted(glob.glob(f"{d}/*.body"))
assert len(bodies) == nreq, (len(bodies), nreq)
total = 0
for b in bodies:
    doc = json.load(open(b))
    rl = doc["resourceLogs"][0]
    assert {"key": "service.name", "value": {"stringValue": "demo"}} in rl["resource"]["attributes"]
    sl = rl["scopeLogs"][0]
    assert sl["scope"]["name"] == "mojo-otel"
    for rec in sl["logRecords"]:
        assert rec["body"]["stringValue"].startswith("line ")
        assert rec["severityNumber"] == 9
        assert int(rec["timeUnixNano"]) >= 1_700_000_000_000_000_000
        total += 1
assert total == nrec, (total, nrec)
