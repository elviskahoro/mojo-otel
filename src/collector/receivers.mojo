"""Receivers (COL-080..COL-089): the receiver contract, the `testdata` receiver.
The network receivers (otlp, otelarrow) are in netrecv.mojo.

Receiver contract. The main loop owns
`poll`; a receiver never blocks:

    bind(engine_addr, index)       (network receivers) address of the Engine and own index
    start() raises                 bind/listen (called once)
    fds(out)                       append src.server.sock.PollFd(fd, events) to poll
    service(ready, inbox)          called every loop turn with the poll results
                                   (use sock.ready_events(ready, fd)); either answer
                                   requests inline through the engine (network
                                   receivers: `Engine.dispatch`) or append
                                   `Inbound{batch, token}` to `inbox`
    complete(token, accepted, msg) the pipeline answered: reply to the client
                                   (OTLP: 200 / 503 UNAVAILABLE, OTAP: StatusOK /
                                   UNAVAILABLE) when accepted is False
    tick(now_ms, inbox)            timers (testdata pacing, keepalives)
    next_deadline_ms() -> Int      monotonic ms of the next tick, -1 none
    finished() -> Bool             True when a finite source is exhausted
    shutdown()                     close sockets

`token` is chosen by the receiver (e.g. a request id). Integration steps for
the real receivers are in docs/collector.md.
"""

from mojo_otel.server.sock import PollFd
from mojo_otel.collector.batch import Batch
from mojo_otel.collector.filein import file_wall_ns, load_paths, rewrite_now
from mojo_otel.collector.yaml import Node
from mojo_otel.sdk.metrics import (
    HistogramDataPoint,
    Metric,
    MetricGroup,
    MetricKind,
    NumberDataPoint,
)
from mojo_otel.sdk.trace import Span, SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope


struct Inbound(Copyable, Movable):
    var batch: Batch
    var token: Int

    def __init__(out self, var batch: Batch, token: Int):
        self.batch = batch^
        self.token = token


trait Receiver(Movable):
    def start(mut self) raises:
        ...

    def fds(self, mut out: List[PollFd]):
        ...

    def service(mut self, ready: List[PollFd], mut inbox: List[Inbound]) raises:
        ...

    def complete(mut self, token: Int, accepted: Bool, message: String) raises:
        ...

    def tick(mut self, now_ms: Int, mut inbox: List[Inbound]):
        ...

    def next_deadline_ms(self) -> Int:
        ...

    def finished(self) -> Bool:
        ...

    def shutdown(mut self):
        ...


def _gen_logs(first: Int, n: Int) -> Batch:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("testdata")))
    var sc = Scope("testdata", "1.0")
    var g = LogGroup(res, sc)
    for k in range(first, first + n):
        var r = LogRecord("testdata log " + String(k))
        r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + k)
        r.severity_text = "INFO"
        r.attributes.append(KeyValue("n", AnyValue(k)))
        r.attributes.append(KeyValue("s", AnyValue("v" + String(k % 3))))
        g.records.append(r^)
    var b = Batch()
    b.logs.append(g^)
    return b^


def _gen_spans(first: Int, n: Int) -> Batch:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("testdata")))
    var g = SpanGroup(res, Scope("testdata", "1.0"))
    for k in range(first, first + n):
        var tid = List[UInt8]()
        for i in range(16):
            tid.append(UInt8((k * 7 + i + 1) & 0xFF))
        var sid = List[UInt8]()
        for i in range(8):
            sid.append(UInt8((k * 3 + i + 1) & 0xFF))
        var s = Span("testdata span " + String(k), tid^, sid^, 2)
        s.start_time_unix_nano = UInt64(1_700_000_000_000_000_000 + k * 1000)
        s.end_time_unix_nano = s.start_time_unix_nano + 500
        s.attributes.append(KeyValue("n", AnyValue(k)))
        g.spans.append(s^)
    var b = Batch()
    b.spans.append(g^)
    return b^


def _gen_metrics(first: Int, n: Int) -> Batch:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("testdata")))
    var g = MetricGroup(res, Scope("testdata", "1.0"))
    for k in range(first, first + n):
        var m = Metric("testdata.gauge." + String(k), MetricKind.GAUGE)
        m.unit = "1"
        var p = NumberDataPoint(k * 10, UInt64(1_700_000_000_000_000_000 + k))
        p.attributes.append(KeyValue("n", AnyValue(k)))
        m.number_points.append(p^)
        g.metrics.append(m^)
    var b = Batch()
    b.metrics.append(g^)
    return b^


