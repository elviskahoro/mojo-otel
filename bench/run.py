#!/usr/bin/env python3
"""BENCH-020: scenario driver. Starts mojo-otelcol / otelcol-contrib (same pipeline
shapes), drives them with loadgen.py / loadgen_otap, samples /proc for RSS and CPU.

    run.py [--impl ours,real] [--scenarios ceiling,clickhouse,otelarrow] [--records N]
Results: bench/results/<impl>.json (one list of rows) and a markdown table on stdout."""
import argparse, json, os, signal, subprocess, sys, time, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = {"ours": os.environ.get("MOJO_OTELCOL_BIN", ROOT + "/build/mojo-otelcol"),
       "real": ROOT + "/build/otelcol/otelcol-contrib"}
CH = ROOT + "/build/clickhouse/clickhouse"
LOADGEN_OTAP = ROOT + "/build/loadgen_otap"
GRPC, HTTP, OTAP, SINK, CH_HTTP, CH_TCP = 14700, 14701, 14702, 14710, 14720, 14721
TMP = "/tmp/bench"

REAL_TEL = "  telemetry:\n    metrics:\n      level: none\n    logs:\n      level: error\n"


def cfg(impl, scenario, signals, workers=1):
    tel = ("service:\n" + REAL_TEL) if impl == "real" else "service:\n"
    if impl == "ours" and workers != 1:
        tel += "  workers: %s\n" % workers
    pipes = ""
    if scenario == "ceiling":
        rx = "receivers:\n  otlp:\n    protocols:\n      grpc:\n        endpoint: 127.0.0.1:%d\n        max_recv_msg_size_mib: 64\n      http:\n        endpoint: 127.0.0.1:%d\n" % (GRPC, HTTP)
        rx = rx.replace("        max_recv_msg_size_mib: 64\n", "        max_recv_msg_size_mib: 64\n" if True else "")
        ex = "exporters:\n  nop: {}\n"
        for s in signals:
            pipes += "    %s:\n      receivers: [otlp]\n      processors: [batch]\n      exporters: [nop]\n" % s
    elif scenario == "clickhouse":
        rx = "receivers:\n  otlp:\n    protocols:\n      grpc:\n        endpoint: 127.0.0.1:%d\n        max_recv_msg_size_mib: 64\n      http:\n        endpoint: 127.0.0.1:%d\n" % (GRPC, HTTP)
        if impl == "ours":
            ex = "exporters:\n  clickhouse:\n    endpoint: http://127.0.0.1:%d\n    database: bench\n    create_schema: true\n" % CH_HTTP
        else:
            ex = ("exporters:\n  clickhouse:\n    endpoint: tcp://127.0.0.1:%d\n    database: bench\n    create_schema: true\n"
                  "    timeout: 60s\n    sending_queue:\n      enabled: false\n    retry_on_failure:\n      enabled: false\n") % CH_TCP
        for s in signals:
            pipes += "    %s:\n      receivers: [otlp]\n      processors: [batch]\n      exporters: [clickhouse]\n" % s
    elif scenario == "otelarrow":
        rx = "receivers:\n  otelarrow:\n    protocols:\n      grpc:\n        endpoint: 127.0.0.1:%d\n" % OTAP
        ex = "exporters:\n  otelarrow:\n    endpoint: 127.0.0.1:%d\n    tls:\n      insecure: true\n    compression: zstd\n" % SINK
        if impl == "real":
            ex += "    arrow:\n      num_streams: 1\n    sending_queue:\n      enabled: false\n"
        for s in signals:
            pipes += "    %s:\n      receivers: [otelarrow]\n      processors: [batch]\n      exporters: [otelarrow]\n" % s
    elif scenario == "sink":
        rx = "receivers:\n  otelarrow:\n    protocols:\n      grpc:\n        endpoint: 127.0.0.1:%d\n" % SINK
        ex = "exporters:\n  nop: {}\n"
        for s in signals:
            pipes += "    %s:\n      receivers: [otelarrow]\n      exporters: [nop]\n" % s
    proc = "processors:\n  batch:\n    send_batch_size: 8192\n    timeout: 200ms\n"
    return rx + proc + ex + tel + "  pipelines:\n" + pipes


