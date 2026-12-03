"""Compare our file exporter output with the real collector's file exporter
output (same data, sent over OTAP and OTLP/HTTP). usage: ours real nlogs nspans nmetrics"""
import json
import sys

KEEP_WHOLE = {"value"}


def canon(x, keep=False):
    if isinstance(x, dict):
        out = {}
        for k, v in x.items():
            cv = canon(v, keep or k in KEEP_WHOLE)
            if not keep and cv in ("", 0, "0", [], {}, None, False):
                continue
            out[k] = cv
        return out
    if isinstance(x, list):
        l = [canon(v, keep) for v in x]
        if l and all(isinstance(e, dict) and "key" in e for e in l):
            l.sort(key=lambda e: e["key"])  # attribute order is not significant (OTAP sorts)
        return l
    return x


def items(path, signal):
    rk, sk, ik = {"logs": ("resourceLogs", "scopeLogs", "logRecords"),
                  "traces": ("resourceSpans", "scopeSpans", "spans"),
                  "metrics": ("resourceMetrics", "scopeMetrics", "metrics")}[signal]
    out = []
    for line in open(path):
        line = line.strip()
        if not line:
            continue
        d = json.loads(line)
        for rs in d.get(rk, []):
            res = canon(rs.get("resource", {}))
            for ss in rs.get(sk, []):
                scope = canon(ss.get("scope", {}))
                for it in ss.get(ik, []):
                    out.append(json.dumps([res, scope, canon(it)], sort_keys=True))
    return sorted(out)


def main():
    ours, real_prefix, nl, ns, nm = sys.argv[1:6]
    bad = 0
    for proto in ("arrow", "http"):
        for sig, n in (("logs", nl), ("traces", ns), ("metrics", nm)):
            o = [x for x in items(ours, sig)]
            r = items("/tmp/col_real_%s_%s.jsonl" % (proto, sig), sig)
            if len(r) != int(n):
                print("FAIL %s %s: real collector got %d items, want %s" % (proto, sig, len(r), n)); bad += 1
            elif o != r:
                print("FAIL %s %s: content differs" % (proto, sig))
                for a, b in zip(o, r):
                    if a != b:
                        print(" ours:", a); print(" real:", b); break
                bad += 1
            else:
                print("ok %s %s (%d items)" % (proto, sig, len(r)))
    sys.exit(1 if bad else 0)


main()