struct TestdataReceiver(Receiver):
    """`testdata`: generates `logs` / `traces` / `metrics` records in groups of
    `records_per_batch`, one batch per tick, `interval` apart (0 = as fast as
    the loop turns). Deterministic content. Settings: logs, traces, metrics,
    records_per_batch, interval."""

    var logs: Int
    var traces: Int
    var metrics: Int
    var per_batch: Int
    var interval_ms: Int
    var emitted_logs: Int
    var emitted_traces: Int
    var emitted_metrics: Int
    var next_at: Int
    var accepted_batches: Int
    var refused_batches: Int
    var last_refusal: String
    # file input (COL-1000..): replay of OTLP/JSON or protobuf files
    var paths: List[String]
    var file_signal: Int
    var file_format: String
    var file_framing: String
    var units: List[Batch]
    var pos: Int
    var loops_done: Int
    var loop_limit: Int  # passes over the files; -1 = forever
    var rate: Int  # records per second (0 = unpaced)
    var rewrite: Bool

    def __init__(
        out self,
        logs: Int,
        traces: Int,
        metrics: Int,
        per_batch: Int = 10,
        interval_ms: Int = 0,
    ):
        self.logs = logs
        self.traces = traces
        self.metrics = metrics
        self.per_batch = per_batch if per_batch > 0 else 1
        self.interval_ms = interval_ms
        self.emitted_logs = 0
        self.emitted_traces = 0
        self.emitted_metrics = 0
        self.next_at = 0
        self.accepted_batches = 0
        self.refused_batches = 0
        self.last_refusal = ""
        self.paths = List[String]()
        self.file_signal = -1
        self.file_format = "auto"
        self.file_framing = "auto"
        self.units = List[Batch]()
        self.pos = 0
        self.loops_done = 0
        self.loop_limit = 1
        self.rate = 0
        self.rewrite = False

    @staticmethod
    def from_config(n: Node) raises -> TestdataReceiver:
        var r = TestdataReceiver(
            n.int_("logs", 0),
            n.int_("traces", 0),
            n.int_("metrics", 0),
            n.int_("records_per_batch", 10),
            n.dur_ms("interval", 0),
        )
        if n.has("path"):
            r.paths.append(n.str_("path"))
        if n.has("paths"):
            var l = n.str_list("paths")
            for i in range(len(l)):
                r.paths.append(l[i])
        if len(r.paths) > 0:
            if r.logs + r.traces + r.metrics > 0:
                raise Error(
                    "testdata: generator counts (logs/traces/metrics) and file input"
                    " (path/paths) are exclusive"
                )
            var sg = n.str_("signal", "auto")
            if sg == "logs":
                r.file_signal = 0
            elif sg == "traces":
                r.file_signal = 1
            elif sg == "metrics":
                r.file_signal = 2
            elif sg != "auto":
                raise Error(
                    "testdata: signal must be logs, traces, metrics or auto, got '"
                    + sg
                    + "'"
                )
            r.file_format = n.str_("format", "auto")
            if (
                r.file_format != "auto"
                and r.file_format != "json"
                and r.file_format != "proto"
            ):
                raise Error("testdata: format must be auto, json or proto")
            r.file_framing = n.str_("framing", "auto")
            if (
                r.file_framing != "auto"
                and r.file_framing != "single"
                and r.file_framing != "delimited"
            ):
                raise Error("testdata: framing must be auto, single or delimited")
            var lp = n.str_("loop", "1")
            if lp == "forever":
                r.loop_limit = -1
            else:
                r.loop_limit = n.int_("loop", 1)
                if r.loop_limit < 1:
                    raise Error("testdata: loop must be >= 1 or forever")
            r.rate = n.int_("rate", 0)
            if r.rate < 0:
                raise Error("testdata: rate must be >= 0")
            var ts = n.str_("timestamps", "keep")
            if ts != "keep" and ts != "rewrite_now":
                raise Error("testdata: timestamps must be keep or rewrite_now")
            r.rewrite = ts == "rewrite_now"
        return r^

    def start(mut self) raises:
        if len(self.paths) > 0:
            self.units = load_paths(
                self.paths, self.file_signal, self.file_format, self.file_framing
            )
            if len(self.units) == 0:
                self.loops_done = self.loop_limit if self.loop_limit > 0 else 1

    def fds(self, mut out: List[PollFd]):
        pass

    def service(mut self, ready: List[PollFd], mut inbox: List[Inbound]) raises:
        pass

    def complete(mut self, token: Int, accepted: Bool, message: String) raises:
        if accepted:
            self.accepted_batches += 1
        else:
            self.refused_batches += 1
            self.last_refusal = message

    def tick(mut self, now_ms: Int, mut inbox: List[Inbound]):
        if self.finished() or now_ms < self.next_at:
            return
        self.next_at = now_ms + self.interval_ms
        if len(self.paths) > 0:
            if len(self.units) == 0:
                return
            var b = self.units[self.pos].copy()
            var n = b.item_count()
            if self.rewrite:
                rewrite_now(b, file_wall_ns())
            inbox.append(Inbound(b^, 0))
            if self.rate > 0:
                var wait = n * 1000 // self.rate
                if wait > self.interval_ms:
                    self.next_at = now_ms + wait
            self.pos += 1
            if self.pos >= len(self.units):
                self.pos = 0
                self.loops_done += 1
            return
        if self.emitted_logs < self.logs:
            var n = min(self.per_batch, self.logs - self.emitted_logs)
            inbox.append(Inbound(_gen_logs(self.emitted_logs, n), 0))
            self.emitted_logs += n
        if self.emitted_traces < self.traces:
            var n = min(self.per_batch, self.traces - self.emitted_traces)
            inbox.append(Inbound(_gen_spans(self.emitted_traces, n), 0))
            self.emitted_traces += n
        if self.emitted_metrics < self.metrics:
            var n = min(self.per_batch, self.metrics - self.emitted_metrics)
            inbox.append(Inbound(_gen_metrics(self.emitted_metrics, n), 0))
            self.emitted_metrics += n

    def next_deadline_ms(self) -> Int:
        return -1 if self.finished() else self.next_at

    def finished(self) -> Bool:
        if len(self.paths) > 0:
            return self.loop_limit > 0 and self.loops_done >= self.loop_limit
        return (
            self.emitted_logs >= self.logs
            and self.emitted_traces >= self.traces
            and self.emitted_metrics >= self.metrics
        )

    def shutdown(mut self):
        pass
