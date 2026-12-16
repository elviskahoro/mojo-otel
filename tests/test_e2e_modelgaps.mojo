"""E2E-GAP-001..004: SDK model gaps against the REAL OpenTelemetry Collector
(tests/pyref/otelcol_modelgaps.yaml, ports 15100-15103).

001  The real otlp receiver + file exporter: an absent, empty or all-zero trace /
     span / parent id (OTLP/JSON and protobuf) is written the same way (omitted),
     and our protobuf / JSON decoders normalise the same input to the same model.
002  OUR OTAP encoders -> the real otelarrow receiver -> file exporter, read back
     with our OTLP/JSON decoder: random models (event_name, log flags and dropped
     counts, absent ids, spans ending before they start, event / link dropped
     counts, histogram sum presence, exp-histogram zero_threshold, ...) arrive
     unchanged. Optional columns switch on mid-stream (schema resets).
003  The REAL otelarrow exporter (Go encoder) -> our OTAP decoder: the same
     random models posted as OTLP/JSON decode to the same model.
004  The real collector's view of a span whose end is before its start.

Fields the Collector's own model cannot carry are removed from the random
models by `strip_*` below, each with the reason.
"""

from mojo_otel.collector.otlp_json_in import (
    decode_logs_json,
    decode_metrics_json,
    decode_traces_json,
)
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
from mojo_otel.otap.logs import OtapLogsEncoder
from mojo_otel.otap.metrics import OtapMetricsEncoder
from mojo_otel.otap.stream import OtapSource, OtapStream
from mojo_otel.otap.traces import OtapTracesEncoder
from mojo_otel.otlp.json import encode_log_groups
from mojo_otel.otlp.json_metrics import encode_metric_groups
from mojo_otel.otlp.json_traces import encode_trace_groups
from mojo_otel.otlp.proto_common import pb_bytes, pb_msg, pb_string
from mojo_otel.otlp.proto_logs import decode_logs_request
from mojo_otel.otlp.proto_traces import decode_traces_request
from mojo_otel.proto.arrow import BatchArrowRecords
from mojo_otel.sdk.metrics import MetricGroup
from mojo_otel.sdk.trace import Span as TraceSpan, SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, Resource, Scope
from tests.pyref.harness import check, read_text, sh, sleep_ms
from tests.pyref.rand_models import (
    Rng,
    rand_log_groups,
    rand_metric_groups,
    rand_span_groups,
)

comptime LOGS_PATH = (
    "/opentelemetry.proto.experimental.arrow.v1.ArrowLogsService/ArrowLogs"
)
comptime TRACES_PATH = (
    "/opentelemetry.proto.experimental.arrow.v1.ArrowTracesService/ArrowTraces"
)
comptime METRICS_PATH = (
    "/opentelemetry.proto.experimental.arrow.v1.ArrowMetricsService/ArrowMetrics"
)
comptime CAP = "/tmp/modelgaps_cap"
comptime SEEDS = 6


struct _LogSrc(Movable, OtapSource):
    var enc: OtapLogsEncoder
    var batches: List[List[LogGroup]]

    def __init__(out self):
        self.enc = OtapLogsEncoder()
        self.batches = List[List[LogGroup]]()

    def reset(mut self):
        self.enc = OtapLogsEncoder()

    def encode_batch(mut self, idx: Int) raises -> BatchArrowRecords:
        return self.enc.encode_groups(self.batches[idx])


struct _SpanSrc(Movable, OtapSource):
    var enc: OtapTracesEncoder
    var batches: List[List[SpanGroup]]

    def __init__(out self):
        self.enc = OtapTracesEncoder()
        self.batches = List[List[SpanGroup]]()

    def reset(mut self):
        self.enc = OtapTracesEncoder()

    def encode_batch(mut self, idx: Int) raises -> BatchArrowRecords:
        return self.enc.encode(self.batches[idx])


struct _MetricSrc(Movable, OtapSource):
    var enc: OtapMetricsEncoder
    var batches: List[List[MetricGroup]]

    def __init__(out self):
        self.enc = OtapMetricsEncoder()
        self.batches = List[List[MetricGroup]]()

    def reset(mut self):
        self.enc = OtapMetricsEncoder()

    def encode_batch(mut self, idx: Int) raises -> BatchArrowRecords:
        return self.enc.encode_groups(self.batches[idx])


