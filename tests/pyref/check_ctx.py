"""usage: check_ctx.py : checks /tmp/otelcol_ctx_*.jsonl (SDK-CTX-010, SDK-BG-010)."""
import json

def rows(path, top):
    for line in open(path):
        yield json.loads(line)[top]

spans = {}
for rss in rows("/tmp/otelcol_ctx_traces.jsonl", "resourceSpans"):
    for rs in rss:
        for ss in rs["scopeSpans"]:
            for s in ss["spans"]:
                spans[s["name"]] = s
assert sorted(spans) == ["db.query", "handle", "parse", "render"], sorted(spans)
h, p, d, r = (spans[n] for n in ("handle", "parse", "db.query", "render"))
assert h.get("parentSpanId", "") == ""
assert p["parentSpanId"] == h["spanId"]
assert d["parentSpanId"] == p["spanId"], "db.query nests under parse"
assert r["parentSpanId"] == h["spanId"], "render is back under handle"
assert len({s["traceId"] for s in spans.values()}) == 1
assert "recorded.only" not in spans and "dropped" not in spans

logs = [l["body"]["stringValue"]
        for rls in rows("/tmp/otelcol_ctx_logs.jsonl", "resourceLogs")
        for rl in rls for sl in rl["scopeLogs"] for l in sl["logRecords"]]
assert logs == ["tick-flushed log"], logs

names = {m["name"] for rms in rows("/tmp/otelcol_ctx_metrics.jsonl", "resourceMetrics")
         for rm in rms for sm in rm["scopeMetrics"] for m in sm["metrics"]}
assert "ctx.requests" in names, names
print("check_ctx ok")
