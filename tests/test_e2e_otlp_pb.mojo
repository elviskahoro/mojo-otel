"""E2E-OTLP-PB-001: Mojo-encoded OTLP protobuf (logs, traces, all metric kinds)
POSTed with content-type application/x-protobuf to the real OpenTelemetry
Collector's OTLP/HTTP receiver; the file exporter's JSON must equal the
reference fixtures (tests/pyref/otlp_pb_ref.py), the HTTP response must be a
valid Export*ServiceResponse without rejections, and a malformed body must be
rejected with HTTP 400."""

from mojo_otel.http.client import post
from mojo_otel.otlp.proto_common import decode_export_response
from mojo_otel.otlp.proto_logs import encode_logs_request
from mojo_otel.otlp.proto_metrics import encode_metrics_request
from mojo_otel.otlp.proto_traces import encode_traces_request
from tests.otlp_pb_util import logs_fixture, metrics_fixture, traces_fixture, unhex
from tests.pyref.harness import check, sh, sleep_ms


def send(path: String, body: List[UInt8]) raises -> Int:
    var r = post("http://127.0.0.1:14487" + path, Span(body), "application/x-protobuf")
    if r.status == 200:
        var resp = decode_export_response(Span(r.body))
        check(
            resp.rejected == 0 and resp.error_message == "",
            "partial success reported: " + resp.error_message,
        )
    return r.status


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -rf /tmp/otelcol_pb && mkdir -p /tmp/otelcol_pb")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_pb.yaml >"
        " /tmp/otelcol_pb.log 2>&1 & echo $! > /tmp/otelcol_pb.pid"
    )
    var up = False
    for _i in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otelcol_pb.log") == 0:
            up = True
            break
        sleep_ms(100)
    if not up:
        _ = sh("kill $(cat /tmp/otelcol_pb.pid) 2>/dev/null")
    check(up, "collector did not start; see /tmp/otelcol_pb.log")
    var s_logs: Int
    var s_traces: Int
    var s_metrics: Int
    var s_bad: Int
    try:
        s_logs = send("/v1/logs", encode_logs_request(logs_fixture()))
        s_traces = send("/v1/traces", encode_traces_request(traces_fixture()))
        s_metrics = send("/v1/metrics", encode_metrics_request(metrics_fixture()))
        # truncated protobuf: the receiver must answer with an error status
        var bad = encode_logs_request(logs_fixture())
        var cut = List[UInt8]()
        for i in range(len(bad) // 2):
            cut.append(bad[i])
        s_bad = send("/v1/logs", cut)
    except e:
        _ = sh("kill $(cat /tmp/otelcol_pb.pid) 2>/dev/null")
        raise e^
    sleep_ms(1500)
    var rc = sh("python3 -I tests/pyref/otlp_pb_ref.py collector /tmp/otelcol_pb")
    _ = sh("kill $(cat /tmp/otelcol_pb.pid) 2>/dev/null")
    check(
        s_logs == 200 and s_traces == 200 and s_metrics == 200,
        "collector rejected a request: "
        + String(s_logs)
        + " "
        + String(s_traces)
        + " "
        + String(s_metrics)
        + "; see /tmp/otelcol_pb.log",
    )
    check(s_bad == 400, "malformed body status " + String(s_bad))
    check(
        rc == 0, "collector output differs from fixtures; see /tmp/otelcol_pb/*.jsonl"
    )
    print("E2E-OTLP-PB-001 ok")
