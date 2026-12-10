"""The data-path engine (COL-110..COL-139): pipelines, exporter slots with
queue/retry, self-metrics. Receivers live outside (collector.mojo/pipeline.mojo)
so network handlers can reach the engine through its address without aliasing
the receiver list.

Data path: receiver -> `Engine.dispatch` -> for each pipeline of the signal that
lists the receiver: processors in order (each may emit 0..n batches) -> fan-out
to every exporter (a copy per exporter). Exporter failures are isolated: each
exporter has its own sending queue and retry state. Backpressure: a refusing
processor (memory_limiter) or a fan-out where every exporter's queue is full
makes `dispatch` return (False, message); receivers answer UNAVAILABLE / 503.
"""

from std.ffi import external_call

from mojo_otel.budget import BUDGET_BLOCK_BYTES, budget_init, budget_limit_from_env
from mojo_otel.collector.batch import Batch
from mojo_otel.mem import Buf
from mojo_otel.collector.config import CollectorConfig, Kind, Signal
from mojo_otel.collector.exporters import ExporterVariant, exp_consume, exp_shutdown
from mojo_otel.collector.processors import (
    ProcessorVariant,
    proc_deadline,
    proc_drain,
    proc_process,
    proc_tick,
)
from mojo_otel.collector.pqueue import PersistentQueue
from mojo_otel.collector.stats import SelfMetrics
from mojo_otel.collector.tellog import kv_i, kv_s
from mojo_otel.collector.util import mono_ms
from mojo_otel.collector.yaml import Node


struct QueueItem(Copyable, Movable):
    var batch: Batch
    var items: Int
    var attempts: Int
    var next_at: Int
    var first_at: Int
    var seq: Int  # persistent-queue record (-1: memory only)

    def __init__(out self, var batch: Batch, items: Int, now: Int, seq: Int = -1):
        self.seq = seq
        self.batch = batch^
        self.items = items
        self.attempts = 0
        self.next_at = now
        self.first_at = now


