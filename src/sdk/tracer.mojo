"""User-facing tracing SDK (SDK-TRACE-*): TracerProvider, Tracer, ActiveSpan,
samplers, span limits, id generation and a batching span processor.

    var provider = TracerProvider(OtapTraceExporter(...), batch_size=64)
    var tracer = provider.tracer("my.lib")
    var span = tracer.start_span("work", SpanKind.SERVER, parent)
    span.set_attribute("k", "v")
    var child = tracer.start_span("db", SpanKind.CLIENT, span.context())
    child.end()
    span.end()
    provider.shutdown()

Parents are passed explicitly as `SpanContext`. `with tracer.start_span(..) as s:`
ends the span on exit and records an error raised inside the block.
Everything is single threaded; spans are batched and exported on `flush`.
"""

from std.ffi import external_call
from std.memory import ArcPointer
from mojo_otel.sdk.logger import now_unix_nano
from mojo_otel.mem import Buf
from mojo_otel.sdk.propagation import SpanContext
from mojo_otel.sdk.trace import Span, SpanEvent, SpanKind, SpanLink, Status, StatusCode
from mojo_otel.sdk.types import AnyValue, KeyValue, Scope


trait SpanExporter(Movable, Deinitable):
    def emit(mut self, var span: Span) raises:
        ...

    def flush(mut self) raises:
        ...

    def shutdown(mut self) raises:
        ...


struct InMemorySpanExporter(Movable, SpanExporter):
    """Collects spans in a shared list (for tests); `spans` stays readable after
    the exporter moves into a provider."""

    var spans: ArcPointer[List[Span]]
    var flushes: ArcPointer[List[Int]]  # one entry per flush, value = size

    def __init__(out self):
        self.spans = ArcPointer(List[Span]())
        self.flushes = ArcPointer(List[Int]())

    def emit(mut self, var span: Span) raises:
        self.spans[].append(span^)

    def flush(mut self) raises:
        self.flushes[].append(len(self.spans[]))

    def shutdown(mut self) raises:
        self.flush()


# ---- ids -----------------------------------------------------------------


struct IdGenerator(Movable):
    """Random trace/span ids from getrandom(2) through a small pool, or a
    deterministic splitmix64 stream when given a seed (tests)."""

    var pool: Buf
    var pos: Int
    var seeded: Bool
    var state: UInt64

    def __init__(out self):
        self.pool = Buf(256)
        self.pos = 256
        self.seeded = False
        self.state = 0

    def __init__(out self, seed: UInt64):
        self.pool = Buf(256)
        self.pos = 256
        self.seeded = True
        self.state = seed

    def _next_byte(mut self) -> UInt8:
        if self.seeded:
            self.state += 0x9E3779B97F4A7C15
            var z = self.state
            z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) * 0x94D049BB133111EB
            z = z ^ (z >> 31)
            return UInt8(z & 0xFF)
        if self.pos >= 256:
            var got = 0
            while got < 256:
                var r = external_call["getrandom", Int](
                    self.pool.addr() + got, 256 - got, Int32(0)
                )
                if r > 0:
                    got += r
            self.pos = 0
        var b = self.pool.get(self.pos)
        self.pos += 1
        return b

    def bytes(mut self, n: Int) -> List[UInt8]:
        """n random bytes, never all zero (an invalid id)."""
        while True:
            var out = List[UInt8]()
            var nz = False
            for _ in range(n):
                var b = self._next_byte()
                if b != 0:
                    nz = True
                out.append(b)
            if nz:
                return out^

    def trace_id(mut self) -> List[UInt8]:
        return self.bytes(16)

    def span_id(mut self) -> List[UInt8]:
        return self.bytes(8)


# ---- sampling ------------------------------------------------------------


struct Sampler(Copyable, Movable):
    """always_on, always_off, trace_id_ratio(r), parent_based(root)."""

    comptime ALWAYS_ON = 0
    comptime ALWAYS_OFF = 1
    comptime RATIO = 2
    comptime PARENT_BASED = 3
    var kind: Int
    var ratio: Float64
    var root_kind: Int  # PARENT_BASED: the sampler used for root spans
    var root_ratio: Float64

    def __init__(out self, kind: Int = 0, ratio: Float64 = 1.0):
        self.kind = kind
        self.ratio = ratio
        self.root_kind = Self.ALWAYS_ON
        self.root_ratio = 1.0

    @staticmethod
    def always_on() -> Sampler:
        return Sampler(Self.ALWAYS_ON)

    @staticmethod
    def always_off() -> Sampler:
        return Sampler(Self.ALWAYS_OFF)

    @staticmethod
    def trace_id_ratio(ratio: Float64) -> Sampler:
        return Sampler(Self.RATIO, ratio)

    @staticmethod
    def parent_based(root: Sampler) -> Sampler:
        """Follow the parent's sampled flag; use `root` when there is no parent."""
        var s = Sampler(Self.PARENT_BASED)
        s.root_kind = root.kind
        s.root_ratio = root.ratio
        return s^

    def should_sample(self, parent: SpanContext, trace_id: List[UInt8]) -> Bool:
        if self.kind == Self.PARENT_BASED:
            if parent.is_valid():
                return parent.is_sampled()
            return _decide(self.root_kind, self.root_ratio, trace_id)
        return _decide(self.kind, self.ratio, trace_id)


