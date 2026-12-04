"""Dictionary-encoded Utf8/Binary column builder."""

from std.collections import Dict

from .column import ArrayBuilder, Column


struct DictValues(Copyable, Movable):
    """Dictionary contents handed to a RecordBatchBuilder. `replace` forces the
    stream writer to emit a full replacement instead of a delta."""

    var id: Int
    var is_string: Bool
    var values: List[List[UInt8]]
    var replace: Bool
    var fixed_width: Int  # > 0: fixed-width values (FixedSizeBinary or Int), else varlen
    # `values` holds dictionary entries [offset, offset + len(values)); entries
    # before `offset` were already sent in this stream (cheap delta batches:
    # a full (re)send needs offset == 0).
    var offset: Int

    def __init__(out self, id: Int, is_string: Bool, fixed_width: Int = 0):
        self.id = id
        self.is_string = is_string
        self.values = List[List[UInt8]]()
        self.replace = False
        self.fixed_width = fixed_width
        self.offset = 0

    @staticmethod
    def integer(id: Int, value_bits: Int) -> DictValues:
        """Integer dictionary (Int8..Int64 / UInt*): values are little-endian
        `value_bits // 8` byte entries, laid out like a fixed-width column."""
        return DictValues(id, False, value_bits // 8)

    def total(self) -> Int:
        return self.offset + len(self.values)


def int_key_bytes(v: Int, width: Int) -> List[UInt8]:
    """Little-endian two's complement bytes of `v` (low `width` bytes)."""
    var b = List[UInt8]()
    for i in range(width):
        b.append(UInt8((v >> (8 * i)) & 0xFF))
    return b^


def _key(b: List[UInt8]) -> String:
    """Dictionary lookup key: the value's bytes as a String (only hashed and
    compared bytewise, never validated or printed). BENCH-051: one memcpy
    instead of a `chr` + append per byte."""
    return String(unsafe_from_utf8=Span(b))


struct DictBuilder(Movable):
    """Builds the index column; the dictionary persists across `finish()` calls
    so later batches extend it (delta). `clear_dictionary()` starts over, which
    the writer emits as a replacement."""

    var id: Int
    var is_string: Bool
    var index_bits: Int
    var values: List[List[UInt8]]
    var lookup: Dict[String, Int]
    var indices: ArrayBuilder
    var replace: Bool
    var int_width: Int  # > 0: integer dictionary of this many bytes per value

    def __init__(
        out self, id: Int, is_string: Bool, index_bits: Int, int_width: Int = 0
    ):
        self.id = id
        self.is_string = is_string
        self.int_width = int_width
        self.index_bits = index_bits
        self.values = List[List[UInt8]]()
        self.lookup = Dict[String, Int]()
        self.indices = ArrayBuilder.fixed(index_bits // 8)
        self.replace = False

    @staticmethod
    def integer(id: Int, value_bits: Int, index_bits: Int) -> DictBuilder:
        """Dictionary of Int/UInt values (`value_bits` 8/16/32/64)."""
        return DictBuilder(id, False, index_bits, value_bits // 8)

    def append_int_value(mut self, v: Int) raises:
        """Append one integer row (integer dictionaries only)."""
        if self.int_width == 0:
            raise Error("not an integer dictionary")
        self.append_bytes(int_key_bytes(v, self.int_width))

    def _intern(mut self, b: List[UInt8]) raises -> Int:
        var k = _key(b)
        var hit = self.lookup.get(k)
        if hit:
            return hit.value()
        var idx = len(self.values)
        if idx >= (1 << self.index_bits):
            raise Error("dictionary index overflow")
        self.values.append(b.copy())
        self.lookup[k] = idx
        return idx

    def append_bytes(mut self, b: List[UInt8]) raises:
        var idx = self._intern(b)
        self.indices.append_int(idx)

    def append_str(mut self, s: String) raises:
        var b = List[UInt8]()
        var sb = s.as_bytes()
        for i in range(len(sb)):
            b.append(sb[i])
        self.append_bytes(b)

    def append_null(mut self):
        self.indices.append_null()

    def clear_dictionary(mut self):
        self.values = List[List[UInt8]]()
        self.lookup = Dict[String, Int]()
        self.replace = True

    def finish(mut self) -> Column:
        """Return the index column and start a fresh index builder."""
        var done = self.indices^
        self.indices = ArrayBuilder.fixed(self.index_bits // 8)
        return done.finish()

    def dictionary(mut self) -> DictValues:
        var d = DictValues(self.id, self.is_string, self.int_width)
        d.values = self.values.copy()
        d.replace = self.replace
        self.replace = False
        return d^
