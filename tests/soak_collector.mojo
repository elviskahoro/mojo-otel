"""SOAK-001..010: 10-minute soak of mojo-otelcol at moderate load (OTLP gRPC +
HTTP gzip/JSON + OTAP + connection churn); RSS and fd count must stay flat.

OPT-IN: not named test_*.mojo, so `scripts/test.sh` and CI never run it, and it
does nothing unless SOAK=1:

    SOAK=1 [SOAK_SECS=600] MOJO_OTELCOL_BIN=build/mojo-otelcol \\
        pixi run mojo run -I build -I . tests/soak_collector.mojo
    # or: scripts/soak.sh

Ports 14740-14743. Samples are written to /tmp/soak_samples.json."""

from std.os import getenv

from tests.pyref.colproc import (
    collector_alive,
    collector_cmd,
    signal_collector,
    wait_health,
)
from tests.pyref.harness import check, sh, sleep_ms

comptime CFG = """
receivers:
  otlp:
    protocols:
      grpc:
        endpoint: 127.0.0.1:14740
      http:
        endpoint: 127.0.0.1:14741
  otelarrow:
    protocols:
      grpc:
        endpoint: 127.0.0.1:14742
processors:
  memory_limiter:
    limit_mib: 1024
  batch:
    send_batch_size: 5000
    timeout: 200ms
exporters:
  nop: {}
  debug:
    verbosity: basic
extensions:
  health_check:
    endpoint: 127.0.0.1:14743
service:
  extensions: [health_check]
  pipelines:
    logs:
      receivers: [otlp, otelarrow]
      processors: [memory_limiter, batch]
      exporters: [nop, debug]
    traces:
      receivers: [otlp]
      processors: [memory_limiter, batch]
      exporters: [nop]
    metrics:
      receivers: [otlp]
      processors: [memory_limiter, batch]
      exporters: [nop]
"""


def main() raises:
    if getenv("SOAK") != "1":
        print("soak_collector: skipped (opt-in: set SOAK=1)")
        return
    with open("/tmp/col_soak.yaml", "w") as f:
        f.write(String(CFG))
    _ = sh("rm -f /tmp/col_soak.log /tmp/col_soak.pid")
    check(
        sh(
            collector_cmd(
                "/tmp/col_soak.yaml", "/tmp/col_soak.log", "/tmp/col_soak.pid"
            )
        )
        == 0,
        "start",
    )
    var ok = wait_health(14743)
    if not ok:
        _ = signal_collector("/tmp/col_soak.yaml", "/tmp/col_soak.pid", "TERM")
    check(ok, "SOAK-001 collector did not start; see /tmp/col_soak.log")
    var pid_cmd = String("$(cat /tmp/col_soak.pid)")
    if getenv("MOJO_OTELCOL_BIN") == "":
        pid_cmd = String(
            "$(pgrep -f 'main.mojo --config /tmp/col_soak.yaml' | tail -1)"
        )
    var lg = String("build/loadgen_otap")
    var rc = sh(
        "python3 tests/pyref/soak_driver.py --pid "
        + pid_cmd
        + " --grpc 14740 --http 14741 --otap 14742 --health 14743 --loadgen-otap "
        + lg
    )
    _ = signal_collector("/tmp/col_soak.yaml", "/tmp/col_soak.pid", "TERM")
    sleep_ms(1500)
    check(rc == 0, "SOAK-010 RSS / fd count not flat or errors (see output above)")
    print("soak_collector ok")
