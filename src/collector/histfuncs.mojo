"""Histogram math for the transform processor metric editors convert_exponential_histogram_to_histogram,
extract_percentile_metric and merge_histogram_buckets (contrib v0.166.0: pkg/expohisto/conversion,
pkg/expohisto/mapping and processor/transformprocessor/internal/metrics)."""

from std.math import ceil, exp, inf, isinf, isnan, log
from std.memory import bitcast

from mojo_otel.collector.ottlfuncs import splitmix64
from mojo_otel.sdk.logger import now_unix_nano

comptime _LN2 = 0.6931471805599453
comptime _MAX_F64 = 1.7976931348623157e308
comptime _MIN_VALUE = 2.2250738585072014e-308


def pow2i(k: Int) -> Float64:
    """math.Ldexp(1, k) for k in [-1074, 1023]."""
    if k >= -1022:
        return bitcast[DType.float64](UInt64(k + 1023) << 52)
    return bitcast[DType.float64](UInt64(1) << UInt64(k + 1074))


# ---------------------------------------------------------------- bucket boundaries (mapping package)

comptime B_OK = 0
comptime B_OVERFLOW = 1
comptime B_UNDERFLOW = 2


def lower_boundary(scale: Int, index: Int) -> Tuple[Float64, Int]:
    """(boundary, status): the mapping's LowerBoundary for scale in [-10, 20]."""
    if scale <= 0:
        var shift = -scale
        var mn = (-1022) // (1 << shift)
        if shift < 2:
            mn -= 1
        var mx = 1023 // (1 << shift)
        if index < mn:
            return (0.0, B_UNDERFLOW)
        if index > mx:
            return (0.0, B_OVERFLOW)
        return (pow2i(index * (1 << shift)), B_OK)
    var inv = _LN2 / Float64(1 << scale)
    var maxi = ((1023 + 1) << scale) - 1
    if index >= maxi:
        if index == maxi:
            return (2.0 * exp(Float64(index - (1 << scale)) * inv), B_OK)
        return (0.0, B_OVERFLOW)
    var mini = (-1022) * (1 << scale)
    if index <= mini:
        if index == mini:
            return (_MIN_VALUE, B_OK)
        if index == mini - 1:
            return (exp(Float64(index + (1 << scale)) * inv) / 2.0, B_OK)
        return (0.0, B_UNDERFLOW)
    return (exp(Float64(index) * inv), B_OK)


def _bucket_boundary(scale: Int, index: Int, allow_overflow: Bool) raises -> Float64:
    var r = lower_boundary(scale, index)
    if allow_overflow and r[1] == B_OVERFLOW:
        return _MAX_F64
    if r[1] != B_OK:
        raise Error(
            "bucket boundary index "
            + String(index)
            + ": "
            + ("overflow" if r[1] == B_OVERFLOW else "underflow")
        )
    return r[0]


# ---------------------------------------------------------------- exponential to explicit (conversion package)


def _explicit_upper(bounds: List[Float64], bucket: Int) -> Float64:
    if bucket == len(bounds):
        return inf[DType.float64]()
    return bounds[bucket]


def _add_bucket(mut output: List[UInt64], bucket: Int, count: UInt64) raises:
    var s = output[bucket] + count
    if s < output[bucket]:
        raise Error("explicit histogram bucket " + String(bucket) + " count overflow")
    output[bucket] = s


def _distribute_point(
    mut output: List[UInt64],
    bounds: List[Float64],
    mut dest: Int,
    value: Float64,
    count: UInt64,
) raises:
    while dest < len(bounds) and value > bounds[dest]:
        dest += 1
    _add_bucket(output, dest, count)


def _mul64_high(a: UInt64, b: UInt64) -> UInt64:
    var m = UInt64(0xFFFFFFFF)
    var a0 = a & m
    var a1 = a >> 32
    var b0 = b & m
    var b1 = b >> 32
    var p00 = a0 * b0
    var p01 = a0 * b1
    var p10 = a1 * b0
    var p11 = a1 * b1
    var mid = (p00 >> 32) + (p01 & m) + (p10 & m)
    return p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32)