struct _AttrMetricSrc(Movable, OtapSource):
    """Metrics with `emit_metric_attrs` on (METRIC_ATTRS, payload 26)."""

    var enc: OtapMetricsEncoder
    var batches: List[List[MetricGroup]]

    def __init__(out self):
        self.enc = OtapMetricsEncoder()
        self.enc.emit_metric_attrs = True
        self.batches = List[List[MetricGroup]]()

    def reset(mut self):
        self.enc = OtapMetricsEncoder()
        self.enc.emit_metric_attrs = True

    def encode_batch(mut self, idx: Int) raises -> BatchArrowRecords:
        return self.enc.encode_groups(self.batches[idx])


def _richness(b: Int) -> Int:
    if b == 0:
        return 0
    return 30 if b == 1 else 90


def lines_of(path: String) -> List[String]:
    var out = List[String]()
    try:
        var t = read_text(path)
        var parts = t.split("\n")
        # the last piece is empty, or a line still being written
        for i in range(len(parts) - 1):
            if parts[i].byte_length() > 0:
                out.append(String(parts[i]))
    except:
        pass
    return out^


def wait_lines(path: String, want: Int) raises -> List[String]:
    for _ in range(300):
        var l = lines_of(path)
        if len(l) >= want:
            return l^
        sleep_ms(100)
    raise Error(
        path + ": " + String(len(lines_of(path))) + " of " + String(want) + " lines"
    )


def diff(label: String, want: List[String], got: List[String]) raises:
    var d = first_diff(want, got)
    if d.byte_length() > 0:
        raise Error("FAIL " + label + ": " + d)


def post(
    mut c: HttpClient, port: Int, path: String, body: Span[UInt8, _], ctype: String
) raises:
    var h = List[String]()
    var r = c.post("http://127.0.0.1:" + String(port) + path, body, ctype, h)
    check(r.status == 200, "POST " + path + " status " + String(r.status))


def post_json(mut c: HttpClient, port: Int, path: String, body: String) raises:
    post(c, port, path, body.as_bytes(), "application/json")


def _zeros(n: Int) -> List[UInt8]:
    var z = List[UInt8]()
    for _ in range(n):
        z.append(0)
    return z^


def _hexz(n: Int) -> String:
    var s = String()
    for _ in range(n):
        s += "00"
    return s^


# ---------------------------------------------------------------- E2E-GAP-001


def log_pb(body: String, trace_id: List[UInt8], span_id: List[UInt8]) -> List[UInt8]:
    """A raw ExportLogsServiceRequest with one record; ids written verbatim
    (`pb_bytes` omits only empty ones, zeros are put on the wire)."""
    var rec = List[UInt8]()
    var any = List[UInt8]()
    pb_string(any, 1, body)
    pb_msg(rec, 5, any)
    pb_bytes(rec, 9, trace_id)
    pb_bytes(rec, 10, span_id)
    var sl = List[UInt8]()
    pb_msg(sl, 2, rec)
    var rl = List[UInt8]()
    pb_msg(rl, 2, sl)
    var out = List[UInt8]()
    pb_msg(out, 1, rl)
    return out^


def span_pb(
    name: String, trace_id: List[UInt8], span_id: List[UInt8], parent: List[UInt8]
) -> List[UInt8]:
    var sp = List[UInt8]()
    pb_bytes(sp, 1, trace_id)
    pb_bytes(sp, 2, span_id)
    pb_bytes(sp, 4, parent)
    pb_string(sp, 5, name)
    var ss = List[UInt8]()
    pb_msg(ss, 2, sp)
    var rs = List[UInt8]()
    pb_msg(rs, 2, ss)
    var out = List[UInt8]()
    pb_msg(out, 1, rs)
    return out^


