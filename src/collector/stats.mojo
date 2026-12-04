"""Self-metrics: per-component counters (COL-090), dumped as JSON.

accepted / refused / sent / failed are counted in items (log records, spans,
metric data points). Receivers: accepted = handed to a pipeline, refused = a
pipeline pushed back. Processors: accepted / refused (e.g. memory_limiter).
Exporters: accepted = enqueued, refused = queue full, sent = delivered,
failed = dropped after the retry budget."""

from mojo_otel.collector.config import Kind
from mojo_otel.collector.util import split_on, sub
from mojo_otel.otlp.json import json_string


struct ComponentStats(Copyable, Movable):
    var kind: Int
    var id: String
    var accepted: Int
    var refused: Int
    var sent: Int
    var failed: Int
    var queued: Int  # current queue length in batches (exporters)

    def __init__(out self, kind: Int, id: String):
        self.kind = kind
        self.id = id
        self.accepted = 0
        self.refused = 0
        self.sent = 0
        self.failed = 0
        self.queued = 0


struct SelfMetrics(Copyable, Movable):
    var stats: List[ComponentStats]

    def __init__(out self):
        self.stats = List[ComponentStats]()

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
            out += '{"kind":' + json_string(Kind.name(s.kind)) + ',"id":' + json_string(s.id)
            out += ',"accepted":' + String(s.accepted) + ',"refused":' + String(s.refused)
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
            out += String(s.kind) + "\t" + s.id + "\t" + String(s.accepted) + "\t" + String(s.refused)
            out += "\t" + String(s.sent) + "\t" + String(s.failed) + "\t" + String(s.queued) + "\n"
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