def _decide(kind: Int, ratio: Float64, trace_id: List[UInt8]) -> Bool:
    if kind == Sampler.ALWAYS_ON:
        return True
    if kind == Sampler.ALWAYS_OFF:
        return False
    # Ratio: low 63 bits of the big-endian last 8 bytes of the trace id (the
    # OTel Go/Java TraceIdRatioBased rule) below ratio * 2^63.
    if ratio >= 1.0:
        return True
    if ratio <= 0.0:
        return False
    var x: UInt64 = 0
    for i in range(8, 16):
        x = (x << 8) | UInt64(trace_id[i])
    x = x >> 1
    var threshold = UInt64(ratio * 9223372036854775808.0)
    return x < threshold


# ---- limits --------------------------------------------------------------


struct SpanLimits(Copyable, Movable):
    var max_attributes: Int
    var max_events: Int
    var max_links: Int
    var max_attributes_per_event: Int
    var max_attributes_per_link: Int

    def __init__(
        out self,
        max_attributes: Int = 128,
        max_events: Int = 128,
        max_links: Int = 128,
        max_attributes_per_event: Int = 128,
        max_attributes_per_link: Int = 128,
    ):
        self.max_attributes = max_attributes
        self.max_events = max_events
        self.max_links = max_links
        self.max_attributes_per_event = max_attributes_per_event
        self.max_attributes_per_link = max_attributes_per_link


# ---- batching processor --------------------------------------------------


struct BatchSpanProcessor[E: SpanExporter](Movable):
    """Buffers ended spans; hands them to the exporter and flushes it when
    `batch_size` is reached, or on `flush()` / `shutdown()`. No threads."""

    var exporter: Self.E
    var batch_size: Int
    var buf: List[Span]
    var exported: Int  # spans handed to the exporter
    var batches: Int  # processor-triggered flushes

    def __init__(out self, var exporter: Self.E, batch_size: Int = 512):
        self.exporter = exporter^
        self.batch_size = batch_size if batch_size > 0 else 1
        self.buf = List[Span]()
        self.exported = 0
        self.batches = 0

    def on_end(mut self, var span: Span) raises:
        self.buf.append(span^)
        if len(self.buf) >= self.batch_size:
            self._drain()

    def _drain(mut self) raises:
        if len(self.buf) == 0:
            return
        var spans = self.buf^
        self.buf = List[Span]()
        for i in range(len(spans)):
            self.exporter.emit(spans[i].copy())
            self.exported += 1
        self.batches += 1
        self.exporter.flush()

    def flush(mut self) raises:
        self._drain()

    def shutdown(mut self) raises:
        self._drain()
        self.exporter.shutdown()


struct _Shared[E: SpanExporter](Movable):
    var processor: BatchSpanProcessor[Self.E]
    var ids: IdGenerator
    var sampler: Sampler
    var limits: SpanLimits
    var is_shutdown: Bool
    var started: Int
    var sampled_out: Int
    var dropped_attributes: Int
    var dropped_events: Int
    var dropped_links: Int

    def __init__(
        out self,
        var processor: BatchSpanProcessor[Self.E],
        var ids: IdGenerator,
        var sampler: Sampler,
        var limits: SpanLimits,
    ):
        self.processor = processor^
        self.ids = ids^
        self.sampler = sampler^
        self.limits = limits^
        self.is_shutdown = False
        self.started = 0
        self.sampled_out = 0
        self.dropped_attributes = 0
        self.dropped_events = 0
        self.dropped_links = 0


# ---- spans ---------------------------------------------------------------