def test_ids(mut c: HttpClient) raises:
    # JSON: absent / "" / zeros / real
    var z16 = _hexz(16)
    var z8 = _hexz(8)
    var logs = String(
        '{"resourceLogs":[{"resource":{},"scopeLogs":[{"scope":{"name":"s"},"logRecords":['
    )
    logs += '{"body":{"stringValue":"absent"}},'
    logs += '{"body":{"stringValue":"empty"},"traceId":"","spanId":""},'
    logs += (
        '{"body":{"stringValue":"zero"},"traceId":"' + z16 + '","spanId":"' + z8 + '"},'
    )
    logs += (
        '{"body":{"stringValue":"real"},"traceId":"'
        + "01" * 16
        + '","spanId":"'
        + "02" * 8
        + '"}'
    )
    logs += "]}]}]}"
    post_json(c, 15102, "/v1/logs", logs)
    var spans = String(
        '{"resourceSpans":[{"resource":{},"scopeSpans":[{"scope":{"name":"s"},"spans":['
    )
    spans += '{"name":"absent"},'
    spans += '{"name":"empty","traceId":"","spanId":"","parentSpanId":""},'
    spans += (
        '{"name":"zero","traceId":"'
        + z16
        + '","spanId":"'
        + z8
        + '","parentSpanId":"'
        + z8
        + '"},'
    )
    spans += (
        '{"name":"real","traceId":"'
        + "03" * 16
        + '","spanId":"'
        + "04" * 8
        + '","parentSpanId":"'
        + "05" * 8
        + '"}'
    )
    spans += "]}]}]}"
    post_json(c, 15102, "/v1/traces", spans)
    # protobuf: the same, zeros really on the wire
    post(
        c,
        15102,
        "/v1/logs",
        log_pb("pb-zero", _zeros(16), _zeros(8)),
        "application/x-protobuf",
    )
    post(
        c,
        15102,
        "/v1/logs",
        log_pb("pb-absent", List[UInt8](), List[UInt8]()),
        "application/x-protobuf",
    )
    post(
        c,
        15102,
        "/v1/traces",
        span_pb("pb-zero", _zeros(16), _zeros(8), _zeros(8)),
        "application/x-protobuf",
    )
    post(
        c,
        15102,
        "/v1/traces",
        span_pb("pb-absent", List[UInt8](), List[UInt8](), List[UInt8]()),
        "application/x-protobuf",
    )

    var real_logs = wait_lines("/tmp/mg_logs_http.jsonl", 3)
    var real_spans = wait_lines("/tmp/mg_traces_http.jsonl", 3)
    # What the real file exporter wrote: no id member for absent / zero ids.
    for i in range(len(real_logs)):
        check(
            not ('"' + z16 + '"' in real_logs[i]), "real file exporter wrote a zero id"
        )
    for i in range(len(real_spans)):
        check(
            not ('"' + z8 + '"' in real_spans[i]), "real file exporter wrote a zero id"
        )
    var got = decode_logs_json(real_logs[0])
    check(len(got[0].records) == 4, "json logs")
    for k in range(3):
        check(
            len(got[0].records[k].trace_id) == 0
            and len(got[0].records[k].span_id) == 0,
            "log id " + String(k),
        )
    check(len(got[0].records[3].trace_id) == 16, "real log trace id")
    # Our decoders give the same canonical result for the same input.
    diff("logs json in", canon_logs(got), canon_logs(decode_logs_json(logs)))
    var sgot = decode_traces_json(real_spans[0])
    for k in range(3):
        check(
            len(sgot[0].spans[k].trace_id) == 0
            and len(sgot[0].spans[k].span_id) == 0
            and len(sgot[0].spans[k].parent_span_id) == 0,
            "span id " + String(k),
        )
    diff("spans json in", canon_spans(sgot), canon_spans(decode_traces_json(spans)))
    # protobuf: our decoder == the real collector's output for the same bytes
    var pbz = log_pb("pb-zero", _zeros(16), _zeros(8))
    var g = decode_logs_request(Span(pbz))
    check(
        len(g[0].records[0].trace_id) == 0 and len(g[0].records[0].span_id) == 0,
        "pb log zero ids",
    )
    var sp = span_pb("pb-zero", _zeros(16), _zeros(8), _zeros(8))
    var sg = decode_traces_request(Span(sp))
    check(
        len(sg[0].spans[0].trace_id) == 0
        and len(sg[0].spans[0].span_id) == 0
        and len(sg[0].spans[0].parent_span_id) == 0,
        "pb span zero ids",
    )
    print("E2E-GAP-001 ok: absent, empty and zero ids are one thing everywhere")