def _rounded_prefix(
    count: UInt64, cumulative: Float64, rounding_offset: UInt64
) -> UInt64:
    if cumulative <= 0.0:
        return 0
    if cumulative >= 1.0:
        return count
    var scaled = cumulative * 18446744073709551616.0  # Ldexp(cumulative, 64)
    var fraction = UInt64(0xFFFFFFFFFFFFFFFF)
    if scaled < 18446744073709551616.0:
        fraction = UInt64(scaled)
    var high = _mul64_high(count, fraction)
    var low = count * fraction
    var lo2 = low + rounding_offset
    var carry = lo2 < low
    if carry and high != UInt64(0xFFFFFFFFFFFFFFFF):
        high += 1
    return high if high < count else count


def _distribute_weighted(
    mut output: List[UInt64],
    bounds: List[Float64],
    mut dest: Int,
    lower: Float64,
    upper: Float64,
    count: UInt64,
    randomized: Bool,
) raises:
    var total = upper - lower
    if not (total > 0.0) or isinf(total) or isnan(total):
        raise Error("cannot distribute bucket interval")
    while dest < len(bounds) and lower >= bounds[dest]:
        dest += 1
    var dest_upper = _explicit_upper(bounds, dest)
    if upper <= dest_upper:
        _add_bucket(output, dest, count)
        return
    var rounding_offset = UInt64(0xFFFFFFFFFFFFFFFF)
    if randomized:
        rounding_offset = splitmix64(UInt64(now_unix_nano()) + UInt64(len(output)))
    var allocated = UInt64(0)
    var cumulative = Float64(0)
    var overlap_lower = lower
    while True:
        var overlap_upper = upper if upper < dest_upper else dest_upper
        var nxt = UInt64(0)
        if overlap_upper == upper:
            nxt = count
        else:
            cumulative += (overlap_upper - overlap_lower) / total
            nxt = _rounded_prefix(count, cumulative, rounding_offset)
            if nxt < allocated:
                nxt = allocated
        _add_bucket(output, dest, nxt - allocated)
        if overlap_upper == upper:
            return
        allocated = nxt
        overlap_lower = overlap_upper
        dest += 1
        dest_upper = _explicit_upper(bounds, dest)


def _distribute(
    mut output: List[UInt64],
    bounds: List[Float64],
    mut dest: Int,
    lower: Float64,
    upper: Float64,
    count: UInt64,
    dist: String,
) raises:
    if lower > upper:
        raise Error("invalid bucket interval")
    if lower == upper:
        _distribute_point(output, bounds, dest, lower, count)
        return
    if dist == "upper":
        _distribute_point(output, bounds, dest, upper, count)
    elif dist == "midpoint":
        _distribute_point(output, bounds, dest, lower / 2.0 + upper / 2.0, count)
    elif dist == "uniform":
        _distribute_weighted(output, bounds, dest, lower, upper, count, False)
    else:
        _distribute_weighted(output, bounds, dest, lower, upper, count, True)


def _distribute_buckets(
    scale: Int,
    mut output: List[UInt64],
    bounds: List[Float64],
    offset: Int,
    counts: List[UInt64],
    dist: String,
    negative: Bool,
) raises:
    if len(counts) == 0:
        return
    var dest = 0
    var position = 0
    var step = 1
    var boundary_index = offset
    if negative:
        position = len(counts) - 1
        step = -1
        boundary_index += len(counts)
    var boundary = _bucket_boundary(scale, boundary_index, negative)
    var remaining = len(counts)
    while remaining > 0:
        var next_index = boundary_index + step
        var nxt = _bucket_boundary(scale, next_index, (not negative) and remaining == 1)
        var lower = boundary
        var upper = nxt
        if negative:
            lower = -boundary
            upper = -nxt
        if counts[position] != 0:
            _distribute(output, bounds, dest, lower, upper, counts[position], dist)
        position += step
        boundary_index = next_index
        boundary = nxt
        remaining -= 1


