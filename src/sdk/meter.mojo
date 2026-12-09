"""Metrics SDK: MeterProvider/Meter, instruments, aggregation, MetricReader
(SDK-METER-*).

Design (no function pointers, no threads):
- `MeterProvider` owns all instrument state; instruments are small handles
  (`Counter`, `UpDownCounter`, `Histogram`, `Gauge`, `Observable`) whose
  methods take the provider as `mut`.
- Observable instruments are fed by a user type implementing
  `ObserveCallbacks`, invoked on every `collect`/`force_flush`.
- Attributes are canonicalised (sorted by key, last duplicate wins) and keyed
  into a per-instrument map. Past `cardinality_limit` series, new attribute
  sets fold into `{otel.metric.overflow=true}`.
- Temporality is configurable per instrument kind (default cumulative).
- `MetricReader` collects and hands metrics to a `MetricExporter`; it is
  driven manually (`force_flush`, `shutdown`, `maybe_collect`).
"""

from std.collections import Dict
from std.ffi import external_call
from mojo_otel.sdk.logger import now_unix_nano
from mojo_otel.mem import Buf
from mojo_otel.sdk.exemplar import ExemplarFilter, ExemplarReservoir
from mojo_otel.sdk.exphist import ExpHistState
from mojo_otel.sdk.metrics import (
    Exemplar,
    Metric,
    MetricKind,
    NumberDataPoint,
    HistogramDataPoint,
    Temporality,
)
from mojo_otel.sdk.propagation import SpanContext
from mojo_otel.sdk.views import Aggregation, View
from mojo_otel.sdk.types import AnyValue, KeyValue, Scope


struct InstrumentKind:
    comptime COUNTER = 0
    comptime UP_DOWN_COUNTER = 1
    comptime HISTOGRAM = 2
    comptime GAUGE = 3
    comptime OBSERVABLE_COUNTER = 4
    comptime OBSERVABLE_UP_DOWN_COUNTER = 5
    comptime OBSERVABLE_GAUGE = 6


def default_histogram_bounds() -> List[Float64]:
    var b = List[Float64]()
    for v in [0, 5, 10, 25, 50, 75, 100, 250, 500, 750, 1000, 2500, 5000, 7500, 10000]:
        b.append(Float64(v))
    return b^


def _default_agg(kind: Int) -> Int:
    if kind == InstrumentKind.HISTOGRAM:
        return Aggregation.EXPLICIT_HISTOGRAM
    if kind == InstrumentKind.GAUGE or kind == InstrumentKind.OBSERVABLE_GAUGE:
        return Aggregation.LAST_VALUE
    return Aggregation.SUM


def _canonical(attrs: List[KeyValue]) -> List[KeyValue]:
    """Sorted by key; for duplicate keys the last one wins."""
    var out = List[KeyValue]()
    for i in range(len(attrs)):
        var pos = -1
        for j in range(len(out)):
            if out[j].key == attrs[i].key:
                pos = j
                break
        if pos >= 0:
            out[pos] = attrs[i].copy()
        else:
            out.append(attrs[i].copy())
    # insertion sort by key (stable)
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j - 1].key > out[j].key:
            var tmp = out[j - 1].copy()
            out[j - 1] = out[j].copy()
            out[j] = tmp^
            j -= 1
    return out^


def _value_key(v: AnyValue) -> String:
    if v.kind == AnyValue.STR:
        return "s" + String(v.s.byte_length()) + ":" + v.s
    if v.kind == AnyValue.BOOL:
        return "b" + String(v.i)
    if v.kind == AnyValue.INT:
        return "i" + String(v.i)
    if v.kind == AnyValue.DOUBLE:
        return "d" + String(v.d)
    return "o" + String(v.kind) + ":" + String(len(v.items)) + ":" + String(len(v.b))


def _series_key(canon: List[KeyValue]) -> String:
    var k = String("")
    for i in range(len(canon)):
        k += (
            String(canon[i].key.byte_length())
            + ":"
            + canon[i].key
            + "="
            + _value_key(canon[i].value)
            + ";"
        )
    return k^