# ---------------------------------------------------------------- E2E-GAP-002


def send_ours(mut c: HttpClient) raises:
    var ls = OtapStream("127.0.0.1", 15100, LOGS_PATH)
    var ts = OtapStream("127.0.0.1", 15100, TRACES_PATH)
    var ms = OtapStream("127.0.0.1", 15100, METRICS_PATH)
    var lsrc = _LogSrc()
    var tsrc = _SpanSrc()
    var msrc = _MetricSrc()
    var sent_logs = List[LogGroup]()
    var sent_spans = List[SpanGroup]()
    var sent_metrics = List[MetricGroup]()
    var nbatch = 0
    for seed in range(SEEDS):
        var r = Rng(7000 + seed)
        for b in range(3):
            var rich = _richness(b)
            var lg = rand_log_groups(r, rich)
            var sg = rand_span_groups(r, rich)
            var mg = rand_metric_groups(r, rich)
            strip_metrics(mg)
            for g in range(len(lg)):
                sent_logs.append(lg[g].copy())
            for g in range(len(sg)):
                sent_spans.append(sg[g].copy())
            for g in range(len(mg)):
                sent_metrics.append(mg[g].copy())
            lsrc.batches.append(lg^)
            tsrc.batches.append(sg^)
            msrc.batches.append(mg^)
            nbatch += 1
    var sizes = List[Int]()
    for _ in range(nbatch):
        sizes.append(1)
    ls.send_all(lsrc, sizes)
    ts.send_all(tsrc, sizes)
    ms.send_all(msrc, sizes)
    check(
        ls.dropped == 0 and ts.dropped == 0 and ms.dropped == 0,
        "real receiver rejected a batch",
    )

    var got_l = List[LogGroup]()
    for t in wait_lines("/tmp/mg_logs_arrow.jsonl", nbatch):
        var gs = decode_logs_json(t)
        for g in range(len(gs)):
            got_l.append(gs[g].copy())
    diff("ours->real logs", canon_logs(sent_logs), canon_logs(got_l))
    var got_s = List[SpanGroup]()
    for t in wait_lines("/tmp/mg_traces_arrow.jsonl", nbatch):
        var gs = decode_traces_json(t)
        for g in range(len(gs)):
            got_s.append(gs[g].copy())
    diff("ours->real traces", canon_spans(sent_spans), canon_spans(got_s))
    var got_m = List[MetricGroup]()
    for t in wait_lines("/tmp/mg_metrics_arrow.jsonl", nbatch):
        var gs = decode_metrics_json(t)
        for g in range(len(gs)):
            got_m.append(gs[g].copy())
    diff("ours->real metrics", canon_metrics(sent_metrics), canon_metrics(got_m))
    ls.shutdown()
    ts.shutdown()
    ms.shutdown()
    print(
        "E2E-GAP-002 ok:",
        nbatch,
        "batches per signal through the real otelarrow receiver",
    )


def strip_metrics(mut gs: List[MetricGroup]):
    """Metric `metadata` is METRIC_ATTRS, which the Go receiver rejects
    (docs/decisions.md): not sent."""
    for g in range(len(gs)):
        for m in range(len(gs[g].metrics)):
            gs[g].metrics[m].metadata = List[KeyValue]()


# ---------------------------------------------------------------- E2E-GAP-003


def captured(sig: String) raises -> List[BatchArrowRecords]:
    """Captured messages in arrival order."""
    var out = List[BatchArrowRecords]()
    var t = read_text(CAP + "/" + sig + ".idx")
    for l in t.split("\n"):
        if l.byte_length() == 0:
            continue
        var raw = List[UInt8]()
        with open(String(l.split(" ")[1]), "r") as f:
            raw = f.read_bytes()
        out.append(BatchArrowRecords.decode(Span(raw)))
    return out^