def validate_explicit_args(dist: String, bounds: List[Float64]) raises:
    if len(bounds) == 0:
        raise Error("explicit bounds cannot be empty")
    for i in range(len(bounds)):
        if isnan(bounds[i]):
            raise Error("explicit bound " + String(i) + " is NaN")
        if i != 0 and bounds[i] <= bounds[i - 1]:
            raise Error(
                "explicit bounds are not strictly increasing at index " + String(i)
            )
    if (
        dist != "upper"
        and dist != "midpoint"
        and dist != "uniform"
        and dist != "random"
    ):
        raise Error("invalid distribution " + dist)


def exp_to_explicit(
    count: UInt64,
    scale: Int,
    zero_threshold: Float64,
    zero_count: UInt64,
    pos_offset: Int,
    pos_counts: List[UInt64],
    neg_offset: Int,
    neg_counts: List[UInt64],
    bounds: List[Float64],
    dist: String,
) raises -> List[UInt64]:
    validate_explicit_args(dist, bounds)
    if isnan(zero_threshold) or isinf(zero_threshold) or zero_threshold < 0.0:
        raise Error("invalid zero threshold")
    if scale < -10 or scale > 20:
        raise Error("invalid exponential histogram scale " + String(scale))
    var total = zero_count
    for i in range(len(neg_counts)):
        var s = total + neg_counts[i]
        if s < total:
            raise Error("source histogram bucket count overflow")
        total = s
    for i in range(len(pos_counts)):
        var s = total + pos_counts[i]
        if s < total:
            raise Error("source histogram bucket count overflow")
        total = s
    if total != count:
        raise Error(
            "source histogram count "
            + String(count)
            + " does not match bucket count "
            + String(total)
        )
    var output = List[UInt64](length=len(bounds) + 1, fill=0)
    if zero_count != 0:
        var dest = 0
        _distribute(
            output, bounds, dest, -zero_threshold, zero_threshold, zero_count, dist
        )
    _distribute_buckets(scale, output, bounds, neg_offset, neg_counts, dist, True)
    _distribute_buckets(scale, output, bounds, pos_offset, pos_counts, dist, False)
    return output^


# ---------------------------------------------------------------- percentiles

comptime P_SKIP = 1


def _interp_linear(lo: Float64, hi: Float64, ratio: Float64) raises -> Float64:
    if ratio < 0.0 or ratio > 1.0:
        raise Error("linear interpolation: invalid ratio")
    return lo + ratio * (hi - lo)


def _go_log2(x: Float64) -> Float64:
    """math.Log2: Frexp, then Log(frac) / Ln2 + exp."""
    var bits = bitcast[DType.uint64](x)
    var e = Int((bits >> 52) & 0x7FF) - 1022
    var frac = bitcast[DType.float64](
        (bits & ~(UInt64(0x7FF) << 52)) | (UInt64(1022) << 52)
    )
    if frac == 0.5:
        return Float64(e - 1)
    return log(frac) * (1.0 / _LN2) + Float64(e)


def _interp_log(lo: Float64, hi: Float64, ratio: Float64) raises -> Float64:
    if ratio < 0.0 or ratio > 1.0:
        raise Error("logarithmic interpolation: invalid ratio")
    if lo <= 0.0 or hi <= 0.0:
        raise Error("logarithmic interpolation: bounds must be positive")
    var l0 = _go_log2(lo)
    var l1 = _go_log2(hi)
    return exp((l0 + (l1 - l0) * ratio) * _LN2)


def _target(count: UInt64, percentile: Float64) -> UInt64:
    return UInt64(ceil(Float64(count) * (percentile / 100.0)))


