"""COL-160: real OpenTelemetry Collector exporters (otlp gRPC, otlphttp,
otelarrow) -> mojo-otelcol receivers -> file exporter; the output equals what
the real collector's own file exporter wrote for the same data.
COL-161: backpressure: a refusing pipeline maps to HTTP 503 / OTAP UNAVAILABLE
and is counted; graceful stop."""

from mojo_otel.collector.receivers import _gen_logs, _gen_metrics, _gen_spans
from mojo_otel.http.client import post
from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.otlp.proto_logs import encode_logs_request
from mojo_otel.otlp.proto_metrics import encode_metrics_request
from mojo_otel.otlp.proto_traces import encode_traces_request
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord, Resource
from tests.pyref.colproc import (
    collector_alive,
    collector_cmd,
    signal_collector,
    wait_health,
)
from tests.pyref.harness import check, sh, sleep_ms

comptime OURS = """
receivers:
  otlp/g:
    protocols:
      grpc:
        endpoint: 127.0.0.1:14540
  otlp/h:
    protocols:
      http:
        endpoint: 127.0.0.1:14541
  otelarrow:
    protocols:
      grpc:
        endpoint: 127.0.0.1:14542
processors:
  batch:
    timeout: 50ms
exporters:
  file/g:
    path: /tmp/col_interop_g.jsonl
  file/h:
    path: /tmp/col_interop_h.jsonl
  file/a:
    path: /tmp/col_interop_a.jsonl
extensions:
  health_check:
    endpoint: 127.0.0.1:14548
service:
  extensions: [health_check]
  pipelines:
    logs/g:
      receivers: [otlp/g]
      processors: [batch]
      exporters: [file/g]
    traces/g:
      receivers: [otlp/g]
      exporters: [file/g]
    metrics/g:
      receivers: [otlp/g]
      exporters: [file/g]
    logs/h:
      receivers: [otlp/h]
      exporters: [file/h]
    traces/h:
      receivers: [otlp/h]
      exporters: [file/h]
    metrics/h:
      receivers: [otlp/h]
      exporters: [file/h]
    logs/a:
      receivers: [otelarrow]
      exporters: [file/a]
    traces/a:
      receivers: [otelarrow]
      exporters: [file/a]
    metrics/a:
      receivers: [otelarrow]
      exporters: [file/a]
"""

comptime LIMITED = """
receivers:
  otlp:
    protocols:
      http:
        endpoint: 127.0.0.1:14543
  otelarrow:
    protocols:
      grpc:
        endpoint: 127.0.0.1:14545
processors:
  memory_limiter:
    limit_mib: 2
    spike_limit_mib: 1
exporters:
  file:
    path: /tmp/col_limited_out.jsonl
extensions:
  health_check:
    endpoint: 127.0.0.1:14549
service:
  extensions: [health_check]
  pipelines:
    logs/h:
      receivers: [otlp]
      processors: [memory_limiter]
      exporters: [file]
    logs/a:
      receivers: [otelarrow]
      processors: [memory_limiter]
      exporters: [file]
"""


def write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def stop(cfg: String, pid: String) raises:
    _ = signal_collector(cfg, pid, "TERM")
    var gone = False
    for _i in range(150):
        if not collector_alive(cfg, pid):
            gone = True
            break
        sleep_ms(100)
    check(gone, "collector did not exit on SIGTERM: " + cfg)


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/col_interop_*.jsonl /tmp/col_limited_out.jsonl")
    write("/tmp/col_interop.yaml", String(OURS))
    write("/tmp/col_limited.yaml", String(LIMITED))
    check(
        sh(
            collector_cmd(
                "/tmp/col_interop.yaml", "/tmp/col_interop.log", "/tmp/col_interop.pid"
            )
        )
        == 0,
        "start ours",
    )
    var ok = wait_health(14548)
    if not ok:
        _ = signal_collector("/tmp/col_interop.yaml", "/tmp/col_interop.pid", "TERM")
        _ = sh("tail -20 /tmp/col_interop.log")
    check(ok, "our collector did not start")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_interop.yaml >"
        " /tmp/col_interop_real.log 2>&1 & echo $! > /tmp/col_interop_real.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/col_interop_real.log") == 0:
            up = True
            break
        sleep_ms(100)
    var err = String("")
    try:
        check(up, "real collector did not start; see /tmp/col_interop_real.log")
        # send the same data into the real collector (OTLP/HTTP protobuf)
        var lb = encode_logs_request(_gen_logs(0, 12).logs)
        var tb = encode_traces_request(_gen_spans(0, 5).spans)
        var mb = encode_metrics_request(_gen_metrics(0, 4).metrics)
        var r = post(
            "http://127.0.0.1:14531/v1/logs", Span(lb), "application/x-protobuf"
        )
        check(r.status == 200, "real collector logs " + String(r.status))
        r = post("http://127.0.0.1:14531/v1/traces", Span(tb), "application/x-protobuf")
        check(r.status == 200, "real collector traces " + String(r.status))
        r = post(
            "http://127.0.0.1:14531/v1/metrics", Span(mb), "application/x-protobuf"
        )
        check(r.status == 200, "real collector metrics " + String(r.status))
        sleep_ms(4000)
    except e:
        err = String(e)
    _ = sh("kill $(cat /tmp/col_interop_real.pid) 2>/dev/null")
    stop("/tmp/col_interop.yaml", "/tmp/col_interop.pid")
    check(err == "", err)
    for k in ["g", "h", "a"]:
        check(
            sh(
                "python3 -I tests/pyref/check_col_pair.py /tmp/col_interop_"
                + k
                + ".jsonl /tmp/col_interop_real.jsonl"
            )
            == 0,
            "COL-160 receiver output differs from the real collector's file exporter ("
            + k
            + ")",
        )
    print("COL-160 ok")

    # ---- COL-161 backpressure ----
    check(
        sh(
            collector_cmd(
                "/tmp/col_limited.yaml", "/tmp/col_limited.log", "/tmp/col_limited.pid"
            )
        )
        == 0,
        "start limited",
    )
    check(wait_health(14549), "limited collector did not start")
    var body = encode_logs_request(_gen_logs(0, 3).logs)
    var r2 = post(
        "http://127.0.0.1:14543/v1/logs", Span(body), "application/x-protobuf"
    )
    check(r2.status == 503, "COL-161 refused data -> 503, got " + String(r2.status))
    check(r2.header("retry-after") != "", "COL-161 Retry-After on 503")
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("bp")))
    var ax = OtapLogExporter("127.0.0.1", 14545, res, batch_size=2, max_retries=1)
    for i in range(2):
        ax.emit(LogRecord("bp-" + String(i)))
    ax.shutdown()
    check(
        ax.exported == 0 and ax.dropped == 2,
        "COL-161 OTAP nack UNAVAILABLE: exported "
        + String(ax.exported)
        + " dropped "
        + String(ax.dropped),
    )
    stop("/tmp/col_limited.yaml", "/tmp/col_limited.pid")
    check(
        sh("test -s /tmp/col_limited_out.jsonl") != 0,
        "COL-161 nothing exported while refusing",
    )
    print("COL-161 ok")