def stream_ids(sig: String) raises -> List[Int]:
    var ids = List[Int]()
    var t = read_text(CAP + "/" + sig + ".idx")
    for l in t.split("\n"):
        if l.byte_length() == 0:
            continue
        ids.append(Int(atol(String(l.split(" ")[0]))))
    return ids^


def wait_captured(sig: String, want: Int) raises:
    for _ in range(300):
        var n = 0
        try:
            for l in read_text(CAP + "/" + sig + ".idx").split("\n"):
                if l.byte_length() > 0:
                    n += 1
        except:
            pass
        if n >= want:
            sleep_ms(300)
            return
        sleep_ms(100)
    raise Error(sig + ": fewer than " + String(want) + " batches captured")


def state_for(sid: Int, mut sids: List[Int], mut states: List[OtapDecodeState]) -> Int:
    for k in range(len(sids)):
        if sids[k] == sid:
            return k
    sids.append(sid)
    states.append(OtapDecodeState())
    return len(sids) - 1


def test_real_exporter(mut c: HttpClient) raises:
    var sent_logs = List[LogGroup]()
    var sent_spans = List[SpanGroup]()
    var sent_metrics = List[MetricGroup]()
    var nbatch = 0
    for seed in range(SEEDS):
        var r = Rng(9000 + seed)
        r.allow_empty = False  # the Go encoder drops empty-valued attributes
        for b in range(3):
            var rich = _richness(b)
            var lg = rand_log_groups(r, rich)
            var sg = rand_span_groups(r, rich)
            var mg = rand_metric_groups(r, rich)
            strip_metrics(mg)
            post_json(c, 15101, "/v1/logs", encode_log_groups(lg))
            post_json(c, 15101, "/v1/traces", encode_trace_groups(sg))
            post_json(c, 15101, "/v1/metrics", encode_metric_groups(mg))
            for g in range(len(lg)):
                sent_logs.append(lg[g].copy())
            for g in range(len(sg)):
                sent_spans.append(sg[g].copy())
            for g in range(len(mg)):
                sent_metrics.append(mg[g].copy())
            nbatch += 1
    wait_captured("logs", nbatch)
    wait_captured("traces", nbatch)
    wait_captured("metrics", nbatch)
    var sids = List[Int]()
    var states = List[OtapDecodeState]()
    var got_l = List[LogGroup]()
    var bars = captured("logs")
    var ids = stream_ids("logs")
    for i in range(len(bars)):
        var gs = decode_logs(bars[i], states[state_for(ids[i], sids, states)])
        for g in range(len(gs)):
            got_l.append(gs[g].copy())
    diff("real->ours logs", canon_logs(sent_logs), canon_logs(got_l))
    sids = List[Int]()
    states = List[OtapDecodeState]()
    var got_s = List[SpanGroup]()
    bars = captured("traces")
    ids = stream_ids("traces")
    for i in range(len(bars)):
        var gs = decode_traces(bars[i], states[state_for(ids[i], sids, states)])
        for g in range(len(gs)):
            got_s.append(gs[g].copy())
    diff("real->ours traces", canon_spans(sent_spans), canon_spans(got_s))
    sids = List[Int]()
    states = List[OtapDecodeState]()
    var got_m = List[MetricGroup]()
    bars = captured("metrics")
    ids = stream_ids("metrics")
    for i in range(len(bars)):
        var gs = decode_metrics(bars[i], states[state_for(ids[i], sids, states)])
        for g in range(len(gs)):
            got_m.append(gs[g].copy())
    diff("real->ours metrics", canon_metrics(sent_metrics), canon_metrics(got_m))
    print(
        "E2E-GAP-003 ok:", nbatch, "batches per signal from the real otelarrow exporter"
    )