def histogram_percentile(
    count: UInt64,
    counts: List[UInt64],
    bounds: List[Float64],
    has_min: Bool,
    mn: Float64,
    has_max: Bool,
    mx: Float64,
    percentile: Float64,
) raises -> Optional[Float64]:
    """None when the data point is skipped."""
    if count == 0 or len(counts) == 0:
        return None
    var target = _target(count, percentile)
    if len(counts) != len(bounds) + 1:
        raise Error(
            "calculating histogram percentile: malformed data: bucketCounts length !="
            " explicitBounds length + 1"
        )
    if len(counts) == 1 and len(bounds) == 0:
        if not has_min or not has_max:
            return None
        return _interp_linear(mn, mx, Float64(target) / Float64(counts[0]))
    var cumulative = UInt64(0)
    for i in range(len(counts)):
        var prev = cumulative
        cumulative += counts[i]
        if cumulative >= target:
            var lower = Float64(0)
            var upper = Float64(0)
            if i == 0:
                upper = bounds[0]
                lower = 0.0
                if has_min and mn < upper:
                    lower = mn
                elif 0.0 > upper:
                    return upper
            else:
                lower = bounds[i - 1]
                if i < len(bounds):
                    upper = bounds[i]
                else:
                    if (not has_max) or mx <= lower:
                        return lower
                    upper = mx
            return _interp_linear(
                lower, upper, Float64(target - prev) / Float64(counts[i])
            )
    raise Error(
        "calculating histogram percentile: malformed data: cumulative count doesn't"
        " reach target count"
    )


def _exp_bound(index: Int, scale: Int) -> Float64:
    if scale <= 0:
        return pow2i(index * (1 << (-scale))) if index * (
            1 << (-scale)
        ) >= -1074 and index * (1 << (-scale)) <= 1023 else (
            0.0 if index < 0 else inf[DType.float64]()
        )
    return exp(Float64(index) * (_LN2 / Float64(1 << scale)))


def exp_histogram_percentile(
    count: UInt64,
    scale: Int,
    zero_count: UInt64,
    zero_threshold: Float64,
    pos_offset: Int,
    pos_counts: List[UInt64],
    neg_offset: Int,
    neg_counts: List[UInt64],
    percentile: Float64,
) raises -> Optional[Float64]:
    if count == 0 or (
        len(neg_counts) == 0 and len(pos_counts) == 0 and zero_count == 0
    ):
        return None
    var target = _target(count, percentile)
    var neg_total = UInt64(0)
    var i = len(neg_counts) - 1
    while i >= 0:
        var prev = neg_total
        neg_total += neg_counts[i]
        if neg_total >= target:
            var idx = neg_offset + i
            var abs_lo = _exp_bound(idx, scale)
            var abs_hi = _exp_bound(idx + 1, scale)
            if abs_lo >= abs_hi:
                raise Error(
                    "calculating exponential histogram percentile: malformed negative"
                    " bucket bounds"
                )
            var ratio = Float64(target - prev) / Float64(neg_counts[i])
            return -_interp_log(abs_lo, abs_hi, 1.0 - ratio)
        i -= 1
    var after_zero = neg_total + zero_count
    if after_zero >= target:
        var zl = -zero_threshold
        var zu = zero_threshold
        var has_neg = len(neg_counts) != 0
        var has_pos = len(pos_counts) != 0
        if (not has_neg) and has_pos:
            zl = 0.0
        elif (not has_pos) and has_neg:
            zu = 0.0
        return _interp_linear(zl, zu, Float64(target - neg_total) / Float64(zero_count))
    var cumulative = after_zero
    for j in range(len(pos_counts)):
        var prev = cumulative
        cumulative += pos_counts[j]
        if cumulative >= target:
            var idx = pos_offset + j
            var lo = _exp_bound(idx, scale)
            var hi = _exp_bound(idx + 1, scale)
            return _interp_log(lo, hi, Float64(target - prev) / Float64(pos_counts[j]))
    raise Error(
        "calculating exponential histogram percentile: malformed data: cumulative count"
        " doesn't reach target count"
    )