def start(impl, name, text):
    os.makedirs(TMP, exist_ok=True)
    path = "%s/%s.yaml" % (TMP, name)
    open(path, "w").write(text)
    log = open("%s/%s.log" % (TMP, name), "w")
    p = subprocess.Popen([BIN[impl], "--config", path] if impl == "ours" else [BIN[impl], "--config", path],
                         stdout=log, stderr=subprocess.STDOUT)
    return p


def wait_port(port, secs=30):
    import socket
    end = time.time() + secs
    while time.time() < end:
        try:
            socket.create_connection(("127.0.0.1", port), 0.5).close()
            return True
        except OSError:
            time.sleep(0.1)
    return False


def _one_stats(pid):
    st = open("/proc/%d/stat" % pid).read().rsplit(")", 1)[1].split()
    hwm = 0
    for l in open("/proc/%d/status" % pid):
        if l.startswith("VmHWM"):
            hwm = int(l.split()[1]) / 1024.0
    return int(st[11]) + int(st[12]), hwm, int(st[1])


def proc_stats(pid):
    """CPU seconds and summed peak RSS of `pid` and its child processes (the
    mojo-otelcol workers). Workers restarted between two samples are not counted."""
    ticks, hwm, _ = _one_stats(pid)
    for d in os.listdir("/proc"):
        if d.isdigit() and int(d) != pid:
            try:
                t, h, ppid = _one_stats(int(d))
            except (OSError, IndexError):
                continue
            if ppid == pid:
                ticks += t
                hwm += h
    return ticks / os.sysconf("SC_CLK_TCK"), hwm


def stop(p):
    if p.poll() is None:
        p.send_signal(signal.SIGTERM)
        try:
            p.wait(15)
        except subprocess.TimeoutExpired:
            p.kill()


def ch_query(sql):
    return urllib.request.urlopen("http://127.0.0.1:%d/" % CH_HTTP, data=sql.encode()).read().decode().strip()


def start_ch():
    subprocess.run(["pkill", "-x", "clickhouse"])
    time.sleep(1)
    subprocess.run(["rm", "-rf", TMP + "/ch"])
    os.makedirs(TMP + "/ch/data")
    subprocess.Popen([CH, "server", "--", "--path=" + TMP + "/ch/data/", "--http_port=%d" % CH_HTTP,
                      "--tcp_port=%d" % CH_TCP, "--listen_host=127.0.0.1", "--logger.console=0",
                      "--logger.log=" + TMP + "/ch/ch.log", "--logger.errorlog=" + TMP + "/ch/err.log"],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     cwd=TMP + "/ch")  # ClickHouse writes access/ and preprocessed_configs/ into its cwd
    for _ in range(300):
        try:
            urllib.request.urlopen("http://127.0.0.1:%d/ping" % CH_HTTP).read()
            return
        except Exception:
            time.sleep(0.2)
    raise SystemExit("clickhouse did not start")


def run_load(cmd):
    out = subprocess.run(cmd, capture_output=True, text=True)
    if out.returncode != 0:
        sys.stderr.write(out.stderr[-2000:])
    return json.loads(out.stdout.strip().splitlines()[-1])


