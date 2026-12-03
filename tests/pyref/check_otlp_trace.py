"""usage: check_otlp_trace.py OUTDIR. Parses the request bodies the fake server
saw and compares them with the spans test_otlp_trace.mojo sent."""
import json, sys
d = sys.argv[1]
assert open(d + "/0.path").read() == "/v1/traces"
assert open(d + "/0.ctype").read() == "application/json"
req = json.load(open(d + "/0.body"))
(rs,) = req["resourceSpans"]
assert rs["resource"]["attributes"] == [{"key": "service.name", "value": {"stringValue": "tr"}}]
(ss,) = rs["scopeSpans"]
assert ss["scope"]["name"] == "mojo-otel"
sp = {s["name"]: s for s in ss["spans"]}
assert list(sp) == ["root", "child"], list(sp)
r, c = sp["root"], sp["child"]
assert r["traceId"] == "0102030405060708090a0b0c0d0e0f10" and r["spanId"] == "1112131415161718"
assert r["traceState"] == "a=b" and "parentSpanId" not in r
assert r["kind"] == 2
assert r["startTimeUnixNano"] == "1700000000000000001" and r["endTimeUnixNano"] == "18446744073709551615"
A = {a["key"]: a["value"] for a in r["attributes"]}
assert A == {"s": {"stringValue": 'q"\né'}, "i": {"intValue": "-9223372036854775808"},
             "b": {"boolValue": True}, "d": {"doubleValue": 0.5}}, A
(ev,) = r["events"]
assert ev["name"] == "ev" and ev["timeUnixNano"] == "1700000000000000002"
assert ev["attributes"] == [{"key": "k", "value": {"intValue": "7"}}]
(lk,) = r["links"]
assert lk["traceId"] == "a" * 32 and lk["spanId"] == "b" * 16 and lk["traceState"] == "x=y"
assert lk["attributes"] == [{"key": "l", "value": {"boolValue": False}}]
assert r["status"] == {"code": 2, "message": "boom"}
assert c["parentSpanId"] == "1112131415161718" and c["kind"] == 3
assert c["status"].get("code", 0) == 0 and not c["events"] and not c["links"]
print("check_otlp_trace ok")
