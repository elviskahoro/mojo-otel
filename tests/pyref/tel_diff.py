"""COL-1100/1101: the same pipeline and traffic through the REAL collector and
ours; compare the `otelcol_*` metric families at /metrics (names, types, label
keys, receiver/exporter counter values).

  tel_diff.py WORKDIR   (needs build/otelcol/otelcol-contrib and $MOJO_OTELCOL_BIN)"""
import http.server, json, os, re, signal, subprocess, sys, threading, time, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
REAL = os.path.join(ROOT, "build/otelcol/otelcol-contrib")
OURS = os.environ["MOJO_OTELCOL_BIN"]
W = sys.argv[1]
os.makedirs(W, exist_ok=True)
SINK, RECV, METR = 14640, 14641, 14642
LEVEL = os.environ.get("TEL_LEVEL", "detailed")

COMMON = """
receivers:
  otlp:
    protocols:
      http: {endpoint: "127.0.0.1:%(recv)d"}
processors:
  batch: {timeout: 200ms}
exporters:
  otlphttp:
    endpoint: http://127.0.0.1:%(sink)d
service:
  telemetry:
%(tel)s
  pipelines:
    logs: {receivers: [otlp], processors: [batch], exporters: [otlphttp]}
    traces: {receivers: [otlp], processors: [batch], exporters: [otlphttp]}
    metrics: {receivers: [otlp], processors: [batch], exporters: [otlphttp]}
"""
REAL_TEL = """    metrics:
      level: %s
      readers:
        - pull:
            exporter:
              prometheus: {host: 127.0.0.1, port: %d, without_scope_info: true}""" % (LEVEL, METR)
OURS_TEL = """    metrics:
      level: %s
      address: "127.0.0.1:%d"
""" % (LEVEL, METR)

BODIES = {
    "logs": {"resourceLogs": [{"resource": {"attributes": [{"key": "service.name", "value": {"stringValue": "s"}}]}, "scopeLogs": [{"logRecords": [{"timeUnixNano": "1", "body": {"stringValue": "a"}}, {"timeUnixNano": "2", "body": {"stringValue": "b"}}]}]}]},
    "traces": {"resourceSpans": [{"scopeSpans": [{"spans": [{"traceId": "0102030405060708090a0b0c0d0e0f10", "spanId": "0102030405060708", "name": "x", "startTimeUnixNano": "1", "endTimeUnixNano": "2"}]}]}]},
    "metrics": {"resourceMetrics": [{"scopeMetrics": [{"metrics": [{"name": "m", "gauge": {"dataPoints": [{"timeUnixNano": "1", "asInt": "5"}]}}]}]}],},
}


class Sink(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("content-length", 0))
        self.rfile.read(n)
        self.send_response(200)
        self.send_header("content-type", self.headers.get("content-type", "application/x-protobuf"))
        self.end_headers()
        self.wfile.write(b"{}" if "json" in self.headers.get("content-type", "") else b"")
    def log_message(self, *a): pass


def get(url):
    try:
        return urllib.request.urlopen(url, timeout=3).read().decode()
    except Exception:
        return None


def families(text):
    fams = {}
    for line in text.splitlines():
        if line.startswith("# TYPE "):
            _, _, name, typ = line.split()
            fams[name] = {"type": typ, "labels": set(), "samples": {}}
    for line in text.splitlines():
        if not line or line.startswith("#"):
            continue
        m = re.match(r'^([a-zA-Z_:][a-zA-Z0-9_:]*)(\{(.*)\})? (\S+)$', line)
        name, lbl, val = m.group(1), m.group(3) or "", m.group(4)
        base = name
        for suf in ("_bucket", "_sum", "_count"):
            if name.endswith(suf) and name[: -len(suf)] in fams and fams[name[: -len(suf)]]["type"] == "histogram":
                base = name[: -len(suf)]
        if base not in fams:
            continue
        keys = set(re.findall(r'([a-zA-Z_][a-zA-Z0-9_]*)="', lbl)) - {"le"}
        fams[base]["labels"] |= keys
        if base == name:
            fams[base]["samples"][lbl] = float(val)
    return fams