struct _Series(Copyable, Movable):
    var attrs: List[KeyValue]
    var ival: Int
    var dval: Float64
    var prev_i: Int
    var prev_d: Float64
    var touched: Bool
    var count: UInt64
    var sum: Float64
    var min: Float64
    var max: Float64
    var buckets: List[UInt64]
    var eh: ExpHistState
    var res: ExemplarReservoir

    def __init__(
        out self,
        var attrs: List[KeyValue],
        nbuckets: Int,
        max_size: Int = 160,
        max_scale: Int = 20,
        zero_threshold: Float64 = 0.0,
    ):
        self.attrs = attrs^
        self.ival = 0
        self.dval = 0.0
        self.prev_i = 0
        self.prev_d = 0.0
        self.touched = False
        self.count = 0
        self.sum = 0.0
        self.min = 0.0
        self.max = 0.0
        self.eh = ExpHistState(max_size, max_scale, zero_threshold)
        self.res = ExemplarReservoir()
        self.buckets = List[UInt64]()
        for _ in range(nbuckets):
            self.buckets.append(0)


struct _Instrument(Copyable, Movable):
    var name: String
    var description: String
    var unit: String
    var kind: Int
    var is_int: Bool
    var temporality: Int
    var bounds: List[Float64]
    var created: UInt64
    var last_collect: UInt64
    var series: List[_Series]
    var index: Dict[String, Int]
    var scope_name: String
    var scope_version: String
    var agg: Int  # resolved: SUM, LAST_VALUE, EXPLICIT_HISTOGRAM or EXPONENTIAL_HISTOGRAM
    var monotonic: Bool
    var has_keep: Bool
    var keep: List[String]
    var max_size: Int
    var max_scale: Int
    var zero_threshold: Float64
    var ex_size: Int  # 0: exemplars off
    var ex_seed: UInt64

    def __init__(
        out self,
        name: String,
        description: String,
        unit: String,
        kind: Int,
        is_int: Bool,
        temporality: Int,
        var bounds: List[Float64],
        now: UInt64,
        scope_name: String = "",
        scope_version: String = "",
    ):
        self.scope_name = scope_name
        self.scope_version = scope_version
        self.agg = _default_agg(kind)
        self.monotonic = (
            kind == InstrumentKind.COUNTER
            or kind == InstrumentKind.OBSERVABLE_COUNTER
            or kind == InstrumentKind.HISTOGRAM
        )
        self.has_keep = False
        self.keep = List[String]()
        self.max_size = 160
        self.max_scale = 20
        self.zero_threshold = 0.0
        self.ex_size = 0
        self.ex_seed = 0
        self.name = name
        self.description = description
        self.unit = unit
        self.kind = kind
        self.is_int = is_int
        self.temporality = temporality
        self.bounds = bounds^
        self.created = now
        self.last_collect = now
        self.series = List[_Series]()
        self.index = Dict[String, Int]()

    def _nbuckets(self) -> Int:
        if self.agg == Aggregation.EXPLICIT_HISTOGRAM:
            return len(self.bounds) + 1
        return 0

    def _new_series(self, var attrs: List[KeyValue]) -> _Series:
        return _Series(
            attrs^, self._nbuckets(), self.max_size, self.max_scale, self.zero_threshold
        )

    def find(mut self, attrs: List[KeyValue], limit: Int) -> Int:
        return self.find_canon(_canonical(attrs), limit)

    def find_canon(mut self, var canon: List[KeyValue], limit: Int) -> Int:
        var key = _series_key(canon)
        var hit = self.index.get(key)
        if hit:
            return hit.value()
        if len(self.series) >= limit - 1 and limit > 0:
            var ov = List[KeyValue]()
            ov.append(KeyValue("otel.metric.overflow", AnyValue(True)))
            var okey = _series_key(ov)
            var oh = self.index.get(okey)
            if oh:
                return oh.value()
            self.series.append(self._new_series(ov^))
            self.index[okey] = len(self.series) - 1
            return len(self.series) - 1
        self.series.append(self._new_series(canon^))
        self.index[key] = len(self.series) - 1
        return len(self.series) - 1

    def is_observable(self) -> Bool:
        return self.kind >= InstrumentKind.OBSERVABLE_COUNTER

    def is_sum(self) -> Bool:
        return (
            self.kind == InstrumentKind.COUNTER
            or self.kind == InstrumentKind.UP_DOWN_COUNTER
            or self.kind == InstrumentKind.OBSERVABLE_COUNTER
            or self.kind == InstrumentKind.OBSERVABLE_UP_DOWN_COUNTER
        )


