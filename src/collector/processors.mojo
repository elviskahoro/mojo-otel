"""Processors (COL-040..COL-059): batch, memory_limiter, resource, attributes,
filter, transform.

Every processor implements the `Processor` contract:

    process(batch, now_ms, out)  consume a batch, push zero or more batches to `out`
                                 (raise to refuse the data: backpressure)
    tick(now_ms, out)            time-driven flush (batch timeout)
    next_deadline_ms()           monotonic ms of the next tick, -1 if none
    drain(out)                   flush everything buffered (shutdown)

`ProcessorVariant` is the tagged union the registry builds from the config.
"""

from std.ffi import external_call
from std.sys import CompilationTarget
from std.utils import Variant

from mojo_otel.mem import Buf
from mojo_otel.collector.batch import Batch
from mojo_otel.collector.config import ComponentDef
from mojo_otel.collector.ottl import (
    Ctx,
    ErrorMode,
    OttlBlock,
    OttlEnv,
    _to_string,
    run_block,
)
from mojo_otel.collector.regex import Regex
from mojo_otel.collector.resdetect import ResourceDetectionProcessor
from mojo_otel.collector.sha256 import sha256_hex
from mojo_otel.collector.util import find_at, lower, sub
from mojo_otel.collector.yaml import Node, parse_float, scalar_int
from mojo_otel.sdk.metrics import (
    ExpHistogramDataPoint,
    HistogramDataPoint,
    Metric,
    MetricGroup,
    NumberDataPoint,
    SummaryDataPoint,
)
from mojo_otel.sdk.trace import Span, SpanEvent, SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope


trait Processor(Movable):
    def process(mut self, var batch: Batch, now_ms: Int, mut out: List[Batch]) raises:
        ...

    def tick(mut self, now_ms: Int, mut out: List[Batch]):
        ...

    def next_deadline_ms(self) -> Int:
        ...

    def drain(mut self, mut out: List[Batch]):
        ...


def node_to_any(n: Node) raises -> AnyValue:
    """YAML scalar -> typed AnyValue (unquoted ints/floats/bools are typed)."""
    if n.kind == Node.SCALAR:
        if n.quoted:
            return AnyValue(n.text)
        if n.text == "true":
            return AnyValue(True)
        if n.text == "false":
            return AnyValue(False)
        var b = n.text.as_bytes()
        if len(b) > 0 and (
            (b[0] >= 48 and b[0] <= 57) or ((b[0] == 45 or b[0] == 43) and len(b) > 1)
        ):
            var is_int = True
            for i in range(len(b)):
                if not (b[i] >= 48 and b[i] <= 57) and not (
                    i == 0 and (b[i] == 45 or b[i] == 43)
                ):
                    is_int = False
            if is_int:
                return AnyValue(scalar_int(n, "value"))
            var f = parse_float(n.text)
            if f:
                return AnyValue(f.value())
        return AnyValue(n.text)
    if n.kind == Node.SEQ:
        var a = AnyValue.array()
        for i in range(n.size()):
            a.append(node_to_any(n.at(i)))
        return a^
    if n.kind == Node.MAP:
        var m = AnyValue.map()
        for i in range(len(n.keys)):
            m.put(n.keys[i], node_to_any(n.at(i)))
        return m^
    return AnyValue.empty()


def _kv_index(l: List[KeyValue], key: String) -> Int:
    for i in range(len(l)):
        if l[i].key == key:
            return i
    return -1


# ---------------------------------------------------------------------------
# batch


def _split_logs(b: Batch, max_items: Int) -> List[Batch]:
    var out = List[Batch]()
    var cur = Batch()
    var n = 0
    for g in range(len(b.logs)):
        var gi = -1
        for r in range(len(b.logs[g].records)):
            if n >= max_items:
                out.append(cur^)
                cur = Batch()
                n = 0
                gi = -1
            if gi < 0:
                cur.logs.append(LogGroup(b.logs[g].resource, b.logs[g].scope))
                gi = len(cur.logs) - 1
            cur.logs[gi].records.append(b.logs[g].records[r].copy())
            n += 1
    out.append(cur^)
    return out^


def _split_spans(b: Batch, max_items: Int) -> List[Batch]:
    var out = List[Batch]()
    var cur = Batch()
    var n = 0
    for g in range(len(b.spans)):
        var gi = -1
        for r in range(len(b.spans[g].spans)):
            if n >= max_items:
                out.append(cur^)
                cur = Batch()
                n = 0
                gi = -1
            if gi < 0:
                cur.spans.append(SpanGroup(b.spans[g].resource, b.spans[g].scope))
                gi = len(cur.spans) - 1
            cur.spans[gi].spans.append(b.spans[g].spans[r].copy())
            n += 1
    out.append(cur^)
    return out^


def _metric_points(m: Metric) -> Int:
    return (
        len(m.number_points)
        + len(m.histogram_points)
        + len(m.exp_histogram_points)
        + len(m.summary_points)
    )


def _split_metrics(b: Batch, max_items: Int) -> List[Batch]:
    """Splits between metrics (a metric is never cut), by data-point count."""
    var out = List[Batch]()
    var cur = Batch()
    var n = 0
    for g in range(len(b.metrics)):
        var gi = -1
        for r in range(len(b.metrics[g].metrics)):
            var pts = _metric_points(b.metrics[g].metrics[r])
            if n > 0 and n + pts > max_items:
                out.append(cur^)
                cur = Batch()
                n = 0
                gi = -1
            if gi < 0:
                cur.metrics.append(
                    MetricGroup(b.metrics[g].resource, b.metrics[g].scope)
                )
                gi = len(cur.metrics) - 1
            cur.metrics[gi].metrics.append(b.metrics[g].metrics[r].copy())
            n += pts
    out.append(cur^)
    return out^


def split_batch(b: Batch, max_items: Int) -> List[Batch]:
    """Split into batches of at most `max_items` items per signal (metric
    granularity for metrics)."""
    var out = List[Batch]()
    if max_items <= 0:
        out.append(b.copy())
        return out^
    if len(b.logs) > 0:
        var parts = _split_logs(b, max_items)
        for p in range(len(parts)):
            out.append(parts[p].copy())
    if len(b.spans) > 0:
        var parts = _split_spans(b, max_items)
        for p in range(len(parts)):
            out.append(parts[p].copy())
    if len(b.metrics) > 0:
        var parts = _split_metrics(b, max_items)
        for p in range(len(parts)):
            out.append(parts[p].copy())
    return out^


