"""Same value stream as `expref.gen` in tests/pyref/expref.py (exact floats)."""

from std.math import ldexp


struct SplitMix(Movable):
    var s: UInt64

    def __init__(out self, seed: UInt64):
        self.s = seed

    def next(mut self) -> UInt64:
        self.s += 0x9E3779B97F4A7C15
        var z = self.s
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) * 0x94D049BB133111EB
        return z ^ (z >> 31)


def gen(seed: Int, n: Int, emin: Int, ecount: Int) -> List[Float64]:
    var r = SplitMix(UInt64(seed))
    var out = List[Float64]()
    for _ in range(n):
        var a = r.next()
        var b = r.next()
        var c = r.next()
        if a % 16 == 0:
            out.append(0.0)
            continue
        var m = 1.0 + Float64(b >> 12) / 4503599627370496.0
        var v = ldexp(m, Int32(emin + Int((c >> 1) % UInt64(ecount))))
        out.append(-v if (c & 1) == 1 else v)
    return out^