struct Counter(Copyable, Movable):
    var id: Int

    def __init__(out self, id: Int):
        self.id = id

    def add(
        self, mut p: MeterProvider, value: Int, attrs: List[KeyValue] = List[KeyValue]()
    ) -> Bool:
        """False (and ignored) if value is negative."""
        if value < 0:
            return False
        p._add(self.id, value, Float64(value), attrs)
        return True

    def add(
        self,
        mut p: MeterProvider,
        value: Float64,
        attrs: List[KeyValue] = List[KeyValue](),
    ) -> Bool:
        if not (value >= 0.0):
            return False
        p._add(self.id, Int(value), value, attrs)
        return True

    def add(
        self, mut p: MeterProvider, value: Int, attrs: List[KeyValue], ctx: SpanContext
    ) -> Bool:
        """Like `add`, with the span context an exemplar is linked to."""
        if value < 0:
            return False
        p._add(self.id, value, Float64(value), attrs, ctx)
        return True

    def add(
        self,
        mut p: MeterProvider,
        value: Float64,
        attrs: List[KeyValue],
        ctx: SpanContext,
    ) -> Bool:
        if not (value >= 0.0):
            return False
        p._add(self.id, Int(value), value, attrs, ctx)
        return True


struct UpDownCounter(Copyable, Movable):
    var id: Int

    def __init__(out self, id: Int):
        self.id = id

    def add(
        self, mut p: MeterProvider, value: Int, attrs: List[KeyValue] = List[KeyValue]()
    ):
        p._add(self.id, value, Float64(value), attrs)

    def add(
        self,
        mut p: MeterProvider,
        value: Float64,
        attrs: List[KeyValue] = List[KeyValue](),
    ):
        p._add(self.id, Int(value), value, attrs)

    def add(
        self, mut p: MeterProvider, value: Int, attrs: List[KeyValue], ctx: SpanContext
    ):
        p._add(self.id, value, Float64(value), attrs, ctx)

    def add(
        self,
        mut p: MeterProvider,
        value: Float64,
        attrs: List[KeyValue],
        ctx: SpanContext,
    ):
        p._add(self.id, Int(value), value, attrs, ctx)


struct Histogram(Copyable, Movable):
    var id: Int

    def __init__(out self, id: Int):
        self.id = id

    def record(
        self,
        mut p: MeterProvider,
        value: Float64,
        attrs: List[KeyValue] = List[KeyValue](),
    ):
        p._record_hist(self.id, value, attrs)

    def record(
        self,
        mut p: MeterProvider,
        value: Float64,
        attrs: List[KeyValue],
        ctx: SpanContext,
    ):
        p._record_hist(self.id, value, attrs, ctx)


struct Gauge(Copyable, Movable):
    var id: Int

    def __init__(out self, id: Int):
        self.id = id

    def record(
        self, mut p: MeterProvider, value: Int, attrs: List[KeyValue] = List[KeyValue]()
    ):
        p._set(self.id, value, Float64(value), attrs)

    def record(
        self,
        mut p: MeterProvider,
        value: Float64,
        attrs: List[KeyValue] = List[KeyValue](),
    ):
        p._set(self.id, Int(value), value, attrs)

    def record(
        self, mut p: MeterProvider, value: Int, attrs: List[KeyValue], ctx: SpanContext
    ):
        p._set(self.id, value, Float64(value), attrs, ctx)

    def record(
        self,
        mut p: MeterProvider,
        value: Float64,
        attrs: List[KeyValue],
        ctx: SpanContext,
    ):
        p._set(self.id, Int(value), value, attrs, ctx)


