"""usage: check_col_out.py file signal name1,name2,... : the OTLP/JSON lines in
`file` hold exactly these log bodies / span names / metric names (any order)."""
import json
import sys

path, sig, want = sys.argv[1], sys.argv[2], sorted(w for w in sys.argv[3].split(",") if w)
rk, sk, ik = {"logs": ("resourceLogs", "scopeLogs", "logRecords"),
              "traces": ("resourceSpans", "scopeSpans", "spans"),
              "metrics": ("resourceMetrics", "scopeMetrics", "metrics")}[sig]
got = []
try:
    lines = open(path).read().splitlines()
except FileNotFoundError:
    lines = []
for line in lines:
    if not line.strip():
        continue
    d = json.loads(line)
    for rs in d.get(rk, []):
        for ss in rs.get(sk, []):
            for it in ss.get(ik, []):
                got.append(it["body"]["stringValue"] if sig == "logs" else it["name"])
got.sort()
if got != want:
    print("MISMATCH %s %s: got %s want %s" % (path, sig, got, want))
    sys.exit(1)
print("ok", path, sig, len(got))
