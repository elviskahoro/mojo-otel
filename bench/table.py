#!/usr/bin/env python3
"""BENCH-031: render bench/results/{before,after,real}.json as a markdown table.
    python3 bench/table.py"""
import json, os
D = os.path.join(os.path.dirname(os.path.abspath(__file__)), "results")


def load(n):
    p = os.path.join(D, n + ".json")
    return {(r["scenario"], r["proto"], r["signal"]): r for r in json.load(open(p))} if os.path.exists(p) else {}


before, after, real = load("before"), load("after"), load("real")
keys = list(after or real or before)
print("| scenario | input | signal | impl | records/s | MB/s wire | MB/s decoded | p50 ms | p99 ms | peak RSS MB | CPU % | rows landed |")
print("| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
names = {"ceiling": "(a) otlp>batch>nop", "clickhouse": "(b) otlp>batch>clickhouse", "otelarrow": "(c) otelarrow>batch>otelarrow"}
for k in keys:
    for label, src in (("mojo-otelcol before", before), ("mojo-otelcol after", after), ("otelcol-contrib", real)):
        r = src.get(k)
        if not r:
            continue
        lat = ("%.1f" % r["p50_ms"], "%.1f" % r["p99_ms"]) if r["p50_ms"] else ("-", "-")
        wire = "%.1f" % r["wire_mb_per_s"] if r["wire_mb_per_s"] else "-"
        raw = "%.1f" % r["raw_mb_per_s"] if r["raw_mb_per_s"] else "-"
        print("| %s | %s | %s | %s | %s | %s | %s | %s | %s | %d | %d | %s |" % (
            names[k[0]], k[1], k[2], label, format(r["records_per_s"], ","), wire, raw, lat[0], lat[1],
            r["peak_rss_mb"], r["cpu_pct"], r["landed"] or "-"))
