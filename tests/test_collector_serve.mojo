"""COL-150..COL-159: the mojo-otelcol binary logic as a process: OTLP gRPC/HTTP
and OTAP receivers on the shared poll loop, health_check, error mapping,
graceful SIGTERM drain. Uses build/mojo-otelcol when present (built in the RWX
sandbox), else `mojo run`."""

from mojo_otel.collector.util import find_at
from mojo_otel.http.client import post
from mojo_otel.otap.exporter import OtapLogExporter
from mojo_otel.otap.metric_exporter import OtapMetricExporter
from mojo_otel.otlp.http_exporter import HttpLogExporter
from mojo_otel.otlp.proto_logs import encode_logs_request
from mojo_otel.otlp.proto_traces import encode_traces_request
from mojo_otel.sdk.metrics import Metric, MetricKind, NumberDataPoint
from mojo_otel.sdk.trace import Span as TSpan, SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from tests.pyref.colproc import (
    collector_alive,
    collector_cmd,
    signal_collector,
    wait_health,
)
from tests.pyref.harness import check, file_exists, sh, sleep_ms

comptime CFG = """
receivers:
  otlp:
    protocols:
      grpc:
        endpoint: 127.0.0.1:14520
      http:
        endpoint: 127.0.0.1:14521
  otelarrow:
    protocols:
      grpc:
        endpoint: 127.0.0.1:14522
processors:
  batch:
    send_batch_size: 100000
    timeout: 1h
exporters:
  file/otlp:
    path: /tmp/col_srv_otlp.jsonl
  file/arrow:
    path: /tmp/col_srv_arrow.jsonl
extensions:
  health_check:
    endpoint: 127.0.0.1:14523
service:
  extensions: [health_check]
  pipelines:
    logs/otlp:
      receivers: [otlp]
      processors: [batch]
      exporters: [file/otlp]
    traces/otlp:
      receivers: [otlp]
      exporters: [file/otlp]
    logs/arrow:
      receivers: [otelarrow]
      exporters: [file/arrow]
    metrics/arrow:
      receivers: [otelarrow]
      exporters: [file/arrow]
"""


def logs_body(prefix: String, n: Int) -> List[UInt8]:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("srv")))
    var g = LogGroup(res, Scope("t", "1"))
    for i in range(n):
        var r = LogRecord(prefix + String(i))
        r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
        g.records.append(r^)
    var gs = List[LogGroup]()
    gs.append(g^)
    return encode_logs_request(gs)


