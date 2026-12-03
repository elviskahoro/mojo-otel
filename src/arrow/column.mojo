"""Column (array data) model plus leaf array builders and nested assemblers."""

from std.memory import bitcast, ArcPointer


struct Column(Copyable, Movable):
    """Array data ready for serialisation: validity + data buffers + children.

    `has_validity` is False for dense unions (no validity bitmap in Arrow >= 1.0).
    """

    var length: Int
    var null_count: Int
    var has_validity: Bool
    var validity: List[UInt8]
    var buffers: List[List[UInt8]]
    var children: List[ArcPointer[Column]]

    def __init__(out self, length: Int):
        self.length = length
        self.null_count = 0
        self.has_validity = True
        self.validity = List[UInt8]()
        self.buffers = List[List[UInt8]]()
        self.children = List[ArcPointer[Column]]()


def pack_validity(valid: List[Bool], mut col: Column):
    """Fill col.validity / col.null_count from per-row flags (empty = all valid)."""
    var n = len(valid)
    var nulls = 0
    for i in range(n):
        if not valid[i]:
            nulls += 1
    col.null_count = nulls
    if nulls == 0:
        return
    var nb = (n + 7) // 8
    for _ in range(nb):
        col.validity.append(0)
    for i in range(n):
        if valid[i]:
            col.validity[i >> 3] = col.validity[i >> 3] | UInt8(1 << (i & 7))


def _le_bytes(mut out: List[UInt8], v: Int, n: Int):
    for i in range(n):
        out.append(UInt8((v >> (8 * i)) & 0xFF))


def _offsets_bytes(offsets: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(len(offsets)):
        _le_bytes(out, offsets[i], 4)
    return out^


comptime _FIXED = 0
comptime _BOOL = 1
comptime _VAR = 2


struct ArrayBuilder(Movable):
    """Leaf array builder: fixed-width (ints, floats, timestamps, durations,
    FixedSizeBinary), Boolean, and variable-width (Utf8 / Binary)."""

    var mode: Int
    var width: Int
    var data: List[UInt8]
    var offsets: List[Int]
    var valid: List[Bool]

    def __init__(out self, mode: Int, width: Int):
        self.mode = mode
        self.width = width
        self.data = List[UInt8]()
        self.offsets = List[Int]()
        self.offsets.append(0)
        self.valid = List[Bool]()

    @staticmethod
    def fixed(width: Int) -> ArrayBuilder:
        """Width in bytes: 1/2/4/8 for ints, 8 f64, 8/16 for FixedSizeBinary."""
        return ArrayBuilder(_FIXED, width)

    @staticmethod
    def boolean() -> ArrayBuilder:
        return ArrayBuilder(_BOOL, 1)

    @staticmethod
    def varlen() -> ArrayBuilder:
        return ArrayBuilder(_VAR, 0)

    def __len__(self) -> Int:
        return len(self.valid)

    def append_int(mut self, v: Int):
        _le_bytes(self.data, v, self.width)
        self.valid.append(True)

    def append_f64(mut self, v: Float64):
        var bits = Int(bitcast[DType.uint64](v))
        _le_bytes(self.data, bits, 8)
        self.valid.append(True)

    def append_f32(mut self, v: Float32):
        var bits = Int(bitcast[DType.uint32](v))
        _le_bytes(self.data, bits, 4)
        self.valid.append(True)

    def append_bool(mut self, v: Bool):
        if v:
            self.data.append(1)
        else:
            self.data.append(0)
        self.valid.append(True)

    def append_fixed(mut self, b: List[UInt8]) raises:
        if len(b) != self.width:
            raise Error("FixedSizeBinary width mismatch")
        for i in range(len(b)):
            self.data.append(b[i])
        self.valid.append(True)

    def append_bytes(mut self, b: List[UInt8]):
        for i in range(len(b)):
            self.data.append(b[i])
        self.offsets.append(len(self.data))
        self.valid.append(True)

    def append_str(mut self, s: String):
        var b = s.as_bytes()
        for i in range(len(b)):
            self.data.append(b[i])
        self.offsets.append(len(self.data))
        self.valid.append(True)

    def append_null(mut self):
        if self.mode == _FIXED:
            for _ in range(self.width):
                self.data.append(0)
        elif self.mode == _BOOL:
            self.data.append(0)
        else:
            self.offsets.append(len(self.data))
        self.valid.append(False)

    def finish(self) -> Column:
        var n = len(self.valid)
        var col = Column(n)
        pack_validity(self.valid, col)
        if self.mode == _FIXED:
            col.buffers.append(self.data.copy())
        elif self.mode == _BOOL:
            var packed = List[UInt8]()
            for _ in range((n + 7) // 8):
                packed.append(0)
            for i in range(n):
                if self.data[i] != 0:
                    packed[i >> 3] = packed[i >> 3] | UInt8(1 << (i & 7))
            col.buffers.append(packed^)
        else:
            col.buffers.append(_offsets_bytes(self.offsets))
            col.buffers.append(self.data.copy())
        return col^


def struct_column(
    length: Int, var children: List[Column], valid: List[Bool] = List[Bool]()
) -> Column:
    """Struct array; `valid` empty means all rows valid."""
    var col = Column(length)
    pack_validity(valid, col)
    for i in range(len(children)):
        col.children.append(ArcPointer(children[i].copy()))
    return col^


def list_column(
    offsets: List[Int], var child: Column, valid: List[Bool] = List[Bool]()
) -> Column:
    """List array: offsets has len = rows + 1 (monotonic, into `child`)."""
    var col = Column(len(offsets) - 1)
    pack_validity(valid, col)
    col.buffers.append(_offsets_bytes(offsets))
    col.children.append(ArcPointer(child^))
    return col^


def dense_union_column(
    type_ids: List[Int], offsets: List[Int], var children: List[Column]
) -> Column:
    """Dense union: per-row type id (Int8) and offset into that child."""
    var col = Column(len(type_ids))
    col.has_validity = False
    var t = List[UInt8]()
    for i in range(len(type_ids)):
        t.append(UInt8(type_ids[i] & 0xFF))
    col.buffers.append(t^)
    col.buffers.append(_offsets_bytes(offsets))
    for i in range(len(children)):
        col.children.append(ArcPointer(children[i].copy()))
    return col^
