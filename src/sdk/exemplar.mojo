"""Exemplar filter and reservoirs for the Meter SDK (SDK-EXEM-*).

`ExemplarReservoir` is either a simple fixed-size reservoir (uniform sampling,
algorithm R, deterministic splitmix64 stream) or an aligned-bucket reservoir
(explicit histograms: the latest measurement of each bucket). One reservoir
lives in each series; `take` returns and resets it.
"""

from mojo_otel.sdk.metrics import Exemplar


struct ExemplarFilter:
    comptime ALWAYS_OFF = 0
    comptime ALWAYS_ON = 1
    comptime TRACE_BASED = 2  # only measurements inside a sampled span


struct ExemplarReservoir(Copyable, Movable):
    var aligned: Bool
    var items: List[Exemplar]
    var used: List[Bool]
    var seen: UInt64
    var rng: UInt64

    def __init__(out self):
        self.aligned = False
        self.items = List[Exemplar]()
        self.used = List[Bool]()
        self.seen = 0
        self.rng = 0

    def configured(self) -> Bool:
        return len(self.items) > 0

    def configure(mut self, aligned: Bool, size: Int, seed: UInt64):
        self.aligned = aligned
        self.items = List[Exemplar]()
        self.used = List[Bool]()
        for _ in range(size):
            self.items.append(Exemplar(time_unix_nano=0))
            self.used.append(False)
        self.seen = 0
        self.rng = seed

    def _next(mut self) -> UInt64:
        self.rng += 0x9E3779B97F4A7C15
        var z = self.rng
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) * 0x94D049BB133111EB
        return z ^ (z >> 31)

    def offer(mut self, var e: Exemplar, bucket: Int):
        """Offer a measurement (`bucket` is used by aligned reservoirs)."""
        var n = len(self.items)
        if n == 0:
            return
        if self.aligned:
            var b = bucket if bucket < n else n - 1
            self.items[b] = e^
            self.used[b] = True
            return
        self.seen += 1
        if Int(self.seen) <= n:
            self.items[Int(self.seen) - 1] = e^
            self.used[Int(self.seen) - 1] = True
            return
        var r = Int(self._next() % self.seen)
        if r < n:
            self.items[r] = e^
            self.used[r] = True

    def take(mut self) -> List[Exemplar]:
        var out = List[Exemplar]()
        for i in range(len(self.items)):
            if self.used[i]:
                out.append(self.items[i].copy())
                self.used[i] = False
        self.seen = 0
        return out^