struct ExporterSlot(Movable):
    """An exporter plus `sending_queue` / `retry_on_failure` handling."""

    var id: String
    var exp: ExporterVariant
    var queue_enabled: Bool
    var queue_size: Int
    var retry_enabled: Bool
    var initial_ms: Int
    var max_interval_ms: Int
    var max_elapsed_ms: Int
    var queue: List[QueueItem]
    var stat: Int
    var multiplier: Float64
    var randomization: Float64
    var rng: UInt64
    var pq: List[PersistentQueue]  # 0 or 1 element: sending_queue.storage
    var storage_id: String

    def __init__(
        out self, id: String, var exp: ExporterVariant, settings: Node, stat: Int
    ) raises:
        self.id = id
        self.exp = exp^
        self.stat = stat
        var sq = settings.get("sending_queue")
        self.queue_enabled = sq.bool_("enabled", True)
        self.queue_size = sq.int_("queue_size", 1000)
        var rt = settings.get("retry_on_failure")
        self.retry_enabled = rt.bool_("enabled", True)
        self.initial_ms = rt.dur_ms("initial_interval", 5000)
        self.max_interval_ms = rt.dur_ms("max_interval", 30000)
        self.max_elapsed_ms = rt.dur_ms("max_elapsed_time", 300000)
        self.multiplier = rt.float_("multiplier", 1.5)
        self.randomization = rt.float_("randomization_factor", 0.5)
        if (
            self.multiplier < 1.0
            or self.randomization < 0.0
            or self.randomization > 1.0
        ):
            raise Error(
                "exporter '"
                + id
                + "': retry_on_failure multiplier must be >= 1 and randomization_factor"
                " in [0,1]"
            )
        self.rng = 88172645463325252
        self.pq = List[PersistentQueue]()
        self.storage_id = sq.str_("storage")
        if self.queue_size <= 0:
            raise Error("exporter '" + id + "': sending_queue.queue_size must be > 0")
        self.queue = List[QueueItem]()

    def _backoff(mut self, attempts: Int) -> Int:
        """initial * multiplier^(n-1), capped at max_interval, with +-randomization."""
        var d = Float64(self.initial_ms)
        for _ in range(attempts - 1):
            d *= self.multiplier
            if d >= Float64(self.max_interval_ms):
                break
        if d > Float64(self.max_interval_ms):
            d = Float64(self.max_interval_ms)
        if self.randomization > 0.0:
            self.rng ^= self.rng << 13
            self.rng ^= self.rng >> 7
            self.rng ^= self.rng << 17
            var u = Float64(self.rng % 1000003) / 1000003.0
            d = d * (1.0 - self.randomization + 2.0 * self.randomization * u)
        var r = Int(d)
        return r if r > 0 else 1

    def attach_storage(
        mut self, dir: String, fsync: Bool, max_bytes: Int, now: Int
    ) raises:
        """Open the persistent queue and replay unacked batches (in order)."""
        var q = PersistentQueue(dir, self.id, fsync, max_bytes)
        var rec = q.recover()
        for i in range(len(rec)):
            var items = rec[i].batch.item_count()
            var b = Batch()
            swap(b, rec[i].batch)
            self.queue.append(QueueItem(b^, items, now, rec[i].seq))
        self.pq.append(q^)

    def _ack(mut self, seq: Int):
        if seq >= 0 and len(self.pq) > 0:
            self.pq[0].ack(seq)

    def offer(mut self, var batch: Batch, now: Int, mut metrics: SelfMetrics) -> Bool:
        """Hand a batch to the exporter (it takes ownership). False = refused
        (queue full)."""
        var items = batch.item_count()
        var nl = batch.log_count()
        var ns = batch.span_count()
        var nm = batch.point_count()
        if self.queue_enabled:
            if len(self.queue) >= self.queue_size:
                metrics.stats[self.stat].refused += items
                metrics.add_sig(self.stat, 1, nl, ns, nm)
                metrics.log.warn(
                    "Dropping data because the sending queue is full",
                    [kv_s("exporter", self.id), kv_i("dropped_items", items)],
                )
                return False
            var seq = -1
            if len(self.pq) > 0:
                seq = self.pq[0].append(batch)
                if seq < 0:  # disk limit or write error
                    metrics.stats[self.stat].refused += items
                    metrics.add_sig(self.stat, 1, nl, ns, nm)
                    return False
            self.queue.append(QueueItem(batch^, items, now, seq))
            metrics.stats[self.stat].accepted += items
            metrics.add_sig(self.stat, 0, nl, ns, nm)
            self.drain_queue(now, metrics, False)
            return True
        metrics.stats[self.stat].accepted += items
        metrics.add_sig(self.stat, 0, nl, ns, nm)
        var attempts = 0
        var start = now
        while True:
            try:
                exp_consume(self.exp, batch)
                metrics.stats[self.stat].sent += items
                metrics.add_sig(self.stat, 2, nl, ns, nm)
                return True
            except e:
                attempts += 1
                metrics.stats[self.stat].attempt_fail += 1
                metrics.log.error(
                    "Exporting failed",
                    [kv_s("exporter", self.id), kv_s("error", String(e))],
                )
                var wait = self._backoff(attempts)
                if (
                    not self.retry_enabled
                    or (mono_ms() - start) + wait > self.max_elapsed_ms
                ):
                    metrics.stats[self.stat].failed += items
                    metrics.add_sig(self.stat, 3, nl, ns, nm)
                    return True
                _ = external_call["usleep", Int32](UInt32(wait * 1000))

    def drain_queue(mut self, now: Int, mut metrics: SelfMetrics, force: Bool):
        """Try the head item(s) whose retry time has come. `force` ignores the
        retry time and gives up after one failed attempt (shutdown)."""
        while len(self.queue) > 0:
            if not force and self.queue[0].next_at > now:
                break
            var ok = True
            var err = String("")
            try:
                exp_consume(self.exp, self.queue[0].batch)
            except e:
                ok = False
                err = String(e)
            var items = self.queue[0].items
            var nl = self.queue[0].batch.log_count()
            var ns = self.queue[0].batch.span_count()
            var nm = self.queue[0].batch.point_count()
            if ok:
                metrics.stats[self.stat].sent += items
                metrics.add_sig(self.stat, 2, nl, ns, nm)
                self._ack(self.queue[0].seq)
                _ = self.queue.pop(0)
                continue
            if force and len(self.pq) > 0:
                break  # shutdown: the batch stays on disk for the next start
            self.queue[0].attempts += 1
            metrics.stats[self.stat].attempt_fail += 1
            metrics.log.error(
                "Exporting failed. Will retry the request after interval." if self.retry_enabled
                and not force else "Exporting failed. Dropping data.",
                [
                    kv_s("exporter", self.id),
                    kv_s("error", err),
                    kv_i("dropped_items", items),
                ],
            )
            var wait = self._backoff(self.queue[0].attempts)
            var elapsed = now - self.queue[0].first_at
            if force or not self.retry_enabled or elapsed + wait > self.max_elapsed_ms:
                metrics.stats[self.stat].failed += items
                metrics.add_sig(self.stat, 3, nl, ns, nm)
                self._ack(self.queue[0].seq)
                _ = self.queue.pop(0)
                continue
            self.queue[0].next_at = now + wait
            break
        metrics.stats[self.stat].queued = len(self.queue)

    def deadline(self) -> Int:
        if len(self.queue) == 0:
            return -1
        return self.queue[0].next_at


