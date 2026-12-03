import json
def load(sig, key):
    out = []
    for line in open(f"/tmp/otelcol_tel_{sig}.jsonl"):
        for r in json.loads(line)[key]:
            assert {"key": "service.name", "value": {"stringValue": "tel-demo"}} in r["resource"]["attributes"]
            out.append(r)
    return out
logs = load("logs", "resourceLogs")[0]["scopeLogs"][0]["logRecords"]
assert [l["body"]["stringValue"] for l in logs] == ["hello from telemetry"], logs
spans = load("traces", "resourceSpans")[0]["scopeSpans"][0]["spans"]
assert spans[0]["name"] == "work" and {"key": "k", "value": {"stringValue": "v"}} in spans[0]["attributes"], spans
m = load("metrics", "resourceMetrics")[0]["scopeMetrics"][0]["metrics"][0]
assert m["name"] == "requests" and m["sum"]["dataPoints"][0]["asInt"] == "3", m
print("check_telemetry ok")
