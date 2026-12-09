"""BENCH-010: OTAP load generator (logs or traces) using the repo's own encoders.

    loadgen_otap <host> <port> <signal logs|traces> <records> <batch> <compression> [inflight] [fresh]

The first 8 batches are encoded for real (distinct content, schema + dictionary
deltas); later batches replay copies of batches 4..7 with fresh batch ids, so the
generator is not the bottleneck (Mojo's Arrow encoder does ~16k records/s; the
collectors under test are faster). `fresh` as 8th arg encodes every batch.
Prints one JSON line: records, seconds, exported, dropped."""

from std.sys import argv
from std.time import monotonic

from mojo_otel.otap.exporter import LOGS_PATH
from mojo_otel.otap.logs import OtapLogsEncoder
from mojo_otel.otap.stream import OtapSource, OtapStream
from mojo_otel.otap.trace_exporter import TRACES_PATH
from mojo_otel.otap.traces import OtapTracesEncoder
from mojo_otel.proto.arrow import BatchArrowRecords
from mojo_otel.sdk.trace import Span, SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope

comptime BODY = (
    "GET /api/v1/orders/12345 200 18ms user=ada region=eu-west-1 cache=miss"
    " upstream=10.1.2.3:8080 request completed successfully; payload processed,"
    " items=17 total=129.50 currency=EUR note=lorem ipsum dolor sit amet consectetur"
    " adipiscing"
)


def _attrs(i: Int) -> List[KeyValue]:
    var a = List[KeyValue]()
    a.append(KeyValue("http.method", AnyValue("GET")))
    a.append(KeyValue("http.route", AnyValue("/api/v1/orders/{id}")))
    a.append(KeyValue("http.status_code", AnyValue(200 + (i % 5))))
    a.append(KeyValue("user.id", AnyValue("user-" + String(i % 1000))))
    a.append(KeyValue("region", AnyValue("eu-west-" + String(i % 3))))
    a.append(KeyValue("cache.hit", AnyValue(i % 2 == 0)))
    a.append(KeyValue("duration_ms", AnyValue(Float64(i % 97) * 0.37)))
    a.append(KeyValue("request.id", AnyValue("req-" + String(i))))
    a.append(KeyValue("host.name", AnyValue("node-" + String(i % 16))))
    a.append(KeyValue("k8s.pod", AnyValue("pod-" + String(i % 64))))
    return a^


def log_groups(res: Resource, base: Int, n: Int) -> List[LogGroup]:
    var g = LogGroup(res, Scope())
    for i in range(n):
        var r = LogRecord(String(BODY))
        r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + (base + i) * 1000)
        r.severity_text = "INFO"
        r.attributes = _attrs(base + i)
        g.records.append(r^)
    var gs = List[LogGroup]()
    gs.append(g^)
    return gs^


def span_groups(res: Resource, base: Int, n: Int) -> List[SpanGroup]:
    var g = SpanGroup(res, Scope())
    for i in range(n):
        var j = base + i
        var tid = List[UInt8](length=16, fill=UInt8(j % 250 + 1))
        var sid = List[UInt8](length=8, fill=UInt8(j % 200 + 1))
        var s = Span("GET /api/v1/orders", tid^, sid^, 2)
        s.start_time_unix_nano = UInt64(1_700_000_000_000_000_000 + j * 1000)
        s.end_time_unix_nano = s.start_time_unix_nano + 5000000
        s.attributes = _attrs(j)
        g.spans.append(s^)
    var gs = List[SpanGroup]()
    gs.append(g^)
    return gs^


struct ReplaySource(Movable, OtapSource):
    var logs: Bool
    var res: Resource
    var batch: Int
    var fresh: Bool
    var llog: OtapLogsEncoder
    var ltr: OtapTracesEncoder
    var warm: List[BatchArrowRecords]
    var k: Int

    def __init__(out self, logs: Bool, res: Resource, batch: Int, fresh: Bool):
        self.logs = logs
        self.res = res.copy()
        self.batch = batch
        self.fresh = fresh
        self.llog = OtapLogsEncoder()
        self.ltr = OtapTracesEncoder()
        self.warm = List[BatchArrowRecords]()
        self.k = 0

    def reset(mut self):
        self.llog = OtapLogsEncoder()
        self.ltr = OtapTracesEncoder()
        self.warm = List[BatchArrowRecords]()
        self.k = 0

    def _real(mut self) raises -> BatchArrowRecords:
        var base = self.k * self.batch
        if self.logs:
            return self.llog.encode_groups(log_groups(self.res, base, self.batch))
        var all = self.ltr.encode_all(span_groups(self.res, base, self.batch))
        return all[0].copy()

    def encode_batch(mut self, idx: Int) raises -> BatchArrowRecords:
        var bar: BatchArrowRecords
        if self.fresh or self.k < 8:
            bar = self._real()
            if self.k < 8:
                self.warm.append(bar.copy())
        else:
            bar = self.warm[4 + self.k % 4].copy()
        bar.batch_id = Int64(self.k)
        self.k += 1
        return bar^


def main() raises:
    var a = argv()
    var host = String(a[1])
    var port = Int(String(a[2]))
    var signal = String(a[3])
    var n = Int(String(a[4]))
    var batch = Int(String(a[5]))
    var comp = String(a[6])
    if comp == "none":
        comp = String("")
    var inflight = 1
    if len(a) > 7:
        inflight = Int(String(a[7]))
    var fresh = len(a) > 8 and String(a[8]) == "fresh"
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("bench")))
    res.attributes.append(KeyValue("host.name", AnyValue("bench-host")))
    var logs = signal == "logs"
    var stream = OtapStream(
        host,
        port,
        LOGS_PATH if logs else TRACES_PATH,
        False,
        "",
        True,
        3,
        inflight,
        1000,
        50000,
        comp,
        False,
    )
    var src = ReplaySource(logs, res, batch, fresh)
    var t0 = monotonic()
    var batches = n // batch
    var done = 0
    while done < batches:
        var chunk = min(64, batches - done)
        var sizes = List[Int]()
        for _ in range(chunk):
            sizes.append(batch)
        stream.send_all(src, sizes)
        done += chunk
    stream.shutdown()
    var secs = Float64(monotonic() - t0) / 1e9
    print(
        '{"records": '
        + String(batches * batch)
        + ', "seconds": '
        + String(secs)
        + ', "exported": '
        + String(stream.exported)
        + ', "dropped": '
        + String(stream.dropped)
        + "}"
    )
