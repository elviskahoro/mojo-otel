"""Minimal FlatBuffers builder (back-to-front, stored reversed in memory).

`buf` holds the bytes of the final buffer in reverse order; an "offset" is the
distance from the end of the final buffer (== len(buf) at the time of writing),
which is how the reference builders address objects. `finish` reverses it.
All integers are Int (64-bit); callers pass two's-complement values.
"""


struct FlatBuilder(Movable):
    var buf: List[UInt8]
    var minalign: Int
    var slots: List[Int]
    var table_start: Int

    def __init__(out self):
        self.buf = List[UInt8]()
        self.minalign = 1
        self.slots = List[Int]()
        self.table_start = 0

    def size(self) -> Int:
        return len(self.buf)

    def prep(mut self, size: Int, additional: Int):
        if size > self.minalign:
            self.minalign = size
        var pad = (size - ((len(self.buf) + additional) % size)) % size
        for _ in range(pad):
            self.buf.append(0)

    def _push(mut self, v: Int, n: Int):
        # Most significant byte first: the final reversal makes it little endian.
        var i = n - 1
        while i >= 0:
            self.buf.append(UInt8((v >> (8 * i)) & 0xFF))
            i -= 1

    def place(mut self, v: Int, n: Int):
        self.prep(n, 0)
        self._push(v, n)

    def place_uoffset(mut self, off: Int):
        self.prep(4, 0)
        self._push(len(self.buf) + 4 - off, 4)

    # ---- tables -------------------------------------------------------
    def start_table(mut self, nfields: Int):
        self.slots = List[Int]()
        for _ in range(nfields):
            self.slots.append(0)
        self.table_start = len(self.buf)

    def add_scalar(mut self, slot: Int, v: Int, n: Int, default: Int = 0):
        if v != default:
            self.place(v, n)
            self.slots[slot] = len(self.buf)

    def add_offset(mut self, slot: Int, off: Int):
        if off != 0:
            self.place_uoffset(off)
            self.slots[slot] = len(self.buf)

    def end_table(mut self) -> Int:
        var slots = self.slots.copy()
        var start = self.table_start
        self.prep(4, 0)
        self._push(0, 4)
        var obj = len(self.buf)
        var n = len(slots)
        var i = n - 1
        while i >= 0:
            var o = 0
            if slots[i] != 0:
                o = obj - slots[i]
            self.place(o, 2)
            i -= 1
        self.place(obj - start, 2)
        self.place((n + 2) * 2, 2)
        var vt = len(self.buf)
        var rel = vt - obj
        for k in range(4):
            self.buf[obj - 4 + k] = UInt8((rel >> (8 * (3 - k))) & 0xFF)
        return obj

    # ---- vectors / strings --------------------------------------------
    def start_vector(mut self, elem_size: Int, n: Int, alignment: Int):
        self.prep(4, elem_size * n)
        self.prep(alignment, elem_size * n)

    def end_vector(mut self, n: Int) -> Int:
        self.place(n, 4)
        return len(self.buf)

    def create_offset_vector(mut self, offs: List[Int]) -> Int:
        var n = len(offs)
        self.start_vector(4, n, 4)
        var i = n - 1
        while i >= 0:
            self.place_uoffset(offs[i])
            i -= 1
        return self.end_vector(n)

    def create_i32_vector(mut self, vals: List[Int]) -> Int:
        var n = len(vals)
        self.start_vector(4, n, 4)
        var i = n - 1
        while i >= 0:
            self.place(vals[i], 4)
            i -= 1
        return self.end_vector(n)

    def create_string(mut self, s: String) -> Int:
        var bytes = s.as_bytes()
        var n = len(bytes)
        self.prep(4, n + 1)
        self._push(0, 1)
        var i = n - 1
        while i >= 0:
            self.buf.append(bytes[i])
            i -= 1
        return self.end_vector(n)

    def finish(mut self, root: Int) -> List[UInt8]:
        self.prep(8, 4)
        self.place_uoffset(root)
        var out = List[UInt8]()
        var i = len(self.buf) - 1
        while i >= 0:
            out.append(self.buf[i])
            i -= 1
        return out^