# ---------------------------------------------------------------- merge_histogram_buckets


def merge_by_bound(
    mut counts: List[UInt64], mut bounds: List[Float64], target: Float64
):
    if len(bounds) + 1 != len(counts):
        return
    if len(counts) == 1:
        return
    var ti = -1
    for i in range(len(bounds)):
        var d = bounds[i] - target
        if d < 0.0:
            d = -d
        if d < 1e-12:
            ti = i
            break
    if ti == -1:
        return
    counts[ti + 1] += counts[ti]
    var nb = List[Float64]()
    for i in range(len(bounds)):
        if i != ti:
            nb.append(bounds[i])
    var nc = List[UInt64]()
    for i in range(len(counts)):
        if i != ti:
            nc.append(counts[i])
    bounds = nb^
    counts = nc^


def limit_buckets(
    mut counts: List[UInt64], mut bounds: List[Float64], max_buckets: Int
):
    if len(bounds) + 1 != len(counts):
        return
    if len(counts) <= max_buckets or len(counts) <= 1:
        return
    for i in range(1, len(bounds)):
        if not (bounds[i] > bounds[i - 1]):
            return
    var divisor = (len(counts) - 1) // max_buckets + 1
    var nc = List[UInt64]()
    var i = 0
    while i < len(counts):
        var end = i + divisor
        if end > len(counts):
            end = len(counts)
        var c = UInt64(0)
        for j in range(i, end):
            c += counts[j]
        nc.append(c)
        i += divisor
    var nb = List[Float64]()
    var k = divisor - 1
    while k < len(bounds):
        nb.append(bounds[k])
        k += divisor
    bounds = nb^
    counts = nc^


# ---------------------------------------------------------------- set_semconv_span_name


def parse_semver(s: String) raises -> List[Int]:
    """Masterminds semver.NewVersion: [major, minor, patch, prerelease flag]."""
    var b = s.as_bytes()
    var n = len(b)
    var i = 0
    if i < n and b[i] == 118:  # leading v
        i += 1
    var parts = List[Int]()
    while len(parts) < 3:
        var st = i
        var v = 0
        while i < n and b[i] >= 48 and b[i] <= 57:
            v = v * 10 + Int(b[i] - 48)
            i += 1
            if v > 100000000:
                raise Error("invalid semantic version")
        if i == st:
            raise Error("invalid semantic version")
        parts.append(v)
        if i < n and b[i] == 46:
            i += 1
            if len(parts) == 3:
                raise Error("invalid semantic version")
            continue
        break
    while len(parts) < 3:
        parts.append(0)
    var pre = 0
    if i < n and b[i] == 45:
        pre = 1
        i += 1
        var st = i
        while i < n and b[i] != 43:
            var c = b[i]
            if not (
                (c >= 48 and c <= 57)
                or (c >= 65 and c <= 90)
                or (c >= 97 and c <= 122)
                or c == 45
                or c == 46
            ):
                raise Error("invalid semantic version")
            i += 1
        if i == st:
            raise Error("invalid semantic version")
    if i < n and b[i] == 43:
        i += 1
        var st = i
        while i < n:
            var c = b[i]
            if not (
                (c >= 48 and c <= 57)
                or (c >= 65 and c <= 90)
                or (c >= 97 and c <= 122)
                or c == 45
                or c == 46
            ):
                raise Error("invalid semantic version")
            i += 1
        if i == st:
            raise Error("invalid semantic version")
    if i != n:
        raise Error("invalid semantic version")
    parts.append(pre)
    return parts^


def semver_less(a: List[Int], b: List[Int]) -> Bool:
    """a < b (a prerelease sorts below the same release; two prereleases are not ordered here).
    """
    for i in range(3):
        if a[i] != b[i]:
            return a[i] < b[i]
    return a[3] == 1 and b[3] == 0
