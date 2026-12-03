"""usage: check_delivery_collector.py logs|traces|metrics FILE... N (all FILEs
are summed: the output before and after the restart): every record
i<N ("hello i" log body, "span-i" span name, metric "load" point of reference
batch i) appears >=1 time in the collector output (duplicates allowed after a
restart). Lost records are an error unless MAX_LOST_PCT (env, default 0) allows a
small fraction: a SIGKILLed receiver loses batches it had already acked but not
yet written (acks are not durable), which no sender can prevent. Prints the
number of extra copies."""
import collections, json, os, sys
kind, paths, n = sys.argv[1], sys.argv[2:-1], int(sys.argv[-1])
seen = collections.Counter()
torn = 0
BASE = 1_700_000_000_000_000_000
import itertools
for line in itertools.chain.from_iterable(open(q) for q in paths):
    line = line.strip()
    if not line: continue
    try: d = json.loads(line)
    except ValueError:  # SIGKILL tore the last write of the first run
        torn += 1; continue
    if kind == "logs":
        for rl in d["resourceLogs"]:
            for sl in rl["scopeLogs"]:
                for r in sl["logRecords"]: seen[int(r["body"]["stringValue"].split()[1])] += 1
    elif kind == "traces":
        for rs in d["resourceSpans"]:
            for ss in rs["scopeSpans"]:
                for s in ss["spans"]: seen[int(s["name"].split("-")[1])] += 1
    else:
        for rm in d["resourceMetrics"]:
            for sm in rm["scopeMetrics"]:
                for m in sm["metrics"]:
                    if m["name"] == "load":
                        for p in m["gauge"]["dataPoints"]: seen[(int(p["timeUnixNano"]) - BASE) // 1000] += 1
missing = [i for i in range(n) if seen[i] == 0]
allowed = n * float(os.environ.get("MAX_LOST_PCT", "0")) / 100
assert len(missing) <= allowed, ("lost", len(missing), "allowed", allowed, missing[:10])
assert set(seen) <= set(range(n)), sorted(set(seen) - set(range(n)))[:5]
print("check_delivery_collector ok", kind, "records", n, "lost", len(missing), "duplicates", sum(seen.values()) - n, "torn_lines", torn)
