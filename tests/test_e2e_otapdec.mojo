"""OTAP-DEC-030..032: decode what the REAL OpenTelemetry Collector's `otelarrow`
exporter (Go encoder) sends. OTLP/JSON logs, traces and metrics are POSTed to
the Collector's otlp receiver (port 14498, tests/pyref/otelcol_otapdec.yaml);
its otelarrow exporter sends them to tests/pyref/zstd_capture.mojo (port 14497, our own GrpcServer: the
exporter runs at its DEFAULT compression, zstdarrow5 per-message frames, which
grpcio cannot accept), which stores every BatchArrowRecords message and acks OK. The captured bytes
are decoded in Mojo (one `OtapDecodeState` per captured gRPC stream) and
compared canonically with what was sent (030 logs, 031 traces, 032 metrics)."""

from mojo_otel.http.client import HttpClient
from mojo_otel.otap.decode import (
    OtapDecodeState,
    decode_logs,
    decode_metrics,
    decode_traces,
)
from mojo_otel.otap.decode.canon import (
    canon_logs,
    canon_metrics,
    canon_spans,
    first_diff,
)
from mojo_otel.otlp.json import encode_log_groups
from mojo_otel.otlp.json_metrics import encode_metric_groups
from mojo_otel.otlp.json_traces import encode_trace_groups
from mojo_otel.proto.arrow import BatchArrowRecords
from mojo_otel.sdk.metrics import Metric, MetricGroup
from mojo_otel.sdk.trace import SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from tests.pyref.anyvalue_data import nested_record
from tests.pyref.dict_data import dict_log, dict_metric, dict_span
from tests.pyref.harness import check, read_text, sh, sleep_ms
from tests.pyref.metrics_data import make_metrics, make_rich_metrics
from tests.test_otap_groups import res, scope
from tests.test_otap_traces import make_groups as trace_fixture

comptime OUT = "/tmp/otapdec_out"


def post(mut c: HttpClient, path: String, body: String) raises:
    var h = List[String]()
    var r = c.post(
        "http://127.0.0.1:14498" + path, body.as_bytes(), "application/json", h
    )
    check(r.status == 200, "POST " + path + " status " + String(r.status))


def count_lines(sig: String) -> Int:
    try:
        var t = read_text(OUT + "/" + sig + ".idx")
        var n = 0
        for l in t.split("\n"):
            if l.byte_length() > 0:
                n += 1
        return n
    except:
        return 0


def wait_for(sig: String, want: Int) raises:
    for _ in range(300):
        if count_lines(sig) >= want:
            sleep_ms(300)
            return
        sleep_ms(100)
    raise Error(sig + ": captured " + String(count_lines(sig)) + " of " + String(want))


def captured(sig: String) raises -> List[BatchArrowRecords]:
    """Captured messages in arrival order with the stream id of each."""
    var out = List[BatchArrowRecords]()
    var t = read_text(OUT + "/" + sig + ".idx")
    for l in t.split("\n"):
        if l.byte_length() == 0:
            continue
        var parts = l.split(" ")
        var raw = List[UInt8]()
        with open(String(parts[1]), "r") as f:
            raw = f.read_bytes()
        out.append(BatchArrowRecords.decode(Span(raw)))
    return out^


def stream_ids(sig: String) raises -> List[Int]:
    var ids = List[Int]()
    var t = read_text(OUT + "/" + sig + ".idx")
    for l in t.split("\n"):
        if l.byte_length() == 0:
            continue
        ids.append(Int(atol(String(l.split(" ")[0]))))
    return ids^


