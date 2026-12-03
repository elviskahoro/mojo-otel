"""Independent reference for the exponential histogram (SDK-EXPH-*).

Exact mapping with `decimal`: bucket i at scale s holds v iff
2^(i*2^-s) < v <= 2^((i+1)*2^-s), i.e. i = ceil(log2(v) * 2^s) - 1, with exact
integer logs for powers of two. The final scale is the largest s <= max_scale
(>= -10) at which both signs span at most max_size buckets, which is what the
incremental scale-reduction algorithm converges to. `gen()` produces exactly
representable values from a splitmix64 stream (same generator in the Mojo
test)."""
import math
from decimal import Decimal, getcontext, ROUND_CEILING

getcontext().prec = 60
M64 = (1 << 64) - 1
LN2 = Decimal(2).ln()
MIN_SCALE = -10


class Rng:
    def __init__(self, seed): self.s = seed & M64

    def next(self):
        self.s = (self.s + 0x9E3779B97F4A7C15) & M64
        z = self.s
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & M64
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & M64
        return z ^ (z >> 31)


def gen(seed, n, emin, ecount, zero_every=16):
    """Value = +-(1 + r/2^52) * 2^e, e in [emin, emin+ecount); every
    `zero_every`-th draw (by random) is exactly 0."""
    r = Rng(seed)
    out = []
    for _ in range(n):
        a, b, c = r.next(), r.next(), r.next()
        if zero_every and a % zero_every == 0:
            out.append(0.0)
            continue
        m = 1.0 + (b >> 12) / 4503599627370496.0
        v = math.ldexp(m, emin + (c >> 1) % ecount)
        out.append(-v if (c & 1) else v)
    return out


def log2_exact(v):
    m, e = math.frexp(v)
    if m == 0.5:
        return Decimal(e - 1)
    return Decimal(v).ln() / LN2


def index(l2, scale):
    x = l2 * (Decimal(2) ** scale)
    return int(x.to_integral_value(rounding=ROUND_CEILING)) - 1


def reference(values, max_size, max_scale, zero_threshold=0.0):
    pos, neg, zero = [], [], 0
    cnt, tot, mn, mx = 0, 0.0, None, None
    for v in values:
        if v != v or v in (math.inf, -math.inf):
            continue
        cnt += 1
        tot += v
        mn = v if mn is None or v < mn else mn
        mx = v if mx is None or v > mx else mx
        a = abs(v)
        if a <= zero_threshold:
            zero += 1
        else:
            (neg if v < 0 else pos).append(log2_exact(a))
    scale = max_scale
    while True:
        idx = {}
        ok = True
        for name, ls in (("p", pos), ("n", neg)):
            ix = [index(l, scale) for l in ls]
            idx[name] = ix
            if ix and max(ix) - min(ix) + 1 > max_size:
                ok = False
        if ok or scale <= MIN_SCALE:
            break
        scale -= 1

    def buckets(ix):
        if not ix:
            return 0, []
        lo = min(ix)
        c = [0] * (max(ix) - lo + 1)
        for i in ix: c[i - lo] += 1
        return lo, c

    po, pc = buckets(idx["p"])
    no, nc = buckets(idx["n"])
    return dict(scale=scale, zero=zero, count=cnt, sum=tot, min=mn, max=mx,
                pos_offset=po, pos=pc, neg_offset=no, neg=nc)


# Cases shared by the unit test and the Collector e2e: name -> params.
CASES = {
    "wide":   dict(seed=1, n=4000, emin=-40, ecount=80, max_size=160, max_scale=20, zt=0.0),
    "tiny":   dict(seed=2, n=1500, emin=-8, ecount=16, max_size=4, max_scale=3, zt=0.0),
    "narrow": dict(seed=3, n=800, emin=3, ecount=1, max_size=160, max_scale=20, zt=0.0),
    "zthr":   dict(seed=4, n=2000, emin=-20, ecount=30, max_size=64, max_scale=10, zt=0.001),
    "huge":   dict(seed=5, n=3000, emin=-900, ecount=1800, max_size=20, max_scale=20, zt=0.0),
}


def case(name):
    c = CASES[name]
    vals = gen(c["seed"], c["n"], c["emin"], c["ecount"])
    return vals, reference(vals, c["max_size"], c["max_scale"], c["zt"])


def compare(name, got, ref):
    """Raise AssertionError on any difference (sum with 1e-9 relative slack)."""
    for k in ("scale", "zero", "count", "pos_offset", "pos", "neg_offset", "neg", "min", "max"):
        assert got[k] == ref[k], (name, k, got[k], ref[k])
    assert math.isclose(got["sum"], ref["sum"], rel_tol=1e-9, abs_tol=1e-9), (name, got["sum"], ref["sum"])