struct _SpanState(Movable):
    var span: Span
    var ctx: SpanContext
    var recording: Bool
    var ended: Bool
    var dropped_attributes: Int
    var dropped_events: Int
    var dropped_links: Int

    def __init__(out self, var span: Span, var ctx: SpanContext, recording: Bool):
        self.span = span^
        self.ctx = ctx^
        self.recording = recording
        self.ended = False
        self.dropped_attributes = 0
        self.dropped_events = 0
        self.dropped_links = 0


struct ActiveSpan[E: SpanExporter](Copyable, Movable):
    """Handle to a started span. Copies share the same span. Unsampled spans
    are non-recording: calls are no-ops and nothing is exported."""

    var state: ArcPointer[_SpanState]
    var shared: ArcPointer[_Shared[Self.E]]

    def __init__(
        out self, var state: ArcPointer[_SpanState], var shared: ArcPointer[_Shared[Self.E]]
    ):
        self.state = state^
        self.shared = shared^

    def context(self) -> SpanContext:
        """Context to pass as `parent` to child spans or to inject."""
        return self.state[].ctx.copy()

    def is_recording(self) -> Bool:
        return self.state[].recording and not self.state[].ended

    def snapshot(self) -> Span:
        """Copy of the span as recorded so far."""
        return self.state[].span.copy()

    def dropped_attributes(self) -> Int:
        return self.state[].dropped_attributes

    def dropped_events(self) -> Int:
        return self.state[].dropped_events

    def dropped_links(self) -> Int:
        return self.state[].dropped_links

    def set_attribute(self, key: String, value: AnyValue):
        if not self.is_recording():
            return
        var lim = self.shared[].limits.max_attributes
        # Setting an existing key replaces it (does not count against the limit).
        for i in range(len(self.state[].span.attributes)):
            if self.state[].span.attributes[i].key == key:
                self.state[].span.attributes[i] = KeyValue(key, value)
                return
        if len(self.state[].span.attributes) >= lim:
            self.state[].dropped_attributes += 1
            self.shared[].dropped_attributes += 1
            return
        self.state[].span.attributes.append(KeyValue(key, value))

    def set_attribute(self, key: String, value: String):
        self.set_attribute(key, AnyValue(value))

    def set_attribute(self, key: String, value: Int):
        self.set_attribute(key, AnyValue(value))

    def set_attribute(self, key: String, value: Bool):
        self.set_attribute(key, AnyValue(value))

    def set_attribute(self, key: String, value: Float64):
        self.set_attribute(key, AnyValue(value))

    def add_event(
        self,
        name: String,
        var attributes: List[KeyValue] = List[KeyValue](),
        time_unix_nano: UInt64 = 0,
    ):
        if not self.is_recording():
            return
        if len(self.state[].span.events) >= self.shared[].limits.max_events:
            self.state[].dropped_events += 1
            self.shared[].dropped_events += 1
            return
        var t = time_unix_nano if time_unix_nano != 0 else now_unix_nano()
        var ev = SpanEvent(name, t)
        var cap = self.shared[].limits.max_attributes_per_event
        for i in range(len(attributes)):
            if len(ev.attributes) < cap:
                ev.attributes.append(attributes[i].copy())
        self.state[].span.events.append(ev^)

    def add_link(
        self,
        ctx: SpanContext,
        var attributes: List[KeyValue] = List[KeyValue](),
    ):
        if not self.is_recording() or not ctx.is_valid():
            return
        if len(self.state[].span.links) >= self.shared[].limits.max_links:
            self.state[].dropped_links += 1
            self.shared[].dropped_links += 1
            return
        var l = SpanLink(ctx.trace_id.copy(), ctx.span_id.copy())
        l.trace_state = ctx.trace_state
        var cap = self.shared[].limits.max_attributes_per_link
        for i in range(len(attributes)):
            if len(l.attributes) < cap:
                l.attributes.append(attributes[i].copy())
        self.state[].span.links.append(l^)

    def set_status(self, code: Int, message: String = ""):
        """OK is final; UNSET is ignored; the message is kept only for ERROR."""
        if not self.is_recording():
            return
        if self.state[].span.status.code == StatusCode.OK:
            return
        if code == StatusCode.UNSET:
            return
        self.state[].span.status = Status(
            code, message if code == StatusCode.ERROR else ""
        )

    def record_error(self, message: String, error_type: String = "Error"):
        """Add an `exception` event (OTel semantic conventions) and set ERROR."""
        if not self.is_recording():
            return
        var attrs = List[KeyValue]()
        attrs.append(KeyValue("exception.type", AnyValue(error_type)))
        attrs.append(KeyValue("exception.message", AnyValue(message)))
        self.add_event("exception", attrs^)
        self.set_status(StatusCode.ERROR, message)

    def record_error(self, err: Error):
        self.record_error(String(err))

    def end(self) raises:
        """Stamp the end time and queue the span for export. Idempotent."""
        if self.state[].ended:
            return
        self.state[].ended = True
        if not self.state[].recording:
            return
        self.state[].span.end_time_unix_nano = now_unix_nano()
        self.state[].span.dropped_attributes_count = self.state[].dropped_attributes
        self.state[].span.dropped_events_count = self.state[].dropped_events
        self.state[].span.dropped_links_count = self.state[].dropped_links
        if self.shared[].is_shutdown:
            return
        self.shared[].processor.on_end(self.state[].span.copy())

    def __enter__(self) -> Self:
        return self.copy()

    def __exit__(self) raises:
        self.end()

    def __exit__(self, err: Error) raises -> Bool:
        self.record_error(err)
        self.end()
        return False