def one(impl, scenario, proto, signal_, records, batch, rows, workers=1, conns=4):
    name = "%s_%s_%s_%s_w%s" % (impl, scenario, proto, signal_, workers)
    p = start(impl, name, cfg(impl, scenario, [signal_], workers))
    sink = None
    if scenario == "otelarrow":
        sink = start("real", "sink_" + name, cfg("real", "sink", [signal_]))
        wait_port(SINK)
    if scenario == "clickhouse":
        start_ch()
        urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:%d/" % CH_HTTP, data=b"CREATE DATABASE IF NOT EXISTS bench"))
    if scenario == "clickhouse":
        # the collector must start after the database exists
        stop(p)
        p = start(impl, name, cfg(impl, scenario, [signal_], workers))
    port = {"grpc": GRPC, "http": HTTP, "http-gzip": HTTP, "otap": OTAP}[proto]
    if not wait_port(port):
        print("collector %s did not start; see %s/%s.log" % (impl, TMP, name), file=sys.stderr)
        stop(p)
        return
    time.sleep(1)
    cpu0, _ = proc_stats(p.pid)
    py = [sys.executable, ROOT + "/bench/loadgen.py", "--signal", signal_, "--port", str(port),
          "--records", str(records), "--batch", str(batch), "--procs", str(conns)]
    if proto == "grpc":
        cmd = py + ["--proto", "grpc"]
    elif proto == "http":
        cmd = py + ["--proto", "http"]
    elif proto == "http-gzip":
        cmd = py + ["--proto", "http", "--gzip"]
    else:
        per = records // conns
        cmd = None
    t0 = time.time()
    if cmd:
        r = run_load(cmd)
    else:
        procs = [subprocess.Popen([LOADGEN_OTAP, "127.0.0.1", str(OTAP), signal_, str(per), str(batch), "zstd", "4"],
                                  stdout=subprocess.PIPE, text=True) for _ in range(conns)]
        outs = [json.loads(q.communicate()[0].strip().splitlines()[-1]) for q in procs]
        secs = max(o["seconds"] for o in outs)
        n = sum(o["exported"] for o in outs)
        r = {"records": n, "seconds": secs, "records_per_s": n / secs, "wire_mb_per_s": 0, "raw_mb_per_s": 0,
             "p50_ms": 0, "p99_ms": 0, "errors": sum(o["dropped"] for o in outs)}
    wall = time.time() - t0
    time.sleep(1.5)  # let the batch timer flush the tail
    cpu1, hwm = proc_stats(p.pid)
    extra = ""
    if scenario == "clickhouse":
        time.sleep(1)
        tbl = {"logs": "otel_logs", "traces": "otel_traces", "metrics": "otel_metrics_gauge"}[signal_]
        try:
            extra = ch_query("SELECT count() FROM bench." + tbl)
        except Exception as e:
            extra = "?"
    row = {"impl": impl, "workers": workers if impl == "ours" else 0, "conns": conns, "scenario": scenario, "proto": proto, "signal": signal_, "records": r["records"],
           "records_per_s": round(r["records_per_s"]), "wire_mb_per_s": round(r["wire_mb_per_s"], 1),
           "raw_mb_per_s": round(r["raw_mb_per_s"], 1), "p50_ms": round(r["p50_ms"], 1), "p99_ms": round(r["p99_ms"], 1),
           "peak_rss_mb": round(hwm), "cpu_s": round(cpu1 - cpu0, 1), "cpu_pct": round(100 * (cpu1 - cpu0) / max(r["seconds"], 0.001)),
           "errors": r["errors"], "landed": extra}
    print(json.dumps(row), flush=True)
    rows.append(row)
    stop(p)
    if sink:
        stop(sink)
    if scenario == "clickhouse":
        subprocess.run(["pkill", "-x", "clickhouse"])
        time.sleep(1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--impl", default="ours,real")
    ap.add_argument("--scenarios", default="ceiling,clickhouse,otelarrow")
    ap.add_argument("--records", type=int, default=1000000)
    ap.add_argument("--batch", type=int, default=1000)
    ap.add_argument("--workers", default="1", help="mojo-otelcol worker counts to run, e.g. 1,2,4 (service.workers)")
    ap.add_argument("--signals", default="logs,traces,metrics", help="signals for the ceiling scenario")
    ap.add_argument("--conns", type=int, default=4, help="load generator processes = client connections")
    ap.add_argument("--tag", default="", help="results file name bench/results/<tag>.json (default: the impl list)")
    ap.add_argument("--otap-records", type=int, default=0, help="records per OTAP run (default records/2)")
    a = ap.parse_args()
    rows = []
    for impl in a.impl.split(","):
      for w in (a.workers.split(",") if impl == "ours" else ["1"]):
        w = int(w) if w != "auto" else w
        for sc in a.scenarios.split(","):
            if sc == "ceiling":
                for proto in ("grpc", "http-gzip"):
                    for sig in a.signals.split(","):
                        one(impl, sc, proto, sig, a.records, a.batch, rows, w, a.conns)
            elif sc == "clickhouse":
                for proto in ("grpc", "http-gzip"):
                    one(impl, sc, proto, "logs", a.records // 2, a.batch, rows, w, a.conns)
            elif sc == "otelarrow":
                for sig in ("logs", "traces"):
                    one(impl, sc, "otap", sig, a.otap_records or a.records // 2, a.batch, rows, w, a.conns)
    os.makedirs(ROOT + "/bench/results", exist_ok=True)
    json.dump(rows, open("%s/bench/results/%s.json" % (ROOT, a.tag or a.impl.replace(",", "+")), "w"), indent=1)


if __name__ == "__main__":
    main()
