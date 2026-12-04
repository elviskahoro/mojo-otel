"""COL-1005: the same OTLP/JSON files through the REAL collector's `otlpjsonfile`
receiver and through our `testdata` receiver (`path`), file exporter output
compared after flattening (resource+scope+item), sorted attribute lists and
dropped protojson defaults.

  td_diff.py WORKDIR   (needs build/otelcol/otelcol-contrib and $MOJO_OTELCOL_BIN)"""
import json, os, signal, subprocess, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
REAL = os.path.join(ROOT, "build/otelcol/otelcol-contrib")
OURS = os.environ["MOJO_OTELCOL_BIN"]
W = sys.argv[1]
os.makedirs(W, exist_ok=True)

GEN = """
receivers:
  testdata:
    logs: 23
    traces: 11
    metrics: 7
    records_per_batch: 5
exporters:
  file:
    path: %(w)s/gen.jsonl
service:
  pipelines:
    logs: {receivers: [testdata], exporters: [file]}
    traces: {receivers: [testdata], exporters: [file]}
    metrics: {receivers: [testdata], exporters: [file]}
"""
REAL_CFG = """
receivers:
  otlpjsonfile/l: {include: ["%(w)s/in.logs.jsonl"], start_at: beginning, include_file_name: false, include_file_path: false}
  otlpjsonfile/t: {include: ["%(w)s/in.traces.jsonl"], start_at: beginning, include_file_name: false, include_file_path: false}
  otlpjsonfile/m: {include: ["%(w)s/in.metrics.jsonl"], start_at: beginning, include_file_name: false, include_file_path: false}
exporters:
  file: {path: %(w)s/real.jsonl}
service:
  pipelines:
    logs: {receivers: [otlpjsonfile/l], exporters: [file]}
    traces: {receivers: [otlpjsonfile/t], exporters: [file]}
    metrics: {receivers: [otlpjsonfile/m], exporters: [file]}
"""
OURS_CFG = """
receivers:
  testdata/l: {path: "%(w)s/in.logs.jsonl", signal: logs}
  testdata/t: {path: "%(w)s/in.traces.jsonl", signal: traces}
  testdata/m: {paths: ["%(w)s/in.metrics.jsonl"]}
exporters:
  file: {path: %(w)s/ours.jsonl}
service:
  pipelines:
    logs: {receivers: [testdata/l], exporters: [file]}
    traces: {receivers: [testdata/t], exporters: [file]}
    metrics: {receivers: [testdata/m], exporters: [file]}
"""


def write(name, text):
    p = os.path.join(W, name)
    open(p, "w").write(text % {"w": W})
    return p


def norm(o):
    if isinstance(o, dict):
        d = {k: norm(v) for k, v in o.items()}
        for k in ("attributes", "values"):
            if isinstance(d.get(k), list) and all(isinstance(x, dict) and "key" in x for x in d[k]):
                d[k] = sorted(d[k], key=lambda x: x["key"])
        return {k: v for k, v in d.items() if v not in (0, "0", "", False, [], {}, 0.0)}
    if isinstance(o, list):
        return [norm(x) for x in o]
    return o


def flatten(path):
    out = []
    if not os.path.exists(path):
        return out
    for line in open(path).read().splitlines():
        if not line.strip():
            continue
        try:
            req = json.loads(line)
        except ValueError:
            continue  # partially written line
        for sig, sk, ik in (("resourceLogs", "scopeLogs", "logRecords"), ("resourceSpans", "scopeSpans", "spans"),
                            ("resourceMetrics", "scopeMetrics", "metrics")):
            for r in req.get(sig, []):
                for s in r.get(sk, []):
                    for it in s.get(ik, []):
                        out.append(json.dumps(norm({"sig": sig, "resource": r.get("resource", {}), "scope": s.get("scope", {}), "item": it}), sort_keys=True))
    return sorted(out)


def run(cmd, cfg, out, expect, real):
    p = subprocess.Popen(cmd + ["--config", cfg], cwd=ROOT, stdout=open(cfg + ".log", "w"), stderr=subprocess.STDOUT, start_new_session=True)
    try:
        deadline = time.time() + (60 if real else 120)
        while time.time() < deadline:
            time.sleep(0.5)
            if flatten(out) and len(flatten(out)) >= expect and (not real or True):
                time.sleep(1.5 if real else 0.2)
                break
            if p.poll() is not None:
                break
    finally:
        try: os.killpg(p.pid, signal.SIGTERM)
        except (ProcessLookupError, PermissionError): pass
        try: p.wait(timeout=20)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL); p.wait()


def main():
    for f in os.listdir(W):
        os.remove(os.path.join(W, f))
    gen = write("gen.yaml", GEN)
    subprocess.run([OURS, "--config", gen, "--exit-when-done"], cwd=ROOT, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
    by = {"resourceLogs": [], "resourceSpans": [], "resourceMetrics": []}
    for line in open(os.path.join(W, "gen.jsonl")).read().splitlines():
        for k in by:
            if '"%s"' % k in line:
                by[k].append(line)
    open(os.path.join(W, "in.logs.jsonl"), "w").write("\n".join(by["resourceLogs"]) + "\n")
    open(os.path.join(W, "in.traces.jsonl"), "w").write("\n".join(by["resourceSpans"]) + "\n")
    open(os.path.join(W, "in.metrics.jsonl"), "w").write("\n".join(by["resourceMetrics"]) + "\n")
    want = 23 + 11 + 7
    exp = flatten(os.path.join(W, "gen.jsonl"))
    assert len(exp) == want, (len(exp), want)
    run([REAL], write("real.yaml", REAL_CFG), os.path.join(W, "real.jsonl"), want, True)
    run([OURS, "--exit-when-done"], write("ours.yaml", OURS_CFG), os.path.join(W, "ours.jsonl"), want, False)
    a, b = flatten(os.path.join(W, "real.jsonl")), flatten(os.path.join(W, "ours.jsonl"))
    print("generated=%d real=%d ours=%d" % (len(exp), len(a), len(b)))
    if a == b == exp:
        print("IDENTICAL"); return 0
    for i in range(max(len(a), len(b))):
        x = a[i] if i < len(a) else None
        y = b[i] if i < len(b) else None
        if x != y:
            print("first difference at %d:\n real=%s\n ours=%s" % (i, str(x)[:500], str(y)[:500])); break
    print("DIFFERENT"); return 1


sys.exit(main())