# ---- tracer / provider ---------------------------------------------------


struct Tracer[E: SpanExporter](Copyable, Movable):
    var name: String
    var version: String
    var shared: ArcPointer[_Shared[Self.E]]

    def __init__(
        out self, name: String, version: String, var shared: ArcPointer[_Shared[Self.E]]
    ):
        self.name = name
        self.version = version
        self.shared = shared^

    def start_span(
        self,
        name: String,
        kind: Int = SpanKind.INTERNAL,
        parent: SpanContext = SpanContext(),
    ) -> ActiveSpan[Self.E]:
        """Start a span. A valid `parent` supplies the trace id, trace state and
        parent span id; otherwise a new trace starts. The sampler decides
        whether it is recording; an unsampled span still has a valid context
        (flags 0) so children and propagation stay consistent."""
        var has_parent = parent.is_valid()
        var tid = parent.trace_id.copy() if has_parent else self.shared[].ids.trace_id()
        var sid = self.shared[].ids.span_id()
        var sampled = self.shared[].sampler.should_sample(parent, tid)
        self.shared[].started += 1
        if not sampled:
            self.shared[].sampled_out += 1
        var flags = 1 if sampled else 0
        var ts = parent.trace_state if has_parent else String("")
        var ctx = SpanContext(tid.copy(), sid.copy(), flags, ts, False)
        var sp = Span(name, tid^, sid^, kind)
        sp.trace_state = ts
        sp.scope = Scope(self.name, self.version)
        sp.has_scope = True
        if has_parent:
            sp.parent_span_id = parent.span_id.copy()
        if sampled:
            sp.start_time_unix_nano = now_unix_nano()
        return ActiveSpan[Self.E](
            ArcPointer(_SpanState(sp^, ctx^, sampled)), self.shared.copy()
        )


struct TracerProvider[E: SpanExporter](Movable):
    var shared: ArcPointer[_Shared[Self.E]]

    def __init__(
        out self,
        var exporter: Self.E,
        sampler: Sampler = Sampler.always_on(),
        limits: SpanLimits = SpanLimits(),
        batch_size: Int = 512,
    ):
        self.shared = ArcPointer(
            _Shared[Self.E](
                BatchSpanProcessor[Self.E](exporter^, batch_size),
                IdGenerator(),
                sampler.copy(),
                limits.copy(),
            )
        )

    def __init__(
        out self,
        var exporter: Self.E,
        seed: UInt64,
        sampler: Sampler = Sampler.always_on(),
        limits: SpanLimits = SpanLimits(),
        batch_size: Int = 512,
    ):
        """Deterministic ids (splitmix64 from `seed`), for tests."""
        self.shared = ArcPointer(
            _Shared[Self.E](
                BatchSpanProcessor[Self.E](exporter^, batch_size),
                IdGenerator(seed),
                sampler.copy(),
                limits.copy(),
            )
        )

    def tracer(self, name: String, version: String = "") -> Tracer[Self.E]:
        return Tracer[Self.E](name, version, self.shared.copy())

    def flush(self) raises:
        self.shared[].processor.flush()

    def shutdown(self) raises:
        """Flush, shut the exporter down; later `end()` calls are discarded."""
        if self.shared[].is_shutdown:
            return
        self.shared[].processor.shutdown()
        self.shared[].is_shutdown = True

    def exported(self) -> Int:
        return self.shared[].processor.exported

    def sampled_out(self) -> Int:
        return self.shared[].sampled_out

    def dropped_attributes(self) -> Int:
        return self.shared[].dropped_attributes

    def dropped_events(self) -> Int:
        return self.shared[].dropped_events

    def dropped_links(self) -> Int:
        return self.shared[].dropped_links