def diff(label: String, want: List[String], got: List[String]) raises:
    var d = first_diff(want, got)
    if d.byte_length() > 0:
        raise Error("FAIL " + label + ": " + d)


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -rf " + OUT + " && mkdir -p " + OUT)
    _ = sh(
        "mojo run -I build -I . tests/pyref/zstd_capture.mojo "
        + OUT
        + " 14497 280 > /tmp/otapdec_server.log 2>&1 &"
    )
    for _ in range(900):
        if sh("test -f " + OUT + "/ready") == 0:
            break
        sleep_ms(100)
    check(sh("test -f " + OUT + "/ready") == 0, "capture server did not start")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_otapdec.yaml >"
        " /tmp/otapdec_col.log 2>&1 & echo $! > /tmp/otapdec_col.pid"
    )
    var up = False
    for _ in range(100):
        if sh("grep -q 'Everything is ready' /tmp/otapdec_col.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/otapdec_col.log")

    var c = HttpClient()
    var sent_logs = List[LogGroup]()
    var sent_spans = List[SpanGroup]()
    var sent_metrics = List[MetricGroup]()
    var posts = 6
    for b in range(posts):
        var ga = LogGroup(res("a", True), scope("s0", "1", b % 2 == 0))
        var gb = LogGroup(res("b"), scope("s1", "2", True))
        for i in range(150):
            var n = b * 150 + i
            var r = dict_log(n) if i % 3 != 0 else nested_record(n)
            if i % 7 == 0:
                var t = List[UInt8]()
                var s = List[UInt8]()
                for k in range(16):
                    t.append(UInt8(k + i))
                for k in range(8):
                    s.append(UInt8(k * 3 + i))
                r.trace_id = t^
                r.span_id = s^
            if i % 2 == 0:
                ga.records.append(r^)
            else:
                gb.records.append(r^)
        var gs = List[LogGroup]()
        gs.append(ga^)
        gs.append(gb^)
        post(c, "/v1/logs", encode_log_groups(gs))
        for g in range(len(gs)):
            sent_logs.append(gs[g].copy())
    wait_for("logs", posts)

    var tposts = 0
    for b in range(4):
        var gs = trace_fixture(b)
        post(c, "/v1/traces", encode_trace_groups(gs))
        for g in range(len(gs)):
            sent_spans.append(gs[g].copy())
        tposts += 1
    for b in range(4):
        var g = SpanGroup(res("d", True), scope("sd", "3", True))
        for i in range(120):
            g.spans.append(dict_span(b * 120 + i))
        var gs = List[SpanGroup]()
        gs.append(g^)
        post(c, "/v1/traces", encode_trace_groups(gs))
        sent_spans.append(gs[0].copy())
        tposts += 1
    wait_for("traces", tposts)

    var mposts = 0
    for b in range(4):
        var g1 = MetricGroup(res("a", True), scope("s0", "1", True))
        g1.metrics = make_metrics(b)
        var g2 = MetricGroup(res("b"), scope("s1", "2", False))
        g2.metrics = make_rich_metrics(b)
        var gs = List[MetricGroup]()
        gs.append(g1^)
        gs.append(g2^)
        post(c, "/v1/metrics", encode_metric_groups(gs))
        for g in range(len(gs)):
            sent_metrics.append(gs[g].copy())
        mposts += 1
    for b in range(3):
        var g = MetricGroup(res("m"), scope("sm", "4", False))
        for i in range(100):
            g.metrics.append(dict_metric(b * 100 + i))
        var gs = List[MetricGroup]()
        gs.append(g^)
        post(c, "/v1/metrics", encode_metric_groups(gs))
        sent_metrics.append(gs[0].copy())
        mposts += 1
    wait_for("metrics", mposts)
    c.close()
    _ = sh("kill $(cat /tmp/otapdec_col.pid) 2>/dev/null")
    _ = sh("touch " + OUT + "/stop")
    # ZSTD-020: the real exporter's default gRPC compression is zstdarrow<N>
    var encs = read_text(OUT + "/encodings")
    check("zstdarrow" in encs, "exporter did not use zstd gRPC compression: " + encs)

    # ---- decode the captured real-Go bytes ----
    var got_logs = List[LogGroup]()
    var bars = captured("logs")
    var ids = stream_ids("logs")
    var states = List[OtapDecodeState]()
    var sids = List[Int]()
    for i in range(len(bars)):
        var at = -1
        for k in range(len(sids)):
            if sids[k] == ids[i]:
                at = k
        if at < 0:
            sids.append(ids[i])
            states.append(OtapDecodeState())
            at = len(sids) - 1
        var gs = decode_logs(bars[i], states[at])
        for g in range(len(gs)):
            got_logs.append(gs[g].copy())
    diff("logs", canon_logs(sent_logs), canon_logs(got_logs))
    print(
        "OTAP-DEC-030 ok: logs from",
        len(bars),
        "captured batches,",
        len(sids),
        "stream(s)",
    )

    var got_spans = List[SpanGroup]()
    bars = captured("traces")
    ids = stream_ids("traces")
    states = List[OtapDecodeState]()
    sids = List[Int]()
    for i in range(len(bars)):
        var at = -1
        for k in range(len(sids)):
            if sids[k] == ids[i]:
                at = k
        if at < 0:
            sids.append(ids[i])
            states.append(OtapDecodeState())
            at = len(sids) - 1
        var gs = decode_traces(bars[i], states[at])
        for g in range(len(gs)):
            got_spans.append(gs[g].copy())
    diff("traces", canon_spans(sent_spans), canon_spans(got_spans))
    print("OTAP-DEC-031 ok: traces from", len(bars), "captured batches")

    var got_metrics = List[MetricGroup]()
    bars = captured("metrics")
    ids = stream_ids("metrics")
    states = List[OtapDecodeState]()
    sids = List[Int]()
    for i in range(len(bars)):
        var at = -1
        for k in range(len(sids)):
            if sids[k] == ids[i]:
                at = k
        if at < 0:
            sids.append(ids[i])
            states.append(OtapDecodeState())
            at = len(sids) - 1
        var gs = decode_metrics(bars[i], states[at])
        for g in range(len(gs)):
            got_metrics.append(gs[g].copy())
    diff("metrics", canon_metrics(sent_metrics), canon_metrics(got_metrics))
    print("OTAP-DEC-032 ok: metrics from", len(bars), "captured batches")
