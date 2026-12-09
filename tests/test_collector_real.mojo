"""COL-140: the collector core exports testdata through its otelarrow and
otlphttp exporters into the REAL OpenTelemetry Collector (port 14517 OTAP,
14518 OTLP/HTTP); the real collector's file-exporter output equals our `file`
exporter output (COL-141: same JSON format and content)."""

from mojo_otel.collector.config import parse_config
from mojo_otel.collector.pipeline import Collector
from tests.pyref.harness import check, sh, sleep_ms


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/col_real_*.jsonl /tmp/col_real_ours.jsonl")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_core.yaml >"
        " /tmp/col_real.log 2>&1 & echo $! > /tmp/col_real.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/col_real.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/col_real.log")
    var rc = 1
    var err = String("")
    try:
        var cfg = parse_config(
            """
receivers:
  testdata:
    logs: 10
    traces: 4
    metrics: 3
    records_per_batch: 4
processors:
  batch:
    send_batch_size: 100
    timeout: 1h
exporters:
  otelarrow:
    endpoint: 127.0.0.1:14517
    tls:
      insecure: true
  otlphttp:
    endpoint: http://127.0.0.1:14518
  file:
    path: /tmp/col_real_ours.jsonl
service:
  pipelines:
    logs:
      receivers: [testdata]
      processors: [batch]
      exporters: [otelarrow, otlphttp, file]
    traces:
      receivers: [testdata]
      exporters: [otelarrow, otlphttp, file]
    metrics:
      receivers: [testdata]
      exporters: [otelarrow, otlphttp, file]
"""
        )
        check(len(cfg.errors) == 0, cfg.error_text())
        var c = Collector.build(cfg)
        c.run(-1, True)
        print(c.engine.metrics.dump())
        for i in range(len(c.engine.metrics.stats)):
            if c.engine.metrics.stats[i].kind == 2:
                check(
                    c.engine.metrics.stats[i].failed == 0
                    and c.engine.metrics.stats[i].sent == 17,
                    "exporter "
                    + c.engine.metrics.stats[i].id
                    + " sent all: "
                    + c.engine.metrics.dump(),
                )
        sleep_ms(1500)
        rc = sh(
            "python3 -I tests/pyref/check_collector_core.py /tmp/col_real_ours.jsonl x"
            " 10 4 3"
        )
    except e:
        err = String(e)
    _ = sh("kill $(cat /tmp/col_real.pid) 2>/dev/null")
    check(err == "", err)
    check(rc == 0, "COL-140 real collector output mismatch; see /tmp/col_real.log")
    print("COL-140 ok")
