"""usage: check_col_pair.py ours real : both files hold the same OTLP/JSON data
(order and attribute order are not significant; defaults are normalised)."""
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
            l.sort(key=lambda e: e["key"])
        return l
    return x


def items(path):
    out = []
    for line in open(path):
        line = line.strip()
        if not line:
            continue
        d = json.loads(line)
        for sig, (rk, sk, ik) in {"logs": ("resourceLogs", "scopeLogs", "logRecords"),
                                  "traces": ("resourceSpans", "scopeSpans", "spans"),
                                  "metrics": ("resourceMetrics", "scopeMetrics", "metrics")}.items():
            for rs in d.get(rk, []):
                res = canon(rs.get("resource", {}))
                for ss in rs.get(sk, []):
                    scope = canon(ss.get("scope", {}))
                    for it in ss.get(ik, []):
                        out.append(json.dumps([sig, res, scope, canon(it)], sort_keys=True))
    return sorted(out)


a, b = items(sys.argv[1]), items(sys.argv[2])
if len(a) == 0:
    print("FAIL: no items in", sys.argv[1]); sys.exit(1)
if a != b:
    print("FAIL: %s has %d items, %s has %d" % (sys.argv[1], len(a), sys.argv[2], len(b)))
    for x, y in zip(a, b):
        if x != y:
            print(" ours:", x); print(" real:", y); break
    sys.exit(1)
print("ok %s == %s (%d items)" % (sys.argv[1], sys.argv[2], len(a)))
