#!/usr/bin/env bash
# BENCH-040: perf profile of mojo-otelcol under load (run in the RWX sandbox; needs
# `sudo apt-get install linux-tools-generic`; uses software clock sampling).
#   bench/profile.sh <scenario: otap|otlp-grpc|otlp-http|clickhouse> [records]
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.pixi/bin:$PATH"
sc="${1:-otap}"; n="${2:-200000}"
T=/tmp/bench; mkdir -p $T
cat > $T/prof.py <<PY
import sys, time, subprocess, os
sys.path.insert(0, "bench")
import run
sc, n = "$sc", int($n)
scen = {"otap": "otelarrow", "otlp-grpc": "ceiling", "otlp-http": "ceiling", "clickhouse": "clickhouse"}[sc]
p = run.start("ours", "prof", run.cfg("ours", scen, ["logs"]))
sink = None
if scen == "otelarrow":
    sink = run.start("real", "prof_sink", run.cfg("real", "sink", ["logs"])); run.wait_port(run.SINK)
if scen == "clickhouse":
    run.start_ch()
    import urllib.request
    urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:%d/" % run.CH_HTTP, data=b"CREATE DATABASE IF NOT EXISTS bench"))
    run.stop(p); p = run.start("ours", "prof", run.cfg("ours", scen, ["logs"]))
port = {"otap": run.OTAP, "otlp-grpc": run.GRPC, "otlp-http": run.HTTP, "clickhouse": run.GRPC}[sc]
run.wait_port(port); time.sleep(1)
perf = subprocess.Popen(["sudo", "perf", "record", "-g", "-e", "cpu-clock", "-F", "499", "-p", str(p.pid), "-o", "$T/perf.data"],
                        stderr=subprocess.DEVNULL)
time.sleep(1)
if sc == "otap":
    ps = [subprocess.Popen([run.LOADGEN_OTAP, "127.0.0.1", str(port), "logs", str(n // 4), "1000", "zstd", "4"], stdout=subprocess.PIPE) for _ in range(4)]
    [q.communicate() for q in ps]
else:
    extra = ["--proto", "http", "--gzip"] if sc == "otlp-http" else ["--proto", "grpc"]
    subprocess.run([sys.executable, "bench/loadgen.py", "--signal", "logs", "--port", str(port), "--records", str(n), "--batch", "1000", "--procs", "4"] + extra, stdout=subprocess.DEVNULL)
time.sleep(1)
subprocess.run(["sudo", "pkill", "-INT", "-x", "perf"]); perf.wait()
run.stop(p)
if sink: run.stop(sink)
if scen == "clickhouse": subprocess.run(["pkill", "-x", "clickhouse"])
PY
pixi run python3 $T/prof.py
sudo perf report -i $T/perf.data --stdio --no-children -g none --percent-limit 0.7 2>/dev/null | grep -v "^#" | grep -v "^$" | head -${TOP:-45}
