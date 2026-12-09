"""RT-PROP-001..003: seeded random models survive every encoder/decoder pair.

For each signal (logs, traces, metrics) and each of N fixed seeds, a random
valid model (see tests/pyref/rand_models.mojo) is encoded with OTAP (through
the protobuf wire format, several batches per encoder so optional columns
switch on mid-stream), OTLP protobuf and OTLP/JSON, decoded again, and compared
canonically (`otap.decode.canon`, which ignores set order, grouping and
absent-vs-all-zero ids but nothing else). Includes: log event_name / flags /
dropped counts, absent and zero ids, spans whose end is before start, event and
link dropped counts, histogram sum presence, exp-histogram zero_threshold,
summary start time, exemplar filtered attributes, metric flags and metadata.

The first failure per (signal, codec) is printed with its seed; the test fails
when any pair differs.
"""

from mojo_otel.collector.otlp_json_in import (
    decode_logs_json,
    decode_metrics_json,
    decode_traces_json,
)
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
from mojo_otel.otap.traces import OtapTracesEncoder
from mojo_otel.otlp.json import encode_log_groups
from mojo_otel.otlp.json_metrics import encode_metric_groups
from mojo_otel.otlp.json_traces import encode_trace_groups
from mojo_otel.otlp.proto_logs import decode_logs_request, encode_logs_request
from mojo_otel.otlp.proto_metrics import decode_metrics_request, encode_metrics_request
from mojo_otel.otlp.proto_traces import decode_traces_request, encode_traces_request
from mojo_otel.proto.arrow import BatchArrowRecords
from tests.pyref.rand_models import (
    Rng,
    rand_log_groups,
    rand_metric_groups,
    rand_span_groups,
)

comptime SEEDS = 60
comptime RICH = 3  # batches per OTAP encoder: optional columns appear over time


def _wire(bar: BatchArrowRecords) raises -> BatchArrowRecords:
    var raw = bar.encode()
    return BatchArrowRecords.decode(Span(raw))


def _richness(b: Int, r: Rng) -> Int:
    # batch 0: mostly bare; later batches switch optional columns on.
    if b == 0:
        return 0
    return 30 if b == 1 else 90


struct Report(Movable):
    var failures: Int
    var seen: List[String]

    def __init__(out self):
        self.failures = 0
        self.seen = List[String]()

    def note(mut self, label: String, seed: Int, detail: String):
        self.failures += 1
        for i in range(len(self.seen)):
            if self.seen[i] == label:
                return
        self.seen.append(label)
        print("FAIL", label, "seed", seed, ":", detail)

    def check(
        mut self, label: String, seed: Int, want: List[String], got: List[String]
    ):
        var d = first_diff(want, got)
        if d.byte_length() > 0:
            self.note(label, seed, d)


def test_logs(mut rep: Report) raises:
    for seed in range(SEEDS):
        var r = Rng(seed)
        var enc = OtapLogsEncoder()
        var st = OtapDecodeState()
        for b in range(RICH):
            var gs = rand_log_groups(r, _richness(b, r))
            var want = canon_logs(gs)
            try:
                var got = decode_logs(_wire(enc.encode_groups(gs)), st)
                rep.check("logs/otap", seed, want, canon_logs(got))
            except e:
                rep.note("logs/otap", seed, "raised " + String(e))
            try:
                var pb = encode_logs_request(gs)
                rep.check(
                    "logs/proto", seed, want, canon_logs(decode_logs_request(Span(pb)))
                )
            except e:
                rep.note("logs/proto", seed, "raised " + String(e))
            try:
                rep.check(
                    "logs/json",
                    seed,
                    want,
                    canon_logs(decode_logs_json(encode_log_groups(gs))),
                )
            except e:
                rep.note("logs/json", seed, "raised " + String(e))


def test_traces(mut rep: Report) raises:
    for seed in range(SEEDS):
        var r = Rng(1000 + seed)
        var enc = OtapTracesEncoder()
        var st = OtapDecodeState()
        for b in range(RICH):
            var gs = rand_span_groups(r, _richness(b, r))
            var want = canon_spans(gs)
            try:
                var got = decode_traces(_wire(enc.encode(gs)), st)
                rep.check("traces/otap", seed, want, canon_spans(got))
            except e:
                rep.note("traces/otap", seed, "raised " + String(e))
            try:
                var pb = encode_traces_request(gs)
                rep.check(
                    "traces/proto",
                    seed,
                    want,
                    canon_spans(decode_traces_request(Span(pb))),
                )
            except e:
                rep.note("traces/proto", seed, "raised " + String(e))
            try:
                rep.check(
                    "traces/json",
                    seed,
                    want,
                    canon_spans(decode_traces_json(encode_trace_groups(gs))),
                )
            except e:
                rep.note("traces/json", seed, "raised " + String(e))


def test_metrics(mut rep: Report) raises:
    for seed in range(SEEDS):
        var r = Rng(2000 + seed)
        var enc = OtapMetricsEncoder()
        enc.emit_metric_attrs = True  # METRIC_ATTRS: our decoder reads them
        var st = OtapDecodeState()
        for b in range(RICH):
            var gs = rand_metric_groups(r, _richness(b, r))
            var want = canon_metrics(gs)
            try:
                var got = decode_metrics(_wire(enc.encode_groups(gs)), st)
                rep.check("metrics/otap", seed, want, canon_metrics(got))
            except e:
                rep.note("metrics/otap", seed, "raised " + String(e))
            try:
                var pb = encode_metrics_request(gs)
                rep.check(
                    "metrics/proto",
                    seed,
                    want,
                    canon_metrics(decode_metrics_request(Span(pb))),
                )
            except e:
                rep.note("metrics/proto", seed, "raised " + String(e))
            try:
                rep.check(
                    "metrics/json",
                    seed,
                    want,
                    canon_metrics(decode_metrics_json(encode_metric_groups(gs))),
                )
            except e:
                rep.note("metrics/json", seed, "raised " + String(e))


def main() raises:
    var rep = Report()
    test_logs(rep)
    test_traces(rep)
    test_metrics(rep)
    if rep.failures > 0:
        raise Error("RT-PROP: " + String(rep.failures) + " round trips differ")
    print("RT-PROP-001/002/003 ok:", SEEDS, "seeds x 3 batches x 3 signals x 3 codecs")