struct Observable(Copyable, Movable):
    """Handle for observable Counter/UpDownCounter/Gauge, used in callbacks."""

    var id: Int

    def __init__(out self, id: Int):
        self.id = id


struct _Obs(Copyable, Movable):
    var id: Int
    var ival: Int
    var dval: Float64
    var attrs: List[KeyValue]

    def __init__(
        out self, id: Int, ival: Int, dval: Float64, var attrs: List[KeyValue]
    ):
        self.id = id
        self.ival = ival
        self.dval = dval
        self.attrs = attrs^


struct Observer(Movable):
    """Passed to `ObserveCallbacks.observe`; collects observations."""

    var obs: List[_Obs]

    def __init__(out self):
        self.obs = List[_Obs]()

    def observe(
        mut self, inst: Observable, value: Int, attrs: List[KeyValue] = List[KeyValue]()
    ):
        self.obs.append(_Obs(inst.id, value, Float64(value), attrs.copy()))

    def observe(
        mut self,
        inst: Observable,
        value: Float64,
        attrs: List[KeyValue] = List[KeyValue](),
    ):
        self.obs.append(_Obs(inst.id, Int(value), value, attrs.copy()))


trait ObserveCallbacks(Deinitable, Movable):
    def observe(mut self, mut observer: Observer) raises:
        ...


struct NoCallbacks(ObserveCallbacks):
    def __init__(out self):
        pass

    def observe(mut self, mut observer: Observer) raises:
        pass


trait MetricExporter(Deinitable, Movable):
    def emit(mut self, var metric: Metric) raises:
        ...

    def flush(mut self) raises:
        ...

    def shutdown(mut self) raises:
        ...


struct Meter(Copyable, Movable):
    """Named scope handle that creates instruments in a MeterProvider."""

    var name: String
    var version: String

    def __init__(out self, name: String, version: String = ""):
        self.name = name
        self.version = version

    def counter(
        self,
        mut p: MeterProvider,
        name: String,
        unit: String = "",
        description: String = "",
        is_int: Bool = True,
    ) -> Counter:
        return Counter(
            p._create(
                name,
                unit,
                description,
                InstrumentKind.COUNTER,
                is_int,
                List[Float64](),
                self.name,
                self.version,
            )
        )

    def up_down_counter(
        self,
        mut p: MeterProvider,
        name: String,
        unit: String = "",
        description: String = "",
        is_int: Bool = True,
    ) -> UpDownCounter:
        return UpDownCounter(
            p._create(
                name,
                unit,
                description,
                InstrumentKind.UP_DOWN_COUNTER,
                is_int,
                List[Float64](),
                self.name,
                self.version,
            )
        )

    def histogram(
        self,
        mut p: MeterProvider,
        name: String,
        unit: String = "",
        description: String = "",
        var bounds: List[Float64] = default_histogram_bounds(),
    ) -> Histogram:
        return Histogram(
            p._create(
                name,
                unit,
                description,
                InstrumentKind.HISTOGRAM,
                False,
                bounds^,
                self.name,
                self.version,
            )
        )

    def gauge(
        self,
        mut p: MeterProvider,
        name: String,
        unit: String = "",
        description: String = "",
        is_int: Bool = False,
    ) -> Gauge:
        return Gauge(
            p._create(
                name,
                unit,
                description,
                InstrumentKind.GAUGE,
                is_int,
                List[Float64](),
                self.name,
                self.version,
            )
        )

    def observable_counter(
        self,
        mut p: MeterProvider,
        name: String,
        unit: String = "",
        description: String = "",
        is_int: Bool = True,
    ) -> Observable:
        return Observable(
            p._create(
                name,
                unit,
                description,
                InstrumentKind.OBSERVABLE_COUNTER,
                is_int,
                List[Float64](),
                self.name,
                self.version,
            )
        )

    def observable_up_down_counter(
        self,
        mut p: MeterProvider,
        name: String,
        unit: String = "",
        description: String = "",
        is_int: Bool = True,
    ) -> Observable:
        return Observable(
            p._create(
                name,
                unit,
                description,
                InstrumentKind.OBSERVABLE_UP_DOWN_COUNTER,
                is_int,
                List[Float64](),
                self.name,
                self.version,
            )
        )

    def observable_gauge(
        self,
        mut p: MeterProvider,
        name: String,
        unit: String = "",
        description: String = "",
        is_int: Bool = False,
    ) -> Observable:
        return Observable(
            p._create(
                name,
                unit,
                description,
                InstrumentKind.OBSERVABLE_GAUGE,
                is_int,
                List[Float64](),
                self.name,
                self.version,
            )
        )