struct BatchProcessor(Processor):
    """`batch`: accumulate until `send_batch_size` items or `timeout`;
    `send_batch_max_size` > 0 caps the size of what is emitted."""

    var send_batch_size: Int
    var send_batch_max_size: Int
    var timeout_ms: Int
    var buf: Batch
    var count: Int
    var deadline: Int

    def __init__(
        out self,
        send_batch_size: Int = 8192,
        send_batch_max_size: Int = 0,
        timeout_ms: Int = 200,
    ):
        self.send_batch_size = send_batch_size
        self.send_batch_max_size = send_batch_max_size
        self.timeout_ms = timeout_ms
        self.buf = Batch()
        self.count = 0
        self.deadline = -1

    @staticmethod
    def from_config(n: Node) raises -> BatchProcessor:
        var size = n.int_("send_batch_size", 8192)
        var mx = n.int_("send_batch_max_size", 0)
        var to = n.dur_ms("timeout", 200)
        if size < 0 or mx < 0:
            raise Error(
                "batch: send_batch_size and send_batch_max_size must not be negative"
            )
        if mx > 0 and mx < size:
            raise Error("batch: send_batch_max_size must be >= send_batch_size")
        return BatchProcessor(size, mx, to)

    def _emit(mut self, mut out: List[Batch]):
        if self.buf.item_count() == 0 and len(self.buf.metrics) == 0:
            self.buf.clear()
            self.count = 0
            self.deadline = -1
            return
        var b = Batch()
        swap(b, self.buf)
        self.count = 0
        self.deadline = -1
        if self.send_batch_max_size > 0:
            var parts = split_batch(b, self.send_batch_max_size)
            for p in range(len(parts)):
                out.append(parts[p].copy())
        else:
            out.append(b^)

    def process(mut self, var batch: Batch, now_ms: Int, mut out: List[Batch]) raises:
        var n = batch.item_count()
        self.buf.absorb(batch^)
        self.count += n
        if self.deadline < 0 and self.timeout_ms > 0:
            self.deadline = now_ms + self.timeout_ms
        if self.count >= self.send_batch_size or self.timeout_ms <= 0:
            self._emit(out)

    def tick(mut self, now_ms: Int, mut out: List[Batch]):
        if self.deadline >= 0 and now_ms >= self.deadline:
            self._emit(out)

    def next_deadline_ms(self) -> Int:
        return self.deadline

    def drain(mut self, mut out: List[Batch]):
        self._emit(out)


# ---------------------------------------------------------------------------
# memory_limiter


def read_rss_bytes() -> Int:
    """Resident set size from /proc/self/statm (0 if unavailable)."""
    comptime if CompilationTarget.is_macos():
        # proc_pidinfo(pid, PROC_PIDTASKINFO=4): pti_virtual_size @0, pti_resident_size @8
        var ti = Buf(96)
        var pid = external_call["getpid", Int32]()
        if (
            Int(
                external_call["proc_pidinfo", Int32](
                    pid, Int32(4), UInt64(0), ti.addr(), Int32(96)
                )
            )
            <= 0
        ):
            return 0
        return ti.get_int(8)
    try:
        with open("/proc/self/statm", "r") as f:
            var t = f.read()
            var parts = t.split(" ")
            if len(parts) < 2:
                return 0
            var pages = Int(atol(String(parts[1])))
            var ps = Int(external_call["getpagesize", Int32]())
            return pages * ps
    except:
        return 0


def read_total_memory_bytes() -> Int:
    comptime if CompilationTarget.is_macos():
        var v = Buf(8)
        var ln = Buf(8)
        ln.set_int(0, 8)
        var name = String("hw.memsize")
        var rc = Int(
            external_call["sysctlbyname", Int32](
                Int(name.as_c_string_span().ptr()), v.addr(), ln.addr(), Int(0), Int(0)
            )
        )
        _ = ln.get(0)  # keepalive: C writes through these pointers
        _ = name.byte_length()
        if rc != 0:
            return 0
        return v.get_int(0)
    try:
        with open("/proc/meminfo", "r") as f:
            var t = f.read()
            var i = find_at(t, "MemTotal:")
            if i < 0:
                return 0
            var j = i + 9
            var b = t.as_bytes()
            while j < len(b) and b[j] == 32:
                j += 1
            var k = j
            while k < len(b) and b[k] >= 48 and b[k] <= 57:
                k += 1
            return Int(atol(sub(t, j, k))) * 1024
    except:
        return 0