def main() raises:
    _ = sh("rm -f /tmp/col_srv_*.jsonl")
    with open("/tmp/col_srv.yaml", "w") as f:
        f.write(String(CFG))
    check(
        sh(collector_cmd("/tmp/col_srv.yaml", "/tmp/col_srv.log", "/tmp/col_srv.pid"))
        == 0,
        "start",
    )
    var ok = wait_health(14523)
    if not ok:
        _ = signal_collector("/tmp/col_srv.yaml", "/tmp/col_srv.pid", "TERM")
        _ = sh("tail -20 /tmp/col_srv.log")
    check(ok, "COL-150 health_check never answered 200; see /tmp/col_srv.log")
    var h = String("")
    check(
        sh("curl -s --noproxy '*' http://127.0.0.1:14523/ | grep -q 'Server available'")
        == 0,
        "COL-150 health body",
    )
    check(
        sh(
            "curl -s -o /dev/null -w '%{http_code}' --noproxy '*'"
            " http://127.0.0.1:14523/nope | grep -q 404"
        )
        == 0,
        "COL-150 health 404",
    )
    print("COL-150 ok")

    # COL-151 OTLP/HTTP protobuf
    var pb = logs_body("pb-", 3)
    var r = post("http://127.0.0.1:14521/v1/logs", Span(pb), "application/x-protobuf")
    check(r.status == 200, "COL-151 protobuf logs status " + String(r.status))
    var sg = SpanGroup(Resource(), Scope("t", "1"))
    sg.spans.append(
        TSpan("span-0", List[UInt8](length=16, fill=3), List[UInt8](length=8, fill=4))
    )
    var sgs = List[SpanGroup]()
    sgs.append(sg^)
    var tb = encode_traces_request(sgs)
    r = post(
        "http://127.0.0.1:14521/v1/traces",
        Span(tb),
        "application/x-protobuf",
        compression="gzip",
    )
    check(r.status == 200, "COL-151 gzip protobuf traces status " + String(r.status))
    print("COL-151 ok")

    # COL-152 OTLP/HTTP JSON via our own exporter
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("srv")))
    var jx = HttpLogExporter("http://127.0.0.1:14521", res, batch_size=2)
    for i in range(4):
        var lr = LogRecord("js-" + String(i))
        lr.attributes.append(KeyValue("n", AnyValue(i)))
        lr.attributes.append(KeyValue("f", AnyValue(0.5)))
        lr.attributes.append(KeyValue("b", AnyValue(True)))
        jx.emit(lr^)
    jx.flush()
    check(
        jx.exported == 4 and jx.dropped == 0,
        "COL-152 json exported " + String(jx.exported),
    )
    print("COL-152 ok")

    # COL-153 error mapping
    r = post(
        "http://127.0.0.1:14521/v1/logs",
        Span(List[UInt8](length=5, fill=255)),
        "application/x-protobuf",
    )
    check(r.status == 400, "COL-153 garbage protobuf -> 400, got " + String(r.status))
    r = post("http://127.0.0.1:14521/v1/logs", Span(pb), "text/plain")
    check(r.status == 415, "COL-153 content type -> 415, got " + String(r.status))
    r = post("http://127.0.0.1:14521/v1/nope", Span(pb), "application/x-protobuf")
    check(r.status == 404, "COL-153 path -> 404")
    check(
        sh(
            "curl -s -o /dev/null -w '%{http_code}' --noproxy '*'"
            " http://127.0.0.1:14521/v1/logs | grep -q 405"
        )
        == 0,
        "COL-153 GET -> 405",
    )
    print("COL-153 ok")

    # COL-154 OTAP stream (otelarrow receiver)
    var ax = OtapLogExporter("127.0.0.1", 14522, res, batch_size=2)
    for i in range(5):
        var lr = LogRecord("ar-" + String(i))
        lr.attributes.append(KeyValue("n", AnyValue(i)))
        ax.emit(lr^)
    ax.shutdown()
    check(
        ax.exported == 5 and ax.dropped == 0,
        "COL-154 otap exported "
        + String(ax.exported)
        + " dropped "
        + String(ax.dropped),
    )
    var mx = OtapMetricExporter("127.0.0.1", 14522, res, batch_size=10)
    var m = Metric("arrow-metric", MetricKind.GAUGE)
    m.number_points.append(NumberDataPoint(7, UInt64(1_700_000_000_000_000_000)))
    mx.emit(m^)
    mx.shutdown()
    check(mx.exported == 1 and mx.dropped == 0, "COL-154 otap metric exported")
    print("COL-154 ok")

    # COL-155 graceful SIGTERM drains the 1h batch timer
    check(
        sh("grep -q pb-0 /tmp/col_srv_otlp.jsonl") != 0,
        "COL-155 batch not flushed before shutdown",
    )
    _ = signal_collector("/tmp/col_srv.yaml", "/tmp/col_srv.pid", "TERM")
    var gone = False
    for _i in range(100):
        if not collector_alive("/tmp/col_srv.yaml", "/tmp/col_srv.pid"):
            gone = True
            break
        sleep_ms(100)
    check(gone, "COL-155 collector did not exit on SIGTERM")
    check(
        sh(
            "python3 -I tests/pyref/check_col_out.py /tmp/col_srv_otlp.jsonl logs"
            " pb-0,pb-1,pb-2,js-0,js-1,js-2,js-3"
        )
        == 0,
        "COL-155 otlp logs",
    )
    check(
        sh(
            "python3 -I tests/pyref/check_col_out.py /tmp/col_srv_otlp.jsonl traces"
            " span-0"
        )
        == 0,
        "COL-155 otlp traces",
    )
    check(
        sh(
            "python3 -I tests/pyref/check_col_out.py /tmp/col_srv_arrow.jsonl logs"
            " ar-0,ar-1,ar-2,ar-3,ar-4"
        )
        == 0,
        "COL-155 arrow logs",
    )
    check(
        sh(
            "python3 -I tests/pyref/check_col_out.py /tmp/col_srv_arrow.jsonl metrics"
            " arrow-metric"
        )
        == 0,
        "COL-155 arrow metrics",
    )
    print("COL-155 ok")