struct MeterProvider(Movable):
    var insts: List[_Instrument]  # streams (one instrument can have several)
    var routes: List[List[Int]]  # instrument handle id -> stream indices
    var views: List[View]
    var temporality: List[Int]  # indexed by InstrumentKind
    var cardinality_limit: Int
    var exemplar_filter: Int
    var exemplar_size: Int
    var exemplar_seed: UInt64
    var ambient: SpanContext

    def __init__(out self, cardinality_limit: Int = 2000):
        self.insts = List[_Instrument]()
        self.routes = List[List[Int]]()
        self.views = List[View]()
        self.temporality = List[Int]()
        for _ in range(7):
            self.temporality.append(Temporality.CUMULATIVE)
        self.cardinality_limit = cardinality_limit
        self.exemplar_filter = ExemplarFilter.ALWAYS_OFF
        self.exemplar_size = 1
        self.exemplar_seed = 0x5EED
        self.ambient = SpanContext()

    def meter(self, name: String, version: String = "") -> Meter:
        return Meter(name, version)

    def set_temporality(mut self, instrument_kind: Int, temporality: Int):
        """Applies to instruments created afterwards. Gauges ignore it."""
        self.temporality[instrument_kind] = temporality

    def add_view(mut self, var view: View):
        """Register a view; it applies to instruments created afterwards."""
        self.views.append(view^)

    def enable_exemplars(
        mut self,
        filter: Int = ExemplarFilter.TRACE_BASED,
        size: Int = 1,
        seed: UInt64 = 0x5EED,
    ):
        """Opt in to exemplars. `filter` decides which measurements are
        offered (TRACE_BASED: only inside a sampled span). Number and
        exponential streams use a simple fixed-size reservoir of `size`;
        explicit histograms keep the latest measurement per bucket."""
        self.exemplar_filter = filter
        self.exemplar_size = size if size >= 1 else 1
        self.exemplar_seed = seed
        for i in range(len(self.insts)):
            self.insts[i].ex_size = (
                0 if filter == ExemplarFilter.ALWAYS_OFF else self.exemplar_size
            )
            self.insts[i].ex_seed = seed + UInt64(i) * 7919

    def set_span_context(mut self, ctx: SpanContext):
        """Span context (e.g. `tracer.current()`) that exemplars link to when a
        record call does not pass one. Set by value; clear with
        `clear_span_context`."""
        self.ambient = ctx.copy()

    def clear_span_context(mut self):
        self.ambient = SpanContext()

    def _stream(
        mut self,
        name: String,
        unit: String,
        description: String,
        kind: Int,
        is_int: Bool,
        var bounds: List[Float64],
        scope_name: String,
        scope_version: String,
        agg: Int,
    ) -> Int:
        var inst = _Instrument(
            name,
            description,
            unit,
            kind,
            is_int,
            self.temporality[kind],
            bounds^,
            now_unix_nano(),
            scope_name,
            scope_version,
        )
        inst.agg = agg
        if agg == Aggregation.SUM:
            inst.monotonic = (
                kind == InstrumentKind.COUNTER
                or kind == InstrumentKind.OBSERVABLE_COUNTER
                or kind == InstrumentKind.HISTOGRAM
            )
        if self.exemplar_filter != ExemplarFilter.ALWAYS_OFF:
            inst.ex_size = self.exemplar_size
        inst.ex_seed = self.exemplar_seed + UInt64(len(self.insts)) * 7919
        self.insts.append(inst^)
        return len(self.insts) - 1

    def _create(
        mut self,
        name: String,
        unit: String,
        description: String,
        kind: Int,
        is_int: Bool,
        var bounds: List[Float64],
        scope_name: String = "",
        scope_version: String = "",
    ) -> Int:
        var route = List[Int]()
        var matched = False
        for v in range(len(self.views)):
            if not self.views[v].matches(name, kind):
                continue
            matched = True
            var view = self.views[v].copy()
            if view.aggregation == Aggregation.DROP:
                continue
            var agg = view.aggregation
            if agg == Aggregation.DEFAULT:
                agg = _default_agg(kind)
            var b = bounds.copy()
            if agg == Aggregation.EXPLICIT_HISTOGRAM:
                if len(view.bounds) > 0:
                    b = view.bounds.copy()
                elif len(b) == 0:
                    b = default_histogram_bounds()
            var nm = name
            if view.name.byte_length() > 0 and not view.is_wildcard():
                nm = view.name
            var sid = self._stream(
                nm,
                view.unit if view.unit.byte_length() > 0 else unit,
                view.description if view.description.byte_length() > 0 else description,
                kind,
                is_int,
                b^,
                scope_name,
                scope_version,
                agg,
            )
            ref st = self.insts[sid]
            st.has_keep = view.has_attribute_keys
            st.keep = view.attribute_keys.copy()
            st.max_size = view.max_size
            st.max_scale = view.max_scale
            st.zero_threshold = view.zero_threshold
            route.append(sid)
        if not matched:
            route.append(
                self._stream(
                    name,
                    unit,
                    description,
                    kind,
                    is_int,
                    bounds^,
                    scope_name,
                    scope_version,
                    _default_agg(kind),
                )
            )
        self.routes.append(route^)
        return len(self.routes) - 1

    # modes of a measurement
    comptime _ADD = 0
    comptime _SET = 1
    comptime _REC = 2

    def _add(
        mut self,
        id: Int,
        iv: Int,
        dv: Float64,
        attrs: List[KeyValue],
        ctx: SpanContext = SpanContext(),
    ):
        self._apply(id, MeterProvider._ADD, iv, dv, attrs, ctx)

    def _set(
        mut self,
        id: Int,
        iv: Int,
        dv: Float64,
        attrs: List[KeyValue],
        ctx: SpanContext = SpanContext(),
    ):
        self._apply(id, MeterProvider._SET, iv, dv, attrs, ctx)

    def _record_hist(
        mut self,
        id: Int,
        v: Float64,
        attrs: List[KeyValue],
        ctx: SpanContext = SpanContext(),
    ):
        if v != v:
            return
        self._apply(id, MeterProvider._REC, Int(v), v, attrs, ctx)

    def _apply(
        mut self,
        id: Int,
        mode: Int,
        iv: Int,
        dv: Float64,
        attrs: List[KeyValue],
        ctx: SpanContext,
    ):
        var canon = _canonical(attrs)
        var route = self.routes[id].copy()
        for k in range(len(route)):
            self._apply_stream(route[k], mode, iv, dv, canon, ctx)

    def _apply_stream(
        mut self,
        sid: Int,
        mode: Int,
        iv: Int,
        dv: Float64,
        canon: List[KeyValue],
        ctx: SpanContext,
    ):
        var kept = List[KeyValue]()
        var filtered = List[KeyValue]()
        if self.insts[sid].has_keep:
            for i in range(len(canon)):
                var keep = False
                for j in range(len(self.insts[sid].keep)):
                    if self.insts[sid].keep[j] == canon[i].key:
                        keep = True
                        break
                if keep:
                    kept.append(canon[i].copy())
                else:
                    filtered.append(canon[i].copy())
        else:
            kept = canon.copy()
        var s = self.insts[sid].find_canon(kept^, self.cardinality_limit)
        var agg = self.insts[sid].agg
        var observable = self.insts[sid].is_observable()
        var bucket = 0
        ref ser = self.insts[sid].series[s]
        if agg == Aggregation.SUM:
            if mode == MeterProvider._SET and observable:
                ser.ival = iv
                ser.dval = dv
            else:
                ser.ival += iv
                ser.dval += dv
        elif agg == Aggregation.LAST_VALUE:
            ser.ival = iv
            ser.dval = dv
        elif agg == Aggregation.EXPLICIT_HISTOGRAM:
            if dv != dv:
                return
            var n = len(self.insts[sid].bounds)
            while bucket < n and dv > self.insts[sid].bounds[bucket]:
                bucket += 1
            ser.buckets[bucket] += 1
            if ser.count == 0:
                ser.min = dv
                ser.max = dv
            else:
                if dv < ser.min:
                    ser.min = dv
                if dv > ser.max:
                    ser.max = dv
            ser.count += 1
            ser.sum += dv
        else:
            ser.eh.record(dv)
        ser.touched = True
        if self.insts[sid].ex_size > 0 and not observable:
            self._offer(sid, s, iv, dv, bucket, filtered^, ctx)

    def _offer(
        mut self,
        sid: Int,
        s: Int,
        iv: Int,
        dv: Float64,
        bucket: Int,
        var filtered: List[KeyValue],
        ctx: SpanContext,
    ):
        var c = ctx.copy()
        if not c.is_valid():
            c = self.ambient.copy()
        var pass_ = self.exemplar_filter == ExemplarFilter.ALWAYS_ON
        if self.exemplar_filter == ExemplarFilter.TRACE_BASED:
            pass_ = c.is_valid() and (c.trace_flags & 1) != 0
        if not pass_:
            return
        var e: Exemplar
        if self.insts[sid].is_int:
            e = Exemplar(iv, now_unix_nano())
        else:
            e = Exemplar(dv, now_unix_nano())
        if c.is_valid():
            e.trace_id = c.trace_id.copy()
            e.span_id = c.span_id.copy()
        e.filtered_attributes = filtered^
        ref ser = self.insts[sid].series[s]
        if not ser.res.configured():
            var aligned = self.insts[sid].agg == Aggregation.EXPLICIT_HISTOGRAM
            var size = (
                len(self.insts[sid].bounds) + 1 if aligned else self.insts[sid].ex_size
            )
            ser.res.configure(aligned, size, self.insts[sid].ex_seed + UInt64(s))
        ser.res.offer(e^, bucket)

    def collect(mut self) raises -> List[Metric]:
        var cb = NoCallbacks()
        return self.collect(cb, now_unix_nano())

    def collect_at(mut self, now: UInt64) raises -> List[Metric]:
        """Collect without callbacks at an explicit timestamp."""
        var cb = NoCallbacks()
        return self.collect(cb, now)

    def collect[
        C: ObserveCallbacks
    ](mut self, mut cb: C, now: UInt64 = 0) raises -> List[Metric]:
        """Run observable callbacks, then aggregate every instrument."""
        var t = now if now != 0 else now_unix_nano()
        var observer = Observer()
        cb.observe(observer)
        for k in range(len(observer.obs)):
            var o = observer.obs[k].copy()
            if o.id < 0 or o.id >= len(self.routes):
                continue
            var rt = self.routes[o.id].copy()
            if len(rt) == 0 or not self.insts[rt[0]].is_observable():
                continue
            self._set(o.id, o.ival, o.dval, o.attrs)
        var out = List[Metric]()
        for i in range(len(self.insts)):
            var m = self._collect_one(i, t)
            if m.point_count() > 0:
                out.append(m^)
        return out^

    def _collect_one(mut self, i: Int, now: UInt64) -> Metric:
        var inst = self.insts[i].copy()  # read-only view for metadata
        var delta = inst.temporality == Temporality.DELTA
        var start = inst.last_collect if delta else inst.created
        var m: Metric
        if inst.agg == Aggregation.EXPLICIT_HISTOGRAM:
            m = Metric.histogram(inst.name, inst.temporality)
        elif inst.agg == Aggregation.EXPONENTIAL_HISTOGRAM:
            m = Metric.exp_histogram(inst.name, inst.temporality)
        elif inst.agg == Aggregation.SUM:
            m = Metric.sum(inst.name, inst.temporality, inst.monotonic)
        else:
            m = Metric.gauge(inst.name)
        m.description = inst.description
        m.unit = inst.unit
        m.scope = Scope(inst.scope_name, inst.scope_version)
        m.has_scope = True
        var is_gauge = m.kind == MetricKind.GAUGE
        var observable = inst.is_observable()
        for s in range(len(self.insts[i].series)):
            ref ser = self.insts[i].series[s]
            # which series are emitted
            var emit = ser.touched
            if not delta and not observable:
                emit = True
            if is_gauge and not delta and not observable:
                emit = True
            if observable:
                emit = ser.touched
            if not emit:
                continue
            if m.kind == MetricKind.HISTOGRAM:
                var p = HistogramDataPoint(now)
                p.start_time_unix_nano = start
                p.count = ser.count
                p.sum = ser.sum
                p.bucket_counts = ser.buckets.copy()
                p.explicit_bounds = inst.bounds.copy()
                p.has_min = True
                p.min = ser.min
                p.has_max = True
                p.max = ser.max
                p.attributes = ser.attrs.copy()
                p.exemplars = ser.res.take()
                m.histogram_points.append(p^)
                continue
            if m.kind == MetricKind.EXP_HISTOGRAM:
                var ep = ser.eh.to_point(now)
                ep.start_time_unix_nano = start
                ep.attributes = ser.attrs.copy()
                ep.exemplars = ser.res.take()
                m.exp_histogram_points.append(ep^)
                continue
            var iv = ser.ival
            var dv = ser.dval
            if delta and observable and not is_gauge:
                iv = ser.ival - ser.prev_i
                dv = ser.dval - ser.prev_d
                ser.prev_i = ser.ival
                ser.prev_d = ser.dval
            var p: NumberDataPoint
            if inst.is_int:
                p = NumberDataPoint(iv, now)
            else:
                p = NumberDataPoint(dv, now)
            p.start_time_unix_nano = 0 if is_gauge else start
            p.attributes = ser.attrs.copy()
            p.exemplars = ser.res.take()
            m.number_points.append(p^)
        # post-collect state
        if delta and not observable:
            self.insts[i].series = List[_Series]()
            self.insts[i].index = Dict[String, Int]()
        else:
            for s in range(len(self.insts[i].series)):
                self.insts[i].series[s].touched = False
        self.insts[i].last_collect = now
        return m^