struct MemoryLimiter(Processor):
    """`memory_limiter`: refuse data while RSS is at or over the soft limit
    (limit - spike limit). RSS is re-read at most every `check_interval`."""

    var soft_bytes: Int
    var hard_bytes: Int
    var check_interval_ms: Int
    var last_check: Int
    var over: Bool
    var forced_usage: Int  # tests: >= 0 replaces the RSS reading
    var refused_batches: Int

    def __init__(
        out self, limit_mib: Int, spike_limit_mib: Int, check_interval_ms: Int = 1000
    ):
        self.hard_bytes = limit_mib * 1048576
        self.soft_bytes = (limit_mib - spike_limit_mib) * 1048576
        self.check_interval_ms = check_interval_ms
        self.last_check = -1
        self.over = False
        self.forced_usage = -1
        self.refused_batches = 0

    @staticmethod
    def from_config(n: Node) raises -> MemoryLimiter:
        var interval = n.dur_ms("check_interval", 1000)
        if interval <= 0:
            raise Error("memory_limiter: check_interval must be > 0")
        var limit = n.int_("limit_mib", 0)
        var spike = n.int_("spike_limit_mib", 0)
        var pct = n.int_("limit_percentage", 0)
        var spct = n.int_("spike_limit_percentage", 0)
        if limit <= 0 and pct <= 0:
            raise Error(
                "memory_limiter: one of limit_mib or limit_percentage must be set"
            )
        if limit <= 0:
            var total = read_total_memory_bytes()
            if total <= 0:
                raise Error(
                    "memory_limiter: cannot read total memory for limit_percentage"
                )
            limit = (total // 1048576) * pct // 100
            spike = (total // 1048576) * spct // 100 if spct > 0 else limit // 5
        elif spike <= 0:
            spike = limit // 5  # real default: 20% of the limit
        if spike >= limit:
            raise Error("memory_limiter: spike limit must be smaller than the limit")
        return MemoryLimiter(limit, spike, interval)

    def process(mut self, var batch: Batch, now_ms: Int, mut out: List[Batch]) raises:
        if (
            self.last_check < 0
            or now_ms - self.last_check >= self.check_interval_ms
            or self.forced_usage >= 0
        ):
            self.last_check = now_ms
            var usage = (
                self.forced_usage if self.forced_usage >= 0 else read_rss_bytes()
            )
            self.over = usage >= self.soft_bytes
        if self.over:
            self.refused_batches += 1
            raise Error("data refused due to high memory usage")
        out.append(batch^)

    def tick(mut self, now_ms: Int, mut out: List[Batch]):
        pass

    def next_deadline_ms(self) -> Int:
        return -1

    def drain(mut self, mut out: List[Batch]):
        pass


# ---------------------------------------------------------------------------
# resource / attributes


struct AttrAction:
    comptime INSERT = 0
    comptime UPDATE = 1
    comptime UPSERT = 2
    comptime DELETE = 3
    comptime HASH = 4


struct AttrOp(Copyable, Movable):
    var key: String
    var action: Int
    var value: AnyValue
    var has_value: Bool
    var from_attribute: String

    def __init__(out self, key: String, action: Int):
        self.key = key
        self.action = action
        self.value = AnyValue(0)
        self.has_value = False
        self.from_attribute = ""


def parse_attr_ops(n: Node, who: String) raises -> List[AttrOp]:
    var ops = List[AttrOp]()
    var list_node = n.get("actions")
    if list_node.is_null():
        list_node = n.get("attributes")
    if list_node.is_null():
        raise Error(who + ": 'actions' (a list of key/action entries) is required")
    if not list_node.is_seq():
        raise Error(who + ": 'actions' must be a list")
    for i in range(list_node.size()):
        var e = list_node.at(i)
        if not e.is_map():
            raise Error(who + ": each action must be a map")
        var key = e.str_("key")
        if key == "":
            raise Error(who + ": action " + String(i) + " has no 'key'")
        var a = e.str_("action")
        var act = -1
        if a == "insert":
            act = AttrAction.INSERT
        elif a == "update":
            act = AttrAction.UPDATE
        elif a == "upsert":
            act = AttrAction.UPSERT
        elif a == "delete":
            act = AttrAction.DELETE
        elif a == "hash":
            act = AttrAction.HASH
        else:
            raise Error(
                who
                + ": unknown action '"
                + a
                + "' for key '"
                + key
                + "' (insert, update, upsert, delete, hash)"
            )
        var op = AttrOp(key, act)
        op.from_attribute = e.str_("from_attribute")
        if e.has("value"):
            op.value = node_to_any(e.get("value"))
            op.has_value = True
        if (
            (
                act == AttrAction.INSERT
                or act == AttrAction.UPDATE
                or act == AttrAction.UPSERT
            )
            and not op.has_value
            and op.from_attribute == ""
        ):
            raise Error(
                who
                + ": action '"
                + a
                + "' on '"
                + key
                + "' needs 'value' or 'from_attribute'"
            )
        ops.append(op^)
    return ops^


def apply_attr_ops(ops: List[AttrOp], mut attrs: List[KeyValue]):
    for o in range(len(ops)):
        ref op = ops[o]
        var idx = _kv_index(attrs, op.key)
        if op.action == AttrAction.DELETE:
            if idx >= 0:
                var out = List[KeyValue]()
                for i in range(len(attrs)):
                    if i != idx:
                        out.append(attrs[i].copy())
                attrs = out^
            continue
        if op.action == AttrAction.HASH:
            if idx >= 0:
                attrs[idx] = KeyValue(
                    op.key, AnyValue(sha256_hex(_to_string(attrs[idx].value)))
                )
            continue
        var v = op.value.copy()
        if op.from_attribute != "":
            var fi = _kv_index(attrs, op.from_attribute)
            if fi < 0:
                continue
            v = attrs[fi].value.copy()
        if op.action == AttrAction.INSERT:
            if idx < 0:
                attrs.append(KeyValue(op.key, v))
        elif op.action == AttrAction.UPDATE:
            if idx >= 0:
                attrs[idx] = KeyValue(op.key, v)
        else:
            if idx >= 0:
                attrs[idx] = KeyValue(op.key, v)
            else:
                attrs.append(KeyValue(op.key, v))


struct ResourceProcessor(Processor):
    """`resource`: attribute actions on resource attributes."""

    var ops: List[AttrOp]

    def __init__(out self, var ops: List[AttrOp]):
        self.ops = ops^

    @staticmethod
    def from_config(n: Node) raises -> ResourceProcessor:
        return ResourceProcessor(parse_attr_ops(n, "resource"))

    def process(mut self, var batch: Batch, now_ms: Int, mut out: List[Batch]) raises:
        for g in range(len(batch.logs)):
            apply_attr_ops(self.ops, batch.logs[g].resource.attributes)
        for g in range(len(batch.spans)):
            apply_attr_ops(self.ops, batch.spans[g].resource.attributes)
        for g in range(len(batch.metrics)):
            apply_attr_ops(self.ops, batch.metrics[g].resource.attributes)
        out.append(batch^)

    def tick(mut self, now_ms: Int, mut out: List[Batch]):
        pass

    def next_deadline_ms(self) -> Int:
        return -1

    def drain(mut self, mut out: List[Batch]):
        pass


struct AttributesProcessor(Processor):
    """`attributes`: attribute actions on log record, span and metric data
    point attributes."""

    var ops: List[AttrOp]

    def __init__(out self, var ops: List[AttrOp]):
        self.ops = ops^

    @staticmethod
    def from_config(n: Node) raises -> AttributesProcessor:
        return AttributesProcessor(parse_attr_ops(n, "attributes"))

    def process(mut self, var batch: Batch, now_ms: Int, mut out: List[Batch]) raises:
        for g in range(len(batch.logs)):
            for r in range(len(batch.logs[g].records)):
                apply_attr_ops(self.ops, batch.logs[g].records[r].attributes)
        for g in range(len(batch.spans)):
            for r in range(len(batch.spans[g].spans)):
                apply_attr_ops(self.ops, batch.spans[g].spans[r].attributes)
        for g in range(len(batch.metrics)):
            for m in range(len(batch.metrics[g].metrics)):
                for p in range(len(batch.metrics[g].metrics[m].number_points)):
                    apply_attr_ops(
                        self.ops,
                        batch.metrics[g].metrics[m].number_points[p].attributes,
                    )
                for p in range(len(batch.metrics[g].metrics[m].histogram_points)):
                    apply_attr_ops(
                        self.ops,
                        batch.metrics[g].metrics[m].histogram_points[p].attributes,
                    )
                for p in range(len(batch.metrics[g].metrics[m].exp_histogram_points)):
                    apply_attr_ops(
                        self.ops,
                        batch.metrics[g].metrics[m].exp_histogram_points[p].attributes,
                    )
                for p in range(len(batch.metrics[g].metrics[m].summary_points)):
                    apply_attr_ops(
                        self.ops,
                        batch.metrics[g].metrics[m].summary_points[p].attributes,
                    )
        out.append(batch^)

    def tick(mut self, now_ms: Int, mut out: List[Batch]):
        pass

    def next_deadline_ms(self) -> Int:
        return -1

    def drain(mut self, mut out: List[Batch]):
        pass


# ---------------------------------------------------------------------------
# transform


def _load_dp_number(mut env: OttlEnv, p: NumberDataPoint):
    env.dp_attrs = p.attributes.copy()
    env.dp_is_int = p.is_int
    env.dp_int = p.int_value
    env.dp_double = p.double_value
    env.dp_time = p.time_unix_nano
    env.dp_start = p.start_time_unix_nano
    env.dp_flags = p.flags


def _store_dp_number(env: OttlEnv, mut p: NumberDataPoint):
    p.attributes = env.dp_attrs.copy()
    p.is_int = env.dp_is_int
    p.int_value = env.dp_int
    p.double_value = env.dp_double
    p.time_unix_nano = env.dp_time
    p.start_time_unix_nano = env.dp_start
    p.flags = env.dp_flags


def _join_names(l: List[String]) -> String:
    var s = String("")
    for i in range(len(l)):
        s += (", " if i > 0 else "") + l[i]
    return s^


def _run_rs(mut blk: OttlBlock, mut resource: Resource, mut scope: Scope) raises:
    """Run a `resource` / `scope` context block on one (resource, scope) group."""
    var env = OttlEnv(blk.ctx)
    env.resource = resource.copy()
    env.scope = scope.copy()
    env.reset_cache()
    _ = run_block(blk, env)
    resource = env.resource.copy()
    scope = env.scope.copy()


struct TransformProcessor(Processor):
    """`transform`: OTTL statement blocks for logs, traces and metrics."""

    var log_blocks: List[OttlBlock]
    var span_blocks: List[OttlBlock]
    var metric_blocks: List[OttlBlock]

    def __init__(out self):
        self.log_blocks = List[OttlBlock]()
        self.span_blocks = List[OttlBlock]()
        self.metric_blocks = List[OttlBlock]()

    @staticmethod
    def _blocks(
        n: Node, key: String, allowed: List[String], default_mode: Int
    ) raises -> List[OttlBlock]:
        var out = List[OttlBlock]()
        var errs = String("")
        var l = n.get(key)
        if l.is_null():
            return out^
        if not l.is_seq():
            raise Error("transform: '" + key + "' must be a list")
        for i in range(l.size()):
            var item = l.at(i)
            var blk: OttlBlock
            if item.is_scalar():
                # legacy flat statement: context from the key
                var cname = allowed[0]
                blk = OttlBlock(Ctx.parse(cname), default_mode)
                try:
                    blk.add_statement(item.text)
                except e:
                    errs += "\n" + "transform: " + String(e)
                out.append(blk^)
                continue
            if not item.is_map():
                raise Error(
                    "transform: entries of '"
                    + key
                    + "' must be maps (context, statements)"
                )
            var cname = item.str_("context", allowed[0])
            var ok = False
            for a in range(len(allowed)):
                if allowed[a] == cname:
                    ok = True
            if not ok:
                raise Error(
                    "transform: context '"
                    + cname
                    + "' is not supported in '"
                    + key
                    + "' (supported: "
                    + _join_names(allowed)
                    + ")"
                )
            var mode = default_mode
            if item.has("error_mode"):
                mode = ErrorMode.parse(item.str_("error_mode"))
            blk = OttlBlock(Ctx.parse(cname), mode)
            var conds = item.get("conditions")
            if conds.is_seq():
                for c in range(conds.size()):
                    try:
                        blk.add_condition(conds.at(c).text)
                    except e:
                        errs += "\n" + "transform: " + String(e)
            var sts = item.get("statements")
            if not sts.is_seq() or sts.size() == 0:
                raise Error(
                    "transform: '"
                    + key
                    + "' entry "
                    + String(i)
                    + " needs a non-empty 'statements' list"
                )
            for s in range(sts.size()):
                try:
                    blk.add_statement(sts.at(s).text)
                except e:
                    errs += "\n" + "transform: " + String(e)
            out.append(blk^)
        if errs.byte_length() > 0:
            raise Error(sub(errs, 1, errs.byte_length()))
        return out^

    @staticmethod
    def from_config(n: Node) raises -> TransformProcessor:
        var t = TransformProcessor()
        var mode = ErrorMode.parse(n.str_("error_mode", "propagate"))
        var logs = List[String]()
        logs.append("log")
        logs.append("resource")
        logs.append("scope")
        var spans = List[String]()
        spans.append("span")
        spans.append("spanevent")
        spans.append("resource")
        spans.append("scope")
        var mets = List[String]()
        mets.append("metric")
        mets.append("datapoint")
        mets.append("resource")
        mets.append("scope")
        t.log_blocks = Self._blocks(n, "log_statements", logs, mode)
        t.span_blocks = Self._blocks(n, "trace_statements", spans, mode)
        t.metric_blocks = Self._blocks(n, "metric_statements", mets, mode)
        return t^

    def errors_ignored(self) -> Int:
        var n = 0
        for i in range(len(self.log_blocks)):
            n += self.log_blocks[i].errors_ignored
        for i in range(len(self.span_blocks)):
            n += self.span_blocks[i].errors_ignored
        for i in range(len(self.metric_blocks)):
            n += self.metric_blocks[i].errors_ignored
        return n

    def process(mut self, var batch: Batch, now_ms: Int, mut out: List[Batch]) raises:
        for b in range(len(self.log_blocks)):
            if (
                self.log_blocks[b].ctx == Ctx.RESOURCE
                or self.log_blocks[b].ctx == Ctx.SCOPE
            ):
                for g in range(len(batch.logs)):
                    _run_rs(
                        self.log_blocks[b], batch.logs[g].resource, batch.logs[g].scope
                    )
                continue
            var env = OttlEnv(Ctx.LOG)
            for g in range(len(batch.logs)):
                env.resource = batch.logs[g].resource.copy()
                env.scope = batch.logs[g].scope.copy()
                for r in range(len(batch.logs[g].records)):
                    env.log = batch.logs[g].records[r].copy()
                    env.reset_cache()
                    _ = run_block(self.log_blocks[b], env)
                    batch.logs[g].records[r] = env.log.copy()
                batch.logs[g].resource = env.resource.copy()
                batch.logs[g].scope = env.scope.copy()
        for b in range(len(self.span_blocks)):
            if (
                self.span_blocks[b].ctx == Ctx.RESOURCE
                or self.span_blocks[b].ctx == Ctx.SCOPE
            ):
                for g in range(len(batch.spans)):
                    _run_rs(
                        self.span_blocks[b],
                        batch.spans[g].resource,
                        batch.spans[g].scope,
                    )
                continue
            var sctx = self.span_blocks[b].ctx
            var env = OttlEnv(sctx)
            for g in range(len(batch.spans)):
                env.resource = batch.spans[g].resource.copy()
                env.scope = batch.spans[g].scope.copy()
                for r in range(len(batch.spans[g].spans)):
                    env.span = batch.spans[g].spans[r].copy()
                    if sctx == Ctx.SPANEVENT:
                        for ei in range(len(env.span.events)):
                            env.ev = env.span.events[ei].copy()
                            env.ev_idx = ei
                            env.reset_cache()
                            _ = run_block(self.span_blocks[b], env)
                            env.span.events[ei] = env.ev.copy()
                        batch.spans[g].spans[r] = env.span.copy()
                        continue
                    env.reset_cache()
                    _ = run_block(self.span_blocks[b], env)
                    batch.spans[g].spans[r] = env.span.copy()
                batch.spans[g].resource = env.resource.copy()
                batch.spans[g].scope = env.scope.copy()
        for b in range(len(self.metric_blocks)):
            var ctx = self.metric_blocks[b].ctx
            if ctx == Ctx.RESOURCE or ctx == Ctx.SCOPE:
                for g in range(len(batch.metrics)):
                    _run_rs(
                        self.metric_blocks[b],
                        batch.metrics[g].resource,
                        batch.metrics[g].scope,
                    )
                continue
            var env = OttlEnv(ctx)
            for g in range(len(batch.metrics)):
                env.resource = batch.metrics[g].resource.copy()
                env.scope = batch.metrics[g].scope.copy()
                var m = -1
                while True:
                    # metrics appended by the editors (copy_metric, extract_*) are visited too, as in
                    # the real processor
                    m += 1
                    if m >= len(batch.metrics[g].metrics):
                        break
                    env.metric = batch.metrics[g].metrics[m].copy()
                    if ctx == Ctx.METRIC:
                        env.reset_cache()
                        env.extra_metrics = List[Metric]()
                        _ = run_block(self.metric_blocks[b], env)
                        batch.metrics[g].metrics[m] = env.metric.copy()
                        for xm in range(len(env.extra_metrics)):
                            batch.metrics[g].metrics.append(
                                env.extra_metrics[xm].copy()
                            )
                        continue
                    # datapoint context
                    env.extra_metrics = List[Metric]()
                    for p in range(len(env.metric.number_points)):
                        var src0 = env.metric.number_points[p].copy()
                        env.dp_kind = 0
                        env.dp_nex = len(src0.exemplars)
                        _load_dp_number(env, src0)
                        env.reset_cache()
                        _ = run_block(self.metric_blocks[b], env)
                        var pt = env.metric.number_points[p].copy()
                        _store_dp_number(env, pt)
                        env.metric.number_points[p] = pt^
                    for p in range(len(env.metric.histogram_points)):
                        ref src = env.metric.histogram_points[p]
                        env.dp_kind = 1
                        env.cur_hist = src.copy()
                        env.dp_nex = len(src.exemplars)
                        env.dp_attrs = src.attributes.copy()
                        env.dp_time = src.time_unix_nano
                        env.dp_start = src.start_time_unix_nano
                        env.dp_count = src.count
                        env.dp_sum = src.sum
                        env.dp_flags = src.flags
                        env.reset_cache()
                        _ = run_block(self.metric_blocks[b], env)
                        var pt = env.metric.histogram_points[p].copy()
                        pt.attributes = env.dp_attrs.copy()
                        pt.time_unix_nano = env.dp_time
                        pt.start_time_unix_nano = env.dp_start
                        pt.count = env.dp_count
                        pt.sum = env.dp_sum
                        pt.flags = env.dp_flags
                        pt.bucket_counts = env.cur_hist.bucket_counts.copy()
                        pt.explicit_bounds = env.cur_hist.explicit_bounds.copy()
                        env.metric.histogram_points[p] = pt^
                    for p in range(len(env.metric.exp_histogram_points)):
                        ref src = env.metric.exp_histogram_points[p]
                        env.dp_kind = 2
                        env.cur_exp = src.copy()
                        env.dp_nex = len(src.exemplars)
                        env.dp_attrs = src.attributes.copy()
                        env.dp_time = src.time_unix_nano
                        env.dp_start = src.start_time_unix_nano
                        env.dp_count = src.count
                        env.dp_sum = src.sum
                        env.dp_flags = src.flags
                        env.reset_cache()
                        _ = run_block(self.metric_blocks[b], env)
                        var pt = env.metric.exp_histogram_points[p].copy()
                        pt.attributes = env.dp_attrs.copy()
                        pt.time_unix_nano = env.dp_time
                        pt.start_time_unix_nano = env.dp_start
                        pt.count = env.dp_count
                        pt.sum = env.dp_sum
                        pt.flags = env.dp_flags
                        pt.scale = env.cur_exp.scale
                        pt.zero_count = env.cur_exp.zero_count
                        pt.positive = env.cur_exp.positive.copy()
                        pt.negative = env.cur_exp.negative.copy()
                        env.metric.exp_histogram_points[p] = pt^
                    for p in range(len(env.metric.summary_points)):
                        ref src = env.metric.summary_points[p]
                        env.dp_kind = 3
                        env.dp_nq = len(src.quantiles)
                        env.dp_attrs = src.attributes.copy()
                        env.dp_time = src.time_unix_nano
                        env.dp_start = src.start_time_unix_nano
                        env.dp_count = src.count
                        env.dp_sum = src.sum
                        env.dp_flags = src.flags
                        env.reset_cache()
                        _ = run_block(self.metric_blocks[b], env)
                        var pt = env.metric.summary_points[p].copy()
                        pt.attributes = env.dp_attrs.copy()
                        pt.time_unix_nano = env.dp_time
                        pt.start_time_unix_nano = env.dp_start
                        pt.count = env.dp_count
                        pt.sum = env.dp_sum
                        pt.flags = env.dp_flags
                        env.metric.summary_points[p] = pt^
                    batch.metrics[g].metrics[m] = env.metric.copy()
                    for xm in range(len(env.extra_metrics)):
                        batch.metrics[g].metrics.append(env.extra_metrics[xm].copy())
                batch.metrics[g].resource = env.resource.copy()
                batch.metrics[g].scope = env.scope.copy()
        out.append(batch^)

    def tick(mut self, now_ms: Int, mut out: List[Batch]):
        pass

    def next_deadline_ms(self) -> Int:
        return -1

    def drain(mut self, mut out: List[Batch]):
        pass


# ---------------------------------------------------------------------------
# filter


struct AttrMatch(Copyable, Movable):
    var key: String
    var value: String

    def __init__(out self, key: String, value: String):
        self.key = key
        self.value = value


struct MatchSpec(Copyable, Movable):
    """Old-style include/exclude criteria: every given criterion must match;
    within a list any entry may match."""

    var present: Bool
    var regexp: Bool
    var texts: List[String]  # severity_texts
    var bodies: List[String]
    var names: List[String]  # span_names / metric_names
    var services: List[String]
    var attrs: List[AttrMatch]
    var res_attrs: List[AttrMatch]
    var sev_min: Int
    var sev_undefined: Bool

    def __init__(out self):
        self.present = False
        self.regexp = False
        self.texts = List[String]()
        self.bodies = List[String]()
        self.names = List[String]()
        self.services = List[String]()
        self.attrs = List[AttrMatch]()
        self.res_attrs = List[AttrMatch]()
        self.sev_min = -1
        self.sev_undefined = False


def _attr_matches(
    l: List[AttrMatch], attrs: List[KeyValue], regexp: Bool
) raises -> Bool:
    for i in range(len(l)):
        var idx = _kv_index(attrs, l[i].key)
        if idx < 0:
            return False
        var have = _to_string(attrs[idx].value)
        if regexp:
            var rx = Regex(l[i].value)
            if not rx.search(have):
                return False
        elif have != l[i].value:
            return False
    return True


def _text_matches(l: List[String], s: String, regexp: Bool) raises -> Bool:
    if len(l) == 0:
        return True
    for i in range(len(l)):
        if regexp:
            var rx = Regex(l[i])
            if rx.search(s):
                return True
        elif l[i] == s:
            return True
    return False


def _parse_match(n: Node, keys_text: String, keys_names: String) raises -> MatchSpec:
    var m = MatchSpec()
    if n.is_null():
        return m^
    if not n.is_map():
        raise Error("filter: include/exclude must be a map")
    m.present = True
    var mt = n.str_("match_type", "strict")
    if mt != "strict" and mt != "regexp":
        raise Error("filter: match_type must be strict or regexp, got '" + mt + "'")
    m.regexp = mt == "regexp"
    m.texts = n.str_list("severity_texts")
    m.bodies = n.str_list("bodies")
    m.names = n.str_list(keys_names)
    m.services = n.str_list("services")
    for pair in range(2):
        var key = "record_attributes" if pair == 0 else "resource_attributes"
        if keys_names != "" and pair == 0:
            key = "attributes" if keys_names == "span_names" else "attributes"
        var l = n.get(key)
        if l.is_seq():
            for i in range(l.size()):
                var e = l.at(i)
                var am = AttrMatch(e.str_("key"), e.str_("value"))
                if pair == 0:
                    m.attrs.append(am^)
                else:
                    m.res_attrs.append(am^)
    var sn = n.get("severity_number")
    if sn.is_map():
        m.sev_min = sn.int_("min", 0)
        m.sev_undefined = sn.bool_("match_undefined", False)
    return m^


def _log_matches(m: MatchSpec, r: LogRecord, res: Resource) raises -> Bool:
    if not m.present:
        return False
    if len(m.texts) > 0 and not _text_matches(m.texts, r.severity_text, m.regexp):
        return False
    if len(m.bodies) > 0:
        var body = r.body if not r.has_body_value else _to_string(r.body_value)
        if not _text_matches(m.bodies, body, m.regexp):
            return False
    if m.sev_min >= 0:
        var ok = r.severity_number >= m.sev_min
        if r.severity_number == 0:
            ok = m.sev_undefined
        if not ok:
            return False
    if not _attr_matches(m.attrs, r.attributes, m.regexp):
        return False
    if not _attr_matches(m.res_attrs, res.attributes, m.regexp):
        return False
    return True


def _service_name(res: Resource) -> String:
    var i = _kv_index(res.attributes, "service.name")
    if i < 0:
        return ""
    return _to_string(res.attributes[i].value)


def _span_matches(m: MatchSpec, s: Span, res: Resource) raises -> Bool:
    if not m.present:
        return False
    if len(m.names) > 0 and not _text_matches(m.names, s.name, m.regexp):
        return False
    if len(m.services) > 0 and not _text_matches(
        m.services, _service_name(res), m.regexp
    ):
        return False
    if not _attr_matches(m.attrs, s.attributes, m.regexp):
        return False
    if not _attr_matches(m.res_attrs, res.attributes, m.regexp):
        return False
    return True


def _metric_matches(m: MatchSpec, met: Metric, res: Resource) raises -> Bool:
    if not m.present:
        return False
    if len(m.names) > 0 and not _text_matches(m.names, met.name, m.regexp):
        return False
    if not _attr_matches(m.res_attrs, res.attributes, m.regexp):
        return False
    return True


struct FilterProcessor(Processor):
    """`filter`: drops data. Two config styles:

    * OTTL: `logs: {log_record: [cond...]}`, `traces: {span: [cond...]}`,
      `metrics: {metric: [...], datapoint: [...]}`: an item is DROPPED when any
      condition is true (`error_mode`: ignore|silent|propagate).
    * include/exclude: `logs: {include: {...}, exclude: {...}}`,
      `spans: {...}`, `metrics: {...}` with `match_type` strict|regexp,
      `severity_texts`, `bodies`, `severity_number: {min, match_undefined}`,
      `record_attributes`, `resource_attributes`, `services`, `span_names`,
      `attributes`, `metric_names`: keep items matching `include` (when given)
      and not matching `exclude`.
    """

    var log_conds: List[OttlBlock]
    var span_conds: List[OttlBlock]
    var ev_conds: List[OttlBlock]
    var metric_conds: List[OttlBlock]
    var dp_conds: List[OttlBlock]
    var log_inc: MatchSpec
    var log_exc: MatchSpec
    var span_inc: MatchSpec
    var span_exc: MatchSpec
    var met_inc: MatchSpec
    var met_exc: MatchSpec
    var dropped: Int

    def __init__(out self):
        self.log_conds = List[OttlBlock]()
        self.span_conds = List[OttlBlock]()
        self.ev_conds = List[OttlBlock]()
        self.metric_conds = List[OttlBlock]()
        self.dp_conds = List[OttlBlock]()
        self.log_inc = MatchSpec()
        self.log_exc = MatchSpec()
        self.span_inc = MatchSpec()
        self.span_exc = MatchSpec()
        self.met_inc = MatchSpec()
        self.met_exc = MatchSpec()
        self.dropped = 0

    @staticmethod
    def _cond_block(
        n: Node, key: String, ctx: Int, mode: Int
    ) raises -> List[OttlBlock]:
        var out = List[OttlBlock]()
        var l = n.get(key)
        if l.is_null():
            return out^
        if not l.is_seq():
            raise Error("filter: '" + key + "' must be a list of conditions")
        var blk = OttlBlock(ctx, mode)
        var errs = String("")
        for i in range(l.size()):
            try:
                blk.add_condition(l.at(i).text)
            except e:
                errs += "\nfilter: " + String(e)
        if errs.byte_length() > 0:
            raise Error(sub(errs, 1, errs.byte_length()))
        if len(blk.conditions) > 0:
            out.append(blk^)
        return out^

    @staticmethod
    def from_config(n: Node) raises -> FilterProcessor:
        var f = FilterProcessor()
        var mode = ErrorMode.parse(n.str_("error_mode", "propagate"))
        var lg = n.get("logs")
        if lg.has("log_record"):
            f.log_conds = Self._cond_block(lg, "log_record", Ctx.LOG, mode)
        elif lg.is_map():
            f.log_inc = _parse_match(lg.get("include"), "", "")
            f.log_exc = _parse_match(lg.get("exclude"), "", "")
        var tr = n.get("traces")
        if tr.has("span"):
            f.span_conds = Self._cond_block(tr, "span", Ctx.SPAN, mode)
        if tr.has("spanevent"):
            f.ev_conds = Self._cond_block(tr, "spanevent", Ctx.SPANEVENT, mode)
        var sp = n.get("spans")
        if sp.is_map():
            f.span_inc = _parse_match(sp.get("include"), "", "span_names")
            f.span_exc = _parse_match(sp.get("exclude"), "", "span_names")
        var mt = n.get("metrics")
        if mt.has("metric") or mt.has("datapoint"):
            f.metric_conds = Self._cond_block(mt, "metric", Ctx.METRIC, mode)
            f.dp_conds = Self._cond_block(mt, "datapoint", Ctx.DATAPOINT, mode)
        elif mt.is_map():
            f.met_inc = _parse_match(mt.get("include"), "", "metric_names")
            f.met_exc = _parse_match(mt.get("exclude"), "", "metric_names")
        return f^

    def process(mut self, var batch: Batch, now_ms: Int, mut out: List[Batch]) raises:
        # logs
        if len(self.log_conds) > 0 or self.log_inc.present or self.log_exc.present:
            var env = OttlEnv(Ctx.LOG)
            for g in range(len(batch.logs)):
                var kept = List[LogRecord]()
                env.resource = batch.logs[g].resource.copy()
                env.scope = batch.logs[g].scope.copy()
                for r in range(len(batch.logs[g].records)):
                    var drop = False
                    if len(self.log_conds) > 0:
                        env.log = batch.logs[g].records[r].copy()
                        env.reset_cache()
                        drop = run_block(self.log_conds[0], env)
                    else:
                        var inc = (not self.log_inc.present) or _log_matches(
                            self.log_inc,
                            batch.logs[g].records[r],
                            batch.logs[g].resource,
                        )
                        drop = (not inc) or _log_matches(
                            self.log_exc,
                            batch.logs[g].records[r],
                            batch.logs[g].resource,
                        )
                    if drop:
                        self.dropped += 1
                    else:
                        kept.append(batch.logs[g].records[r].copy())
                batch.logs[g].records = kept^
        if (
            len(self.span_conds) > 0
            or len(self.ev_conds) > 0
            or self.span_inc.present
            or self.span_exc.present
        ):
            var env = OttlEnv(Ctx.SPAN)
            for g in range(len(batch.spans)):
                var kept = List[Span]()
                env.resource = batch.spans[g].resource.copy()
                env.scope = batch.spans[g].scope.copy()
                for r in range(len(batch.spans[g].spans)):
                    var drop = False
                    if len(self.span_conds) > 0:
                        env.span = batch.spans[g].spans[r].copy()
                        env.reset_cache()
                        drop = run_block(self.span_conds[0], env)
                    else:
                        var inc = (not self.span_inc.present) or _span_matches(
                            self.span_inc,
                            batch.spans[g].spans[r],
                            batch.spans[g].resource,
                        )
                        drop = (not inc) or _span_matches(
                            self.span_exc,
                            batch.spans[g].spans[r],
                            batch.spans[g].resource,
                        )
                    if drop:
                        self.dropped += 1
                    else:
                        var sp1 = batch.spans[g].spans[r].copy()
                        if len(self.ev_conds) > 0:
                            var eenv = OttlEnv(Ctx.SPANEVENT)
                            eenv.resource = batch.spans[g].resource.copy()
                            eenv.scope = batch.spans[g].scope.copy()
                            eenv.span = sp1.copy()
                            var evs = List[SpanEvent]()
                            for ei in range(len(sp1.events)):
                                eenv.ev = sp1.events[ei].copy()
                                eenv.ev_idx = ei
                                eenv.reset_cache()
                                if run_block(self.ev_conds[0], eenv):
                                    self.dropped += 1
                                else:
                                    evs.append(sp1.events[ei].copy())
                            sp1.events = evs^
                        kept.append(sp1^)
                batch.spans[g].spans = kept^
        if (
            len(self.metric_conds) > 0
            or len(self.dp_conds) > 0
            or self.met_inc.present
            or self.met_exc.present
        ):
            var env = OttlEnv(Ctx.METRIC)
            var denv = OttlEnv(Ctx.DATAPOINT)
            for g in range(len(batch.metrics)):
                var kept = List[Metric]()
                env.resource = batch.metrics[g].resource.copy()
                env.scope = batch.metrics[g].scope.copy()
                denv.resource = batch.metrics[g].resource.copy()
                denv.scope = batch.metrics[g].scope.copy()
                for m in range(len(batch.metrics[g].metrics)):
                    var drop = False
                    if len(self.metric_conds) > 0:
                        env.metric = batch.metrics[g].metrics[m].copy()
                        env.reset_cache()
                        drop = run_block(self.metric_conds[0], env)
                    elif self.met_inc.present or self.met_exc.present:
                        var inc = (not self.met_inc.present) or _metric_matches(
                            self.met_inc,
                            batch.metrics[g].metrics[m],
                            batch.metrics[g].resource,
                        )
                        drop = (not inc) or _metric_matches(
                            self.met_exc,
                            batch.metrics[g].metrics[m],
                            batch.metrics[g].resource,
                        )
                    if drop:
                        self.dropped += 1
                        continue
                    var mm = batch.metrics[g].metrics[m].copy()
                    if len(self.dp_conds) > 0:
                        denv.metric = mm.copy()
                        var np = List[NumberDataPoint]()
                        for p in range(len(mm.number_points)):
                            var src0 = mm.number_points[p].copy()
                            _load_dp_number(denv, src0)
                            denv.reset_cache()
                            if run_block(self.dp_conds[0], denv):
                                self.dropped += 1
                            else:
                                np.append(mm.number_points[p].copy())
                        mm.number_points = np^
                        var hp = List[HistogramDataPoint]()
                        for p in range(len(mm.histogram_points)):
                            ref s = mm.histogram_points[p]
                            denv.dp_attrs = s.attributes.copy()
                            denv.dp_time = s.time_unix_nano
                            denv.dp_count = s.count
                            denv.dp_sum = s.sum
                            denv.reset_cache()
                            if run_block(self.dp_conds[0], denv):
                                self.dropped += 1
                            else:
                                hp.append(s.copy())
                        mm.histogram_points = hp^
                        var ep = List[ExpHistogramDataPoint]()
                        for p in range(len(mm.exp_histogram_points)):
                            ref s = mm.exp_histogram_points[p]
                            denv.dp_attrs = s.attributes.copy()
                            denv.dp_time = s.time_unix_nano
                            denv.dp_count = s.count
                            denv.dp_sum = s.sum
                            denv.reset_cache()
                            if run_block(self.dp_conds[0], denv):
                                self.dropped += 1
                            else:
                                ep.append(s.copy())
                        mm.exp_histogram_points = ep^
                        var sp = List[SummaryDataPoint]()
                        for p in range(len(mm.summary_points)):
                            ref s = mm.summary_points[p]
                            denv.dp_attrs = s.attributes.copy()
                            denv.dp_time = s.time_unix_nano
                            denv.dp_count = s.count
                            denv.dp_sum = s.sum
                            denv.reset_cache()
                            if run_block(self.dp_conds[0], denv):
                                self.dropped += 1
                            else:
                                sp.append(s.copy())
                        mm.summary_points = sp^
                        if _metric_points(mm) == 0:
                            continue
                    kept.append(mm^)
                batch.metrics[g].metrics = kept^
        batch.prune()
        if batch.is_empty():
            return  # everything filtered: nothing to forward
        out.append(batch^)

    def tick(mut self, now_ms: Int, mut out: List[Batch]):
        pass

    def next_deadline_ms(self) -> Int:
        return -1

    def drain(mut self, mut out: List[Batch]):
        pass


# ---------------------------------------------------------------------------
# registry


comptime ProcessorVariant = Variant[
    BatchProcessor,
    MemoryLimiter,
    ResourceProcessor,
    AttributesProcessor,
    FilterProcessor,
    TransformProcessor,
    ResourceDetectionProcessor,
]


def build_processor(d: ComponentDef) raises -> ProcessorVariant:
    """Registry: processor type name -> concrete struct (tagged union)."""
    try:
        if d.type_name == "batch":
            return ProcessorVariant(BatchProcessor.from_config(d.settings))
        if d.type_name == "memory_limiter":
            return ProcessorVariant(MemoryLimiter.from_config(d.settings))
        if d.type_name == "resource":
            return ProcessorVariant(ResourceProcessor.from_config(d.settings))
        if d.type_name == "attributes":
            return ProcessorVariant(AttributesProcessor.from_config(d.settings))
        if d.type_name == "filter":
            return ProcessorVariant(FilterProcessor.from_config(d.settings))
        if d.type_name == "transform":
            return ProcessorVariant(TransformProcessor.from_config(d.settings))
        if d.type_name == "resourcedetection":
            return ProcessorVariant(ResourceDetectionProcessor.from_config(d.settings))
    except e:
        raise Error("processor '" + d.id + "': " + String(e))
    raise Error("processor '" + d.id + "': unknown type '" + d.type_name + "'")


def proc_process(
    mut v: ProcessorVariant, var batch: Batch, now_ms: Int, mut out: List[Batch]
) raises:
    if v.isa[BatchProcessor]():
        v[BatchProcessor].process(batch^, now_ms, out)
    elif v.isa[MemoryLimiter]():
        v[MemoryLimiter].process(batch^, now_ms, out)
    elif v.isa[ResourceProcessor]():
        v[ResourceProcessor].process(batch^, now_ms, out)
    elif v.isa[AttributesProcessor]():
        v[AttributesProcessor].process(batch^, now_ms, out)
    elif v.isa[FilterProcessor]():
        v[FilterProcessor].process(batch^, now_ms, out)
    elif v.isa[ResourceDetectionProcessor]():
        v[ResourceDetectionProcessor].process(batch^, now_ms, out)
    else:
        v[TransformProcessor].process(batch^, now_ms, out)


def proc_tick(mut v: ProcessorVariant, now_ms: Int, mut out: List[Batch]):
    if v.isa[BatchProcessor]():
        v[BatchProcessor].tick(now_ms, out)


def proc_deadline(v: ProcessorVariant) -> Int:
    if v.isa[BatchProcessor]():
        return v[BatchProcessor].next_deadline_ms()
    return -1


def proc_drain(mut v: ProcessorVariant, mut out: List[Batch]):
    if v.isa[BatchProcessor]():
        v[BatchProcessor].drain(out)
