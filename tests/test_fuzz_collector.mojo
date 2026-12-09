"""FUZZ-200..211: chaos test of the running mojo-otelcol process (HTTP, gRPC and
OTAP receivers): random bytes, truncated and malformed requests, slow-loris,
half-open and thousands of connections, abrupt disconnects, HPACK/HTTP2 abuse,
gzip/zstd bombs, nested AnyValue depth bombs, invalid UTF-8, invalid OTAP.

After every attack (tests/pyref/fuzz_driver.py) the process must be alive, its
fd count back at the baseline, RSS bounded, and valid requests must still get
the right status codes. Afterwards a real OTAP stream must still be accepted,
and SIGTERM must shut the process down cleanly. Uses build/mojo-otelcol when
MOJO_OTELCOL_BIN is set (CI / sandbox).

Ports 14730-14733. FUZZ_ONLY=<attack,...> restricts the attacks."""

from std.os import getenv

from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from tests.pyref.colproc import (
    collector_alive,
    collector_cmd,
    signal_collector,
    wait_health,
)
from tests.pyref.harness import check, read_text, sh, sleep_ms

comptime CFG = """
receivers:
  otlp:
    protocols:
      grpc:
        endpoint: 127.0.0.1:14730
      http:
        endpoint: 127.0.0.1:14731
  otelarrow:
    protocols:
      grpc:
        endpoint: 127.0.0.1:14732
processors:
  batch:
    send_batch_size: 2000
    timeout: 200ms
exporters:
  nop: {}
extensions:
  health_check:
    endpoint: 127.0.0.1:14733
service:
  extensions: [health_check]
  pipelines:
    logs:
      receivers: [otlp, otelarrow]
      processors: [batch]
      exporters: [nop]
    traces:
      receivers: [otlp, otelarrow]
      processors: [batch]
      exporters: [nop]
    metrics:
      receivers: [otlp, otelarrow]
      processors: [batch]
      exporters: [nop]
"""


def main() raises:
    try:
        run()
    except e:
        # never leave the collector behind on a failed run: it would keep the
        # task's stdout pipe (and the crashpad socket) open for the whole CI timeout
        _ = signal_collector("/tmp/col_fuzz.yaml", "/tmp/col_fuzz.pid", "KILL")
        raise e^


def run() raises:
    with open("/tmp/col_fuzz.yaml", "w") as f:
        f.write(String(CFG))
    _ = sh("rm -f /tmp/col_fuzz.log /tmp/col_fuzz.pid")
    check(
        sh(
            collector_cmd(
                "/tmp/col_fuzz.yaml", "/tmp/col_fuzz.log", "/tmp/col_fuzz.pid"
            )
        )
        == 0,
        "start",
    )
    var ok = wait_health(14733)
    if not ok:
        _ = signal_collector("/tmp/col_fuzz.yaml", "/tmp/col_fuzz.pid", "TERM")
        _ = sh("tail -20 /tmp/col_fuzz.log")
    check(ok, "FUZZ-200 collector did not start; see /tmp/col_fuzz.log")
    # the pid of the collector process (with `mojo run` it is the wrapper's child)
    var pid_cmd = String("$(cat /tmp/col_fuzz.pid)")
    if getenv("MOJO_OTELCOL_BIN") == "":
        pid_cmd = String(
            "$(pgrep -f 'main.mojo --config /tmp/col_fuzz.yaml' | tail -1)"
        )
    var only = getenv("FUZZ_ONLY")
    var cmd = (
        "python3 tests/pyref/fuzz_driver.py --pid "
        + pid_cmd
        + " --grpc 14730 --http 14731 --otap 14732 --health 14733"
    )
    if only != "":
        cmd += " --only " + only
    var rc = sh(cmd)
    check(
        collector_alive("/tmp/col_fuzz.yaml", "/tmp/col_fuzz.pid"),
        "FUZZ-200 collector process is gone; see /tmp/col_fuzz.log",
    )
    check(
        rc == 0,
        "FUZZ-200..211 chaos driver reported failures (exit " + String(rc) + ")",
    )

    # a real OTAP stream still works after the abuse
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("fuzz")))
    var ax = OtapLogExporter("127.0.0.1", 14732, res, batch_size=20)
    for i in range(100):
        var lr = LogRecord("after-fuzz-" + String(i))
        lr.attributes.append(KeyValue("n", AnyValue(i)))
        ax.emit(lr^)
    ax.shutdown()
    check(
        ax.exported == 100 and ax.dropped == 0,
        "FUZZ-211 valid OTAP after fuzzing: exported " + String(ax.exported),
    )
    print("FUZZ-211 valid OTAP stream accepted after fuzzing")

    # graceful shutdown still works
    _ = signal_collector("/tmp/col_fuzz.yaml", "/tmp/col_fuzz.pid", "TERM")
    var gone = False
    for _i in range(100):
        if not collector_alive("/tmp/col_fuzz.yaml", "/tmp/col_fuzz.pid"):
            gone = True
            break
        sleep_ms(100)
    check(gone, "FUZZ-212 collector did not exit on SIGTERM after fuzzing")
    print("test_fuzz_collector ok")
