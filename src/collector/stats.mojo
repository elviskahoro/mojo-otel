"""Self-metrics: per-component counters (COL-090), dumped as JSON.

accepted / refused / sent / failed are counted in items (log records, spans,
metric data points). Receivers: accepted = handed to a pipeline, refused = a
pipeline pushed back. Processors: accepted / refused (e.g. memory_limiter).
Exporters: accepted = enqueued, refused = queue full, sent = delivered,
failed = dropped after the retry budget."""

from mojo_otel.collector.config import Kind
from mojo_otel.collector.tellog import TelLogger
from mojo_otel.collector.util import split_on, sub
from mojo_otel.otlp.json import json_string


comptime N_BOUNDS = 22


def batch_bounds() -> List[Int]:
    return [
        10,
        25,
        50,
        75,
        100,
        250,
        500,
        750,
        1000,
        2000,
        3000,
        4000,
        5000,
        6000,
        7000,
        8000,
        9000,
        10000,
        20000,
        30000,
        50000,
        100000,
    ]


struct ComponentStats(Copyable, Movable):
    var kind: Int
    var id: String
    var accepted: Int
    var refused: Int
    var sent: Int
    var failed: Int
    var queued: Int  # current queue length in batches (exporters)
    # per-signal items for self-telemetry (COL-1100): index which*3+signal,
    # which = accepted, refused, sent, failed; signal = logs, traces, metrics
    var sig: List[Int]
    # receivers: [(transport*3+signal)*2 + (0 accepted, 1 refused)], transport = none, grpc, http
    var tr: List[Int]
    var attempt_fail: Int  # failed delivery attempts (exporters; includes retried ones)
    # processors: batch send size histogram (bounds in `BATCH_BOUNDS`) and triggers
    var hist: List[Int]
    var hist_sum: Int
    var hist_count: Int
    var trig_timeout: Int
    var trig_size: Int

    def __init__(out self, kind: Int, id: String):
        self.sig = List[Int](length=12, fill=0)
        self.tr = List[Int](length=18, fill=0)
        self.attempt_fail = 0
        self.hist = List[Int](length=N_BOUNDS + 1, fill=0)
        self.hist_sum = 0
        self.hist_count = 0
        self.trig_timeout = 0
        self.trig_size = 0
        self.kind = kind
        self.id = id
        self.accepted = 0
        self.refused = 0
        self.sent = 0
        self.failed = 0
        self.queued = 0


struct SelfMetrics(Copyable, Movable):
    var stats: List[ComponentStats]
    var log: TelLogger  # service.telemetry.logs (disabled unless configured)

    def __init__(out self):
        self.stats = List[ComponentStats]()
        self.log = TelLogger()

    def add_sig(mut self, idx: Int, which: Int, logs: Int, spans: Int, points: Int):
        self.stats[idx].sig[which * 3] += logs
        self.stats[idx].sig[which * 3 + 1] += spans
        self.stats[idx].sig[which * 3 + 2] += points

    def add_tr(
        mut self,
        idx: Int,
        transport: Int,
        refused: Bool,
        logs: Int,
        spans: Int,
        points: Int,
    ):
        var o = transport * 6 + (1 if refused else 0)
        self.stats[idx].tr[o] += logs
        self.stats[idx].tr[o + 2] += spans
        self.stats[idx].tr[o + 4] += points

    def observe_batch(mut self, idx: Int, items: Int, timeout: Bool):
        """A batch processor emitted a batch of `items` (timeout or size trigger)."""
        var b = 0
        var bounds = batch_bounds()
        while b < N_BOUNDS and items > bounds[b]:
            b += 1
        self.stats[idx].hist[b] += 1
        self.stats[idx].hist_sum += items
        self.stats[idx].hist_count += 1
        if timeout:
            self.stats[idx].trig_timeout += 1
        else:
            self.stats[idx].trig_size += 1

    def register(mut self, kind: Int, id: String) -> Int:
        for i in range(len(self.stats)):
            if self.stats[i].kind == kind and self.stats[i].id == id:
                return i
        self.stats.append(ComponentStats(kind, id))
        return len(self.stats) - 1

    def dump(self) -> String:
        """One JSON object: {"components":[{...}]}."""
        var out = String('{"components":[')
        for i in range(len(self.stats)):
            ref s = self.stats[i]
            if i > 0:
                out += ","
            out += (
                '{"kind":'
                + json_string(Kind.name(s.kind))
                + ',"id":'
                + json_string(s.id)
            )
            out += (
                ',"accepted":' + String(s.accepted) + ',"refused":' + String(s.refused)
            )
            out += ',"sent":' + String(s.sent) + ',"failed":' + String(s.failed)
            out += ',"queued":' + String(s.queued) + "}"
        out += "]}"
        return out^

    def to_lines(self) -> String:
        """Tab-separated `kind id accepted refused sent failed queued` lines:
        the worker -> supervisor exchange format."""
        var out = String("")
        for i in range(len(self.stats)):
            ref s = self.stats[i]
            out += (
                String(s.kind)
                + "\t"
                + s.id
                + "\t"
                + String(s.accepted)
                + "\t"
                + String(s.refused)
            )
            out += (
                "\t"
                + String(s.sent)
                + "\t"
                + String(s.failed)
                + "\t"
                + String(s.queued)
                + "\n"
            )
        return out^

    def merge_lines(mut self, text: String) raises:
        """Add the counters of a `to_lines` dump to this one (by kind and id)."""
        for line in split_on(text, 10):
            var f = split_on(line, 9)
            if len(f) != 7:
                continue
            var idx = self.register(Int(atol(f[0])), f[1])
            self.stats[idx].accepted += Int(atol(f[2]))
            self.stats[idx].refused += Int(atol(f[3]))
            self.stats[idx].sent += Int(atol(f[4]))
            self.stats[idx].failed += Int(atol(f[5]))
            self.stats[idx].queued += Int(atol(f[6]))