def test_negative_duration() raises:
    """E2E-GAP-004: a span ending before it starts. The SPANS table stores
    start_time and duration_time (an Int64 Duration); the real receiver computes
    end = start + duration with wrapping, so a negative duration restores the
    exact end. Nothing is clamped (docs/decisions.md)."""
    var before = len(lines_of("/tmp/mg_traces_arrow.jsonl"))
    var sp = TraceSpan("backwards", List[UInt8](), List[UInt8](), 1)
    sp.start_time_unix_nano = 2_000_000_000_000_000_100
    sp.end_time_unix_nano = 1_000_000_000_000_000_005
    var sp2 = TraceSpan("zero-length", List[UInt8](), List[UInt8](), 1)
    sp2.start_time_unix_nano = 7
    sp2.end_time_unix_nano = 7
    var g = SpanGroup(Resource(), Scope())
    g.spans.append(sp^)
    g.spans.append(sp2^)
    var gs = List[SpanGroup]()
    gs.append(g^)
    var src = _SpanSrc()
    src.batches.append(gs.copy())
    var sizes = List[Int]()
    sizes.append(2)
    var st = OtapStream("127.0.0.1", 15100, TRACES_PATH)
    st.send_all(src, sizes)
    st.shutdown()
    var ls = wait_lines("/tmp/mg_traces_arrow.jsonl", before + 1)
    var got = decode_traces_json(ls[len(ls) - 1])
    diff("negative duration", canon_spans(gs), canon_spans(got))
    var found = False
    for i in range(len(got[0].spans)):
        if got[0].spans[i].name == "backwards":
            found = True
            check(
                got[0].spans[i].end_time_unix_nano == 1_000_000_000_000_000_005,
                "end before start not preserved by the real receiver",
            )
    check(found, "span missing")
    print("E2E-GAP-004 ok: end before start survives the real otelarrow receiver")


def test_metric_attrs_probe() raises:
    """E2E-GAP-005: tripwire for issue #4 (otel-arrow#5005). The real receiver
    must still reject a batch carrying METRIC_ATTRS (the encoder default is on for
    the Rust target, so the Go-collector tests strip metadata). When this fails
    because the batch was accepted, drop strip_metrics."""
    var r = Rng(4242)
    var mg = rand_metric_groups(r, 30)
    var tagged = 0
    for g in range(len(mg)):
        for m in range(len(mg[g].metrics)):
            mg[g].metrics[m].metadata = List[KeyValue]()
            mg[g].metrics[m].metadata.append(KeyValue("probe", AnyValue("1")))
            tagged += 1
    check(tagged > 0, "probe needs at least one metric")
    var src = _AttrMetricSrc()
    src.batches.append(mg^)
    var st = OtapStream("127.0.0.1", 15100, METRICS_PATH)
    st.max_retries = 1
    var sizes = List[Int]()
    sizes.append(1)
    st.send_all(src, sizes)
    st.shutdown()
    check(
        st.exported == 0 and st.dropped == 1,
        (
            "the Go receiver now ACCEPTS METRIC_ATTRS: drop strip_metrics and the"
            " Go-specific handling (issue #4, otel-arrow#5005)"
        ),
    )
    print("E2E-GAP-005 ok: real otelarrow receiver still rejects METRIC_ATTRS")


def main() raises:
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    _ = sh("rm -f /tmp/mg_*.jsonl; rm -rf " + CAP + " && mkdir -p " + CAP)
    _ = sh(
        "mojo run -I build -I . tests/pyref/zstd_capture.mojo "
        + CAP
        + " 15103 280 > /tmp/mg_cap.log 2>&1 &"
    )
    for _ in range(900):
        if sh("test -f " + CAP + "/ready") == 0:
            break
        sleep_ms(100)
    check(sh("test -f " + CAP + "/ready") == 0, "capture server did not start")
    _ = sh(
        "build/otelcol/otelcol-contrib --config tests/pyref/otelcol_modelgaps.yaml >"
        " /tmp/mg_col.log 2>&1 & echo $! > /tmp/mg_col.pid"
    )
    var up = False
    for _ in range(100):
        if sh("grep -q 'Everything is ready' /tmp/mg_col.log") == 0:
            up = True
            break
        sleep_ms(100)
    check(up, "collector did not start; see /tmp/mg_col.log")
    var c = HttpClient()
    try:
        test_ids(c)
        send_ours(c)
        test_real_exporter(c)
        test_negative_duration()
        test_metric_attrs_probe()
    finally:
        c.close()
        _ = sh("kill $(cat /tmp/mg_col.pid) 2>/dev/null")
        _ = sh("touch " + CAP + "/stop")
