"""COL-1110..COL-1113: `service.telemetry.logs`: JSON lines have the real
collector's field shape (level, ts, msg, resource, plus fields; `caller`
omitted), console lines are `ts<TAB>level<TAB>msg[<TAB>{fields}]`, output_paths
and level filtering work, and failures/refusals are logged.

  tel_logs_check.py WORKDIR   (needs build/otelcol/otelcol-contrib and $MOJO_OTELCOL_BIN)"""
import json, os, re, signal, subprocess, sys, time, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
REAL = os.path.join(ROOT, "build/otelcol/otelcol-contrib")
OURS = os.environ["MOJO_OTELCOL_BIN"]
W = sys.argv[1]
os.makedirs(W, exist_ok=True)
bad = []


def check(c, m):
    if not c:
        bad.append(m)
        print("FAIL:", m)


def wait_port(port, p):
    import socket
    for _ in range(240):
        if p.poll() is not None:
            return
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.5).close()
            return
        except OSError:
            time.sleep(0.25)


def run(cmd, cfg_text, tag, port, after=None):
    cfg = os.path.join(W, tag + ".yaml")
    open(cfg, "w").write(cfg_text)
    p = subprocess.Popen(cmd + ["--config", cfg], cwd=ROOT, stdout=open(cfg + ".out", "w"), stderr=subprocess.STDOUT, start_new_session=True)
    try:
        wait_port(port, p)
        if after:
            after()
        time.sleep(0.5)
    finally:
        try: os.killpg(p.pid, signal.SIGTERM)
        except (ProcessLookupError, PermissionError): pass
        try: p.wait(timeout=20)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL); p.wait()


BASE = """
receivers:
  otlp:
    protocols:
      http: {endpoint: "127.0.0.1:%(port)d"}
exporters:
  file: {path: %(w)s/%(tag)s.out.jsonl}
service:
  telemetry:
    logs:
      level: %(level)s
      encoding: %(enc)s
      output_paths: [%(out)s]
  pipelines:
    logs: {receivers: [otlp], exporters: [file]}
"""


def cfg(tag, port, level="info", enc="json", out=None):
    return BASE % {"port": port, "w": W, "tag": tag, "level": level, "enc": enc, "out": out or (W + "/" + tag + ".log")}


def read_json(path):
    if not os.path.exists(path):
        return []
    return [json.loads(l) for l in open(path).read().splitlines() if l.strip()]


run([REAL], cfg("real", 14650), "real", 14650)
run([OURS], cfg("ours", 14651), "ours", 14651)
real, ours = read_json(W + "/real.log"), read_json(W + "/ours.log")
check(len(real) > 3 and len(ours) > 3, "log lines written (real=%d ours=%d)" % (len(real), len(ours)))
for r in ours:
    check({"level", "ts", "msg", "resource"} <= set(r), "ours has level/ts/msg/resource: %s" % list(r))
    check("caller" not in r, "caller omitted")
    check(re.match(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$", r["ts"]) is not None, "ts format " + r["ts"])
    check(r["level"] in ("debug", "info", "warn", "error"), "level")
    check(set(r["resource"]) == {"service.instance.id", "service.name", "service.version"}, "resource keys")
rk = set(real[0]) - {"caller"}
check(rk == {"level", "ts", "msg", "resource"}, "real base keys %s" % sorted(rk))
check(set(real[0]["resource"]) == set(ours[0]["resource"]), "same resource keys as the real collector")
msgs = [r["msg"] for r in ours]
check(any("Everything is ready" in m for m in msgs), "ready message (the real collector prints the same text)")
check(any("Everything is ready" in r["msg"] for r in real), "real ready message")
check(any(m.startswith("Starting mojo-otelcol") for m in msgs), "startup message")
check(any(m == "Starting shutdown..." for m in msgs) and any(m == "Shutdown complete." for m in msgs), "shutdown messages")
check(any(r["msg"] == "Starting receiver" and r.get("otelcol.component.id") == "otlp" for r in ours), "component start with otelcol.component.id")

# console encoding to stdout path + level filter
run([OURS], cfg("c", 14652, level="warn", enc="console", out=W + "/c.log"), "c", 14652)
txt = open(W + "/c.log").read() if os.path.exists(W + "/c.log") else ""
check(txt == "", "level warn hides info lines: %r" % txt[:200])
run([OURS], cfg("c2", 14653, level="info", enc="console", out=W + "/c2.log"), "c2", 14653)
lines = open(W + "/c2.log").read().splitlines()
check(len(lines) > 3 and all(re.match(r"^\d{4}-\d\d-\d\dT[\d:.]+Z\t(info|warn|error|debug)\t[^\t]+(\t\{.*\})?$", l) for l in lines), "console shape: %r" % lines[:2])
# default output is stderr: lands in the process output
run([OURS], (BASE % {"port": 14654, "w": W, "tag": "e", "level": "info", "enc": "json", "out": "stderr"}), "e", 14654)
errlines = [l for l in open(W + "/e.yaml.out").read().splitlines() if l.startswith("{")]
check(any(json.loads(l)["msg"].startswith("Starting mojo-otelcol") for l in errlines), "stderr output path")

# failures and refusals are logged
FAIL = """
receivers:
  otlp:
    protocols:
      http: {endpoint: "127.0.0.1:14655"}
exporters:
  otlphttp:
    endpoint: http://127.0.0.1:14659
    retry_on_failure: {enabled: false}
    sending_queue: {enabled: false}
service:
  telemetry:
    logs: {level: debug, encoding: json, output_paths: [%s/f.log]}
  pipelines:
    logs: {receivers: [otlp], exporters: [otlphttp]}
""" % W


def post():
    body = json.dumps({"resourceLogs": [{"scopeLogs": [{"logRecords": [{"body": {"stringValue": "x"}}]}]}]}).encode()
    try:
        urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:14655/v1/logs", data=body, headers={"content-type": "application/json"}), timeout=5).read()
    except Exception:
        pass


run([OURS], FAIL, "f", 14655, after=post)
fl = read_json(W + "/f.log")
check(any(r["level"] == "error" and r["msg"].startswith("Exporting failed") and r.get("exporter") == "otlphttp" and "error" in r for r in fl), "exporter failure logged with exporter and error: %s" % [r["msg"] for r in fl])
print("DIFFERENT" if bad else "IDENTICAL")
sys.exit(1 if bad else 0)
