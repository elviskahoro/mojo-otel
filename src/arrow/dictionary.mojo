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
    var fixed_width: Int  # > 0: FixedSizeBinary(width) values, else varlen

    def __init__(out self, id: Int, is_string: Bool, fixed_width: Int = 0):
        self.id = id
        self.is_string = is_string
        self.values = List[List[UInt8]]()
        self.replace = False
        self.fixed_width = fixed_width


def _key(b: List[UInt8]) -> String:
    var s = String()
    for i in range(len(b)):
        s += chr(Int(b[i]))
    return s^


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

    def __init__(out self, id: Int, is_string: Bool, index_bits: Int):
        self.id = id
        self.is_string = is_string
        self.index_bits = index_bits
        self.values = List[List[UInt8]]()
        self.lookup = Dict[String, Int]()
        self.indices = ArrayBuilder.fixed(index_bits // 8)
        self.replace = False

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
        var d = DictValues(self.id, self.is_string)
        d.values = self.values.copy()
        d.replace = self.replace
        self.replace = False
        return d^
