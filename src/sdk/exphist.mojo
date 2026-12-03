"""Base-2 exponential histogram aggregation (SDK-EXPH-*).

Bucket `i` at scale `s` covers `(base^i, base^(i+1)]`, `base = 2^(2^-s)`
(lower bound exclusive, upper inclusive). Scale <= 0 maps with exponent bit
extraction (`index = ieee_exponent [-1 for exact powers of two] >> -scale`);
scale > 0 uses the logarithm mapping `ceil(ln(v) * 2^s / ln 2) - 1` with the
exact-power-of-two special case of the OpenTelemetry metrics SDK spec. When the
span of non-empty bucket indices would exceed `max_size`, the scale is reduced
(adjacent buckets merge; both signs share one scale). NaN and +-Inf are ignored.
"""

from std.math import log, ceil, ldexp, isnan, isinf
from mojo_otel.sdk.metrics import ExpHistogramDataPoint

comptime MIN_SCALE = -10
comptime MAX_SCALE = 20
comptime _LN2 = 0.6931471805599453
comptime _MANT_MASK: UInt64 = 0x000FFFFFFFFFFFFF


def exp_map_to_index(v: Float64, scale: Int) -> Int:
    """Bucket index of the finite value `v > 0` at `scale`."""
    var bits = v.to_bits[DType.uint64]()
    var bexp = Int((bits >> 52) & 0x7FF)
    var adj = 0
    if bexp == 0:  # subnormal: scale by 2^54 (exact) to normalise
        bits = (v * 18014398509481984.0).to_bits[DType.uint64]()
        bexp = Int((bits >> 52) & 0x7FF)
        adj = -54
    var e = bexp - 1023 + adj
    var pow2 = (bits & _MANT_MASK) == 0
    if scale <= 0:
        var i = e - 1 if pow2 else e
        return i >> (-scale)
    if pow2:
        return (e << scale) - 1
    var sf = ldexp(Float64(1.0), Int32(scale)) / _LN2
    return Int(ceil(log(v) * sf)) - 1


struct ExpHistState(Copyable, Movable):
    """Aggregation state of one exponential histogram series."""

    var max_size: Int
    var max_scale: Int
    var scale: Int
    var zero_threshold: Float64
    var count: UInt64
    var zero_count: UInt64
    var sum: Float64
    var min: Float64
    var max: Float64
    var pos_offset: Int
    var pos: List[UInt64]
    var neg_offset: Int
    var neg: List[UInt64]

    def __init__(
        out self,
        max_size: Int = 160,
        max_scale: Int = 20,
        zero_threshold: Float64 = 0.0,
    ):
        self.max_size = max_size if max_size >= 1 else 1
        self.max_scale = max_scale
        if self.max_scale > MAX_SCALE:
            self.max_scale = MAX_SCALE
        if self.max_scale < MIN_SCALE:
            self.max_scale = MIN_SCALE
        self.scale = self.max_scale
        self.zero_threshold = zero_threshold if zero_threshold > 0.0 else 0.0
        self.count = 0
        self.zero_count = 0
        self.sum = 0.0
        self.min = 0.0
        self.max = 0.0
        self.pos_offset = 0
        self.pos = List[UInt64]()
        self.neg_offset = 0
        self.neg = List[UInt64]()

    def record(mut self, v: Float64):
        if isnan(v) or isinf(v):
            return
        if self.count == 0:
            self.min = v
            self.max = v
        else:
            if v < self.min:
                self.min = v
            if v > self.max:
                self.max = v
        self.count += 1
        self.sum += v
        var a = v if v >= 0.0 else -v
        if a <= self.zero_threshold:
            self.zero_count += 1
            return
        self._insert(v < 0.0, exp_map_to_index(a, self.scale))

    def _insert(mut self, negative: Bool, idx_in: Int):
        var idx = idx_in
        var n = len(self.neg) if negative else len(self.pos)
        if n > 0:
            var lo = self.neg_offset if negative else self.pos_offset
            var hi = lo + n - 1
            if idx >= lo and idx <= hi:
                if negative:
                    self.neg[idx - lo] += 1
                else:
                    self.pos[idx - lo] += 1
                return
            var nlo = lo if lo < idx else idx
            var nhi = hi if hi > idx else idx
            var change = 0
            while nhi - nlo >= self.max_size and self.scale - change > MIN_SCALE:
                nlo = nlo >> 1
                nhi = nhi >> 1
                change += 1
            if change > 0:
                self._downscale(change)
                idx = idx >> change
        if negative:
            _add_at(self.neg_offset, self.neg, idx)
        else:
            _add_at(self.pos_offset, self.pos, idx)

    def _downscale(mut self, change: Int):
        _merge(self.pos_offset, self.pos, change)
        _merge(self.neg_offset, self.neg, change)
        self.scale -= change

    def to_point(self, now: UInt64) -> ExpHistogramDataPoint:
        var p = ExpHistogramDataPoint(now)
        p.count = self.count
        p.sum = self.sum
        p.scale = self.scale
        p.zero_count = self.zero_count
        p.zero_threshold = self.zero_threshold
        if len(self.pos) > 0:
            p.positive.offset = self.pos_offset
            p.positive.bucket_counts = self.pos.copy()
        if len(self.neg) > 0:
            p.negative.offset = self.neg_offset
            p.negative.bucket_counts = self.neg.copy()
        p.has_min = self.count > 0
        p.min = self.min
        p.has_max = self.count > 0
        p.max = self.max
        return p^


def _add_at(mut offset: Int, mut counts: List[UInt64], idx: Int):
    """Count one value at `idx`, growing the dense window as needed."""
    if len(counts) == 0:
        offset = idx
        counts.append(1)
        return
    var hi = offset + len(counts) - 1
    if idx < offset:
        var grow = offset - idx
        var out = List[UInt64]()
        for _ in range(grow):
            out.append(0)
        for i in range(len(counts)):
            out.append(counts[i])
        counts = out^
        offset = idx
    else:
        while hi < idx:
            counts.append(0)
            hi += 1
    counts[idx - offset] += 1


def _merge(mut offset: Int, mut counts: List[UInt64], change: Int):
    """Merge buckets for a scale reduction of `change`."""
    var n = len(counts)
    if n == 0:
        return
    var noff = offset >> change
    var nlen = ((offset + n - 1) >> change) - noff + 1
    var out = List[UInt64]()
    for _ in range(nlen):
        out.append(0)
    for i in range(n):
        out[((offset + i) >> change) - noff] += counts[i]
    counts = out^
    offset = noff