def run(cmd, tel, tag):
    cfg = os.path.join(W, tag + ".yaml")
    open(cfg, "w").write(COMMON % {"recv": RECV, "sink": SINK, "tel": tel})
    p = subprocess.Popen(cmd + ["--config", cfg], cwd=ROOT, stdout=open(cfg + ".log", "w"), stderr=subprocess.STDOUT, start_new_session=True)
    try:
        for _ in range(240):
            time.sleep(0.5)
            if p.poll() is not None:
                raise SystemExit("%s exited early, see %s.log" % (tag, cfg))
            if get("http://127.0.0.1:%d/metrics" % METR) is not None:
                break
        for sig, body in BODIES.items():
            req = urllib.request.Request("http://127.0.0.1:%d/v1/%s" % (RECV, sig), data=json.dumps(body).encode(), headers={"content-type": "application/json"})
            urllib.request.urlopen(req, timeout=5).read()
        for _ in range(60):  # batch timeout + export: poll until all three signals are sent
            time.sleep(0.25)
            f = families(get("http://127.0.0.1:%d/metrics" % METR))
            if all(n in f and sum(f[n]["samples"].values()) >= 1 for n in ("otelcol_exporter_sent_log_records", "otelcol_exporter_sent_spans", "otelcol_exporter_sent_metric_points")):
                break
        return families(get("http://127.0.0.1:%d/metrics" % METR))
    finally:
        try: os.killpg(p.pid, signal.SIGTERM)
        except (ProcessLookupError, PermissionError): pass
        try: p.wait(timeout=20)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL); p.wait()
        time.sleep(0.5)


srv = http.server.ThreadingHTTPServer(("127.0.0.1", SINK), Sink)
threading.Thread(target=srv.serve_forever, daemon=True).start()
real = run([REAL], REAL_TEL, "real")
ours = run([OURS], OURS_TEL, "ours")
srv.shutdown()

rn = {n for n in real if n.startswith("otelcol_")}
on = {n for n in ours if n.startswith("otelcol_")}
bad = 0
print("only in ours (not in the real collector at this level):", sorted(on - rn))
print("only in real (not implemented):", sorted(rn - on))
for n in sorted(rn & on):
    if real[n]["type"] != ours[n]["type"]:
        print("TYPE differs", n, real[n]["type"], ours[n]["type"]); bad += 1
    if real[n]["labels"] - {"server_address", "server_port", "url_path"} != ours[n]["labels"]:
        print("LABELS differ", n, sorted(real[n]["labels"]), sorted(ours[n]["labels"])); bad += 1
    if re.match(r"otelcol_(receiver_(accepted|refused)|exporter_sent|exporter_queue_capacity)", n):
        rv = sorted(real[n]["samples"].values()); ov = sorted(ours[n]["samples"].values())
        if rv != ov:
            print("VALUES differ", n, real[n]["samples"], ours[n]["samples"]); bad += 1
need = ["otelcol_receiver_accepted_log_records", "otelcol_receiver_accepted_spans", "otelcol_receiver_accepted_metric_points",
        "otelcol_exporter_sent_log_records", "otelcol_exporter_sent_spans", "otelcol_exporter_sent_metric_points",
        "otelcol_process_uptime", "otelcol_process_memory_rss", "otelcol_process_cpu_seconds"]
need += ["otelcol_exporter_queue_size", "otelcol_exporter_queue_capacity"]
if LEVEL != "basic":
    need += ["otelcol_processor_batch_batch_send_size", "otelcol_processor_batch_timeout_trigger_send"]
for n in need:
    if n not in on:
        print("MISSING in ours:", n); bad += 1
    if n not in rn:
        print("(not in real:", n, ")")
print("DIFFERENT" if bad else "IDENTICAL")
sys.exit(1 if bad else 0)
