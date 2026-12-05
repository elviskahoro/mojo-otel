"""COL-520..539: the REAL collector's prometheus receiver and mojo-otelcol scrape
the same Python targets (prom_target.py, ports 14831-14839); the file exporter
outputs are normalised and compared.

Normalisation: timestamps of scraped points -> "T" (explicit sample timestamps
are kept), scrape_duration_seconds value dropped, attribute lists sorted, metrics
and scopes sorted by name, data points sorted by attributes. Per job the first and
the last scrape are compared (the real receiver starts ~5 s late and staggers
scrapes, so scrape counts differ).
usage: prom_diff.py   (env MOJO_OTELCOL_BIN; run from the repo root)"""
import json, os, signal, subprocess, sys, time, textwrap

REAL = "build/otelcol/otelcol-contrib"
MOJO = os.environ.get("MOJO_OTELCOL_BIN", "build/mojo-otelcol")
TMP = "/tmp/prom_diff"
os.makedirs(TMP, exist_ok=True)

def job(name, port, extra="", interval="1s", timeout="1s", path=None):
    return textwrap.dedent("""\
        - job_name: %s
          scrape_interval: %s
          scrape_timeout: %s
          %s
          static_configs:
            - targets: ['127.0.0.1:%d']
              labels: {env: dev}
        """) % (name, interval, timeout, extra, port)

JOBS = "".join([
    job("full", 14831),
    job("honor", 14831, "honor_labels: true"),
    job("big", 14832, interval="4s", timeout="4s"),
    job("basic", 14833, "basic_auth: {username: admin, password: pw}"),
    job("bearer", 14833, "bearer_token: tok"),
    job("authz", 14833, "authorization: {type: Bearer, credentials: tok}"),
    job("noauth", 14833),
    job("slow", 14834, interval="2s", timeout="1s"),
    job("stale", 14835),
    job("down", 14839),
    job("e500", 14831, "metrics_path: /m500"),
])

def config(out, real):
    body = "".join("      " + l + "\n" for l in JOBS.splitlines())
    flush = "    flush_interval: 200ms\n" if real else ""
    return ("receivers:\n  prometheus:\n    config:\n      scrape_configs:\n" + body +
            "exporters:\n  file:\n    path: %s\n%s" % (out, flush) +
            "service:\n  pipelines:\n    metrics:\n      receivers: [prometheus]\n      exporters: [file]\n")

def run(cmd, cfg, out, secs):
    open(cfg[0], "w").write(cfg[1])
    if os.path.exists(out): os.remove(out)
    targets = [subprocess.Popen([sys.executable, "-I", "tests/pyref/prom_target.py", str(p), m], stderr=subprocess.DEVNULL)
               for p, m in ((14831, "full"), (14832, "big"), (14833, "auth"), (14834, "slow"), (14835, "stale"))]
    import socket
    for port in (14831, 14832, 14833, 14834, 14835):  # wait until every target accepts connections
        t0 = time.time()
        while True:
            try: socket.create_connection(("127.0.0.1", port), 0.5).close(); break
            except OSError:
                if time.time() - t0 > 30: raise SystemExit("target %d never came up" % port)
                time.sleep(0.1)
    log = open(out + ".log", "w")
    p = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT)
    time.sleep(secs)  # fixed scrape window by design: the first and last scrape per job are compared
    p.send_signal(signal.SIGTERM)
    try: p.wait(15)
    except subprocess.TimeoutExpired: p.kill()
    for t in targets: t.kill()
    for t in targets: t.wait()

KEEP = ("asDouble", "value", "sum", "quantile")

def norm(o):
    if isinstance(o, dict):
        d = {k: norm(v) for k, v in o.items()}
        if isinstance(d.get("attributes"), list):
            d["attributes"] = sorted(d["attributes"], key=lambda a: a["key"])
        for k in ("timeUnixNano", "startTimeUnixNano"):
            if k in d and int(d[k]) > 1_600_000_000_000_000_000:
                d[k] = "T"
        return {k: v for k, v in d.items() if k in KEEP or v not in (0, "0", "", False, [], {}, 0.0)}
    if isinstance(o, list):
        return [norm(x) for x in o]
    return o

def load(path):
    jobs = {}
    for line in open(path):
        if not line.strip(): continue
        merged = {}
        for rm in json.loads(line).get("resourceMetrics", []):
            k = json.dumps(norm(rm["resource"]), sort_keys=True)
            if k in merged: merged[k]["scopeMetrics"] += rm["scopeMetrics"]  # one rm per scope group in ours
            else: merged[k] = rm
        for rm in merged.values():
            rm = norm(rm)
            attrs = {a["key"]: a["value"] for a in rm["resource"]["attributes"]}
            name = attrs["service.name"]["stringValue"]
            for sm in rm["scopeMetrics"]:
                sm["metrics"].sort(key=lambda m: m["name"])
                for m in sm["metrics"]:
                    if m["name"] == "scrape_duration_seconds":
                        for dp in m["gauge"]["dataPoints"]: dp["asDouble"] = "X"
                    for kind in ("gauge", "sum", "histogram", "summary"):
                        if kind in m:
                            m[kind]["dataPoints"].sort(key=lambda d: json.dumps(d.get("attributes", []), sort_keys=True))
            rm["scopeMetrics"].sort(key=lambda s: s["scope"]["name"])
            jobs.setdefault(name, []).append(rm)
    return jobs

def diff(a, b, path=""):
    n = 0
    if isinstance(a, dict) and isinstance(b, dict):
        for k in sorted(set(a) | set(b)):
            if k not in a: print("  only in mojo:", path + "/" + k, json.dumps(b[k])[:200]); n += 1
            elif k not in b: print("  only in real:", path + "/" + k, json.dumps(a[k])[:200]); n += 1
            else: n += diff(a[k], b[k], path + "/" + k)
    elif isinstance(a, list) and isinstance(b, list):
        if len(a) != len(b):
            print("  length differs:", path, "real=%d mojo=%d" % (len(a), len(b))); n += 1
        for i, (x, y) in enumerate(zip(a, b)): n += diff(x, y, "%s[%d]" % (path, i))
    elif a != b:
        print("  differ:", path, "real=%s mojo=%s" % (json.dumps(a)[:200], json.dumps(b)[:200])); n += 1
    return n

def main():
    run([REAL, "--config", TMP + "/real.yaml"], (TMP + "/real.yaml", config(TMP + "/real.jsonl", True)), TMP + "/real.jsonl", 17)
    run([MOJO, "--config", TMP + "/mojo.yaml"], (TMP + "/mojo.yaml", config(TMP + "/mojo.jsonl", False)), TMP + "/mojo.jsonl", 12)
    r, m = load(TMP + "/real.jsonl"), load(TMP + "/mojo.jsonl")
    bad = 0
    for j in sorted(set(r) | set(m)):
        if j not in r or j not in m:
            print("job %s only in %s" % (j, "real" if j in r else "mojo")); bad += 1; continue
        for tag, idx in (("first", 0), ("last", -1)):
            n = diff(r[j][idx], m[j][idx], "%s/%s" % (j, tag))
            bad += n
        print("job %-7s real scrapes=%d mojo scrapes=%d" % (j, len(r[j]), len(m[j])))
    print("DIFFERENT" if bad else "IDENTICAL")
    sys.exit(1 if bad else 0)

main()