struct Pipeline(Movable):
    var id: String
    var signal: Int
    var receivers: List[Int]
    var processors: List[ProcessorVariant]
    var proc_stats: List[Int]
    var proc_types: List[String]
    var exporters: List[Int]

    def __init__(out self, id: String, signal: Int):
        self.id = id
        self.signal = signal
        self.proc_types = List[String]()
        self.receivers = List[Int]()
        self.processors = List[ProcessorVariant]()
        self.proc_stats = List[Int]()
        self.exporters = List[Int]()


def _take_signal(mut b: Batch, signal: Int) -> Batch:
    """Move the `signal` part of `b` out (BENCH-052: no deep copy)."""
    var out = Batch()
    if signal == Signal.LOGS:
        swap(out.logs, b.logs)
    elif signal == Signal.TRACES:
        swap(out.spans, b.spans)
    else:
        swap(out.metrics, b.metrics)
    return out^


def _only_signal(b: Batch, signal: Int) -> Batch:
    var out = Batch()
    if signal == Signal.LOGS:
        out.logs = b.logs.copy()
    elif signal == Signal.TRACES:
        out.spans = b.spans.copy()
    else:
        out.metrics = b.metrics.copy()
    return out^


struct Engine(Movable):
    var rx_stats: List[Int]
    var pipelines: List[Pipeline]
    var exporters: List[ExporterSlot]
    var metrics: SelfMetrics
    var budget: Buf  # SEC-100: server-wide in-flight decoded-bytes budget

    def __init__(out self):
        self.budget = Buf(BUDGET_BLOCK_BYTES)
        budget_init(self.budget.addr(), budget_limit_from_env())
        self.rx_stats = List[Int]()
        self.pipelines = List[Pipeline]()
        self.exporters = List[ExporterSlot]()
        self.metrics = SelfMetrics()

    def _fanout(mut self, pi: Int, var b: Batch, now: Int) raises:
        var accepted = 0
        var n = len(self.pipelines[pi].exporters)
        for k in range(n - 1):
            var ei = self.pipelines[pi].exporters[k]
            if self.exporters[ei].offer(b.copy(), now, self.metrics):
                accepted += 1
        if n > 0:
            var ei = self.pipelines[pi].exporters[n - 1]
            if self.exporters[ei].offer(b^, now, self.metrics):
                accepted += 1
        if accepted == 0 and n > 0:
            raise Error("all exporters refused the data (sending queues full)")

    def _run_from(
        mut self, pi: Int, stage: Int, var batches: List[Batch], now: Int
    ) raises:
        var cur = batches^
        var n = len(self.pipelines[pi].processors)
        for s in range(stage, n):
            var next = List[Batch]()
            for i in range(len(cur)):
                var items = cur[i].item_count()
                var st = self.pipelines[pi].proc_stats[s]
                var nl = cur[i].log_count()
                var ns = cur[i].span_count()
                var nm = cur[i].point_count()
                var before = len(next)
                try:
                    var owned = Batch()
                    swap(owned, cur[i])
                    proc_process(self.pipelines[pi].processors[s], owned^, now, next)
                    self.metrics.stats[st].accepted += items
                    self.metrics.add_sig(st, 0, nl, ns, nm)
                    if (
                        s < len(self.pipelines[pi].proc_types)
                        and self.pipelines[pi].proc_types[s] == "batch"
                    ):
                        for k in range(before, len(next)):
                            self.metrics.observe_batch(st, next[k].item_count(), False)
                except e:
                    self.metrics.stats[st].refused += items
                    self.metrics.add_sig(st, 1, nl, ns, nm)
                    raise e^
            cur = next^
        for i in range(len(cur)):
            if not cur[i].is_empty():
                var owned = Batch()
                swap(owned, cur[i])
                self._fanout(pi, owned^, now)

    def dispatch(
        mut self, rx: Int, var b: Batch, now: Int, transport: Int = 0
    ) -> Tuple[Bool, String]:
        """Run a received batch through every pipeline listing receiver `rx`
        (the batch is consumed; only a second matching pipeline pays a copy).
        Returns (accepted, message)."""
        var items = b.item_count()
        var nl = b.log_count()
        var ns = b.span_count()
        var nm = b.point_count()
        var st = self.rx_stats[rx]
        var ok = True
        var msg = String("")
        var targets = List[Int]()
        for pi in range(len(self.pipelines)):
            for k in range(len(self.pipelines[pi].receivers)):
                if self.pipelines[pi].receivers[k] == rx:
                    targets.append(pi)
                    break
        for t in range(len(targets)):
            var pi = targets[t]
            var sig = self.pipelines[pi].signal
            # the last pipeline of a signal may take the data; others copy
            var last = True
            for u in range(t + 1, len(targets)):
                if self.pipelines[targets[u]].signal == sig:
                    last = False
            var part: Batch
            if last:
                part = _take_signal(b, sig)
            else:
                part = _only_signal(b, sig)
            if part.is_empty():
                continue
            var l = List[Batch]()
            l.append(part^)
            try:
                self._run_from(pi, 0, l^, now)
            except e:
                ok = False
                msg = String(e)
        if ok:
            self.metrics.stats[st].accepted += items
            self.metrics.add_sig(st, 0, nl, ns, nm)
            self.metrics.add_tr(st, transport, False, nl, ns, nm)
        else:
            self.metrics.stats[st].refused += items
            self.metrics.add_sig(st, 1, nl, ns, nm)
            self.metrics.add_tr(st, transport, True, nl, ns, nm)
            self.metrics.log.warn(
                "Data refused by the pipeline",
                [
                    kv_s("receiver", self.metrics.stats[st].id),
                    kv_i("refused_items", items),
                    kv_s("reason", msg),
                ],
            )
        return (ok, msg)

    def next_deadline(self) -> Int:
        var best = -1
        for pi in range(len(self.pipelines)):
            for s in range(len(self.pipelines[pi].processors)):
                var d = proc_deadline(self.pipelines[pi].processors[s])
                if d >= 0 and (best < 0 or d < best):
                    best = d
        for i in range(len(self.exporters)):
            var d = self.exporters[i].deadline()
            if d >= 0 and (best < 0 or d < best):
                best = d
        return best

    def tick(mut self, now: Int):
        for pi in range(len(self.pipelines)):
            for s in range(len(self.pipelines[pi].processors)):
                var out = List[Batch]()
                proc_tick(self.pipelines[pi].processors[s], now, out)
                if (
                    len(out) > 0
                    and s < len(self.pipelines[pi].proc_types)
                    and self.pipelines[pi].proc_types[s] == "batch"
                ):
                    for k in range(len(out)):
                        self.metrics.observe_batch(
                            self.pipelines[pi].proc_stats[s], out[k].item_count(), True
                        )
                if len(out) > 0:
                    try:
                        self._run_from(pi, s + 1, out^, now)
                    except:
                        pass  # no receiver to push back to; counted by the stage
        for i in range(len(self.exporters)):
            self.exporters[i].drain_queue(now, self.metrics, False)

    def drain_all(mut self, now: Int):
        """Flush processors in pipeline order into their exporters, then drain
        exporter queues (one last attempt) and shut the exporters down."""
        for pi in range(len(self.pipelines)):
            for s in range(len(self.pipelines[pi].processors)):
                var out = List[Batch]()
                proc_drain(self.pipelines[pi].processors[s], out)
                if len(out) > 0:
                    try:
                        self._run_from(pi, s + 1, out^, now)
                    except:
                        pass
        for i in range(len(self.exporters)):
            self.exporters[i].drain_queue(now, self.metrics, True)
            if len(self.exporters[i].pq) > 0:
                self.exporters[i].pq[0].close()
            try:
                exp_shutdown(self.exporters[i].exp)
            except:
                pass