struct MetricReader[E: MetricExporter, C: ObserveCallbacks](Movable):
    var exporter: Self.E
    var callbacks: Self.C
    var interval_nanos: UInt64
    var last_collect: UInt64
    var is_shutdown: Bool

    def __init__(
        out self,
        var exporter: Self.E,
        var callbacks: Self.C,
        interval_nanos: UInt64 = 60_000_000_000,
    ):
        self.exporter = exporter^
        self.callbacks = callbacks^
        self.interval_nanos = interval_nanos
        self.last_collect = now_unix_nano()
        self.is_shutdown = False

    def force_flush(mut self, mut p: MeterProvider, now: UInt64 = 0) raises:
        if self.is_shutdown:
            return
        var t = now if now != 0 else now_unix_nano()
        var ms = p.collect(self.callbacks, t)
        for i in range(len(ms)):
            self.exporter.emit(ms[i].copy())
        self.exporter.flush()
        self.last_collect = t

    def maybe_collect(mut self, mut p: MeterProvider, now: UInt64 = 0) raises -> Bool:
        """Collect and export if `interval_nanos` elapsed since the last one."""
        var t = now if now != 0 else now_unix_nano()
        if self.is_shutdown or t - self.last_collect < self.interval_nanos:
            return False
        self.force_flush(p, t)
        return True

    def shutdown(mut self, mut p: MeterProvider) raises:
        if self.is_shutdown:
            return
        self.force_flush(p)
        self.is_shutdown = True
        self.exporter.shutdown()
