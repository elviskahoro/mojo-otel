"""Pure-Mojo Apache Arrow IPC stream reader (OTAP decoder side).

`IpcReader.read(bytes)` parses encapsulated IPC messages (continuation marker,
metadata length, FlatBuffers metadata, body): Schema, DictionaryBatch (full,
delta and replacement) and RecordBatch, and returns the record batches.
Every length, offset and buffer is validated against the message, so malformed
input raises an Error instead of crashing.

Supported types: Int8..64 / UInt8..64, Float32/64, Bool, Utf8, Binary,
FixedSizeBinary, Timestamp, Duration, Struct, List and Dictionary(Int/UInt
index, Utf8 / Binary / FixedSizeBinary / Int / Float value). Dictionary
columns are materialised: a decoded column never refers to a dictionary.
ZSTD body compression is supported (libzstd, `zstd.mojo`).
Not supported (raise): LZ4 compression, big endian, unions, large offsets, float16,
dates/times, maps, nested dictionary values.

`IpcReader` persists the schema and dictionaries between `read` calls, so one
reader is one Arrow IPC stream (OTAP: one per payload type and schema_id).
"""

from std.collections import Dict
from std.memory import ArcPointer, bitcast

from mojo_otel.budget import budget_release, budget_reserve
from .zstd import MAX_BATCH_OUT, zstd_decompress
from .schema import (
    Field,
    Schema,
    K_INT,
    K_FLOAT64,
    K_FLOAT32,
    K_BOOL,
    K_UTF8,
    K_BINARY,
    K_FIXED_BINARY,
    K_TIMESTAMP,
    K_DURATION,
    K_STRUCT,
    K_LIST,
)

comptime _MAX_DEPTH = 32
comptime _MAX_FIELDS = 100000
# SEC-112: rows per record batch. A 1-byte column compresses ~1000:1, so rows were
# bounded only by the 64 MiB buffer cap while each row decodes to a full record.
comptime _MAX_ROWS = 4 << 20

# Arrow Type union tags (flatbuffers Type.fbs)
comptime _T_NULL = 1
comptime _T_INT = 2
comptime _T_FLOAT = 3
comptime _T_BINARY = 4
comptime _T_UTF8 = 5
comptime _T_BOOL = 6
comptime _T_TIMESTAMP = 10
comptime _T_LIST = 12
comptime _T_STRUCT = 13
comptime _T_FIXED_BINARY = 15
comptime _T_DURATION = 18

comptime _H_SCHEMA = 1
comptime _H_DICTIONARY = 2
comptime _H_RECORD_BATCH = 3


# ---------------------------------------------------------------------------
# Bounds-checked flatbuffer access
# ---------------------------------------------------------------------------


struct FbBuf(Movable):
    """Read-only FlatBuffers buffer; every access is bounds checked."""

    var b: List[UInt8]

    def __init__(out self, var b: List[UInt8]):
        self.b = b^

    def _need(self, at: Int, n: Int) raises:
        if at < 0 or n < 0 or at > len(self.b) or n > len(self.b) - at:
            raise Error("flatbuffer: out of bounds read")

    def u8(self, at: Int) raises -> Int:
        self._need(at, 1)
        return Int(self.b[at])

    def u16(self, at: Int) raises -> Int:
        self._need(at, 2)
        return Int(self.b[at]) | (Int(self.b[at + 1]) << 8)

    def u32(self, at: Int) raises -> Int:
        self._need(at, 4)
        return (
            Int(self.b[at])
            | (Int(self.b[at + 1]) << 8)
            | (Int(self.b[at + 2]) << 16)
            | (Int(self.b[at + 3]) << 24)
        )

    def i32(self, at: Int) raises -> Int:
        var v = self.u32(at)
        if v >= 0x80000000:
            v -= 0x100000000
        return v

    def i64(self, at: Int) raises -> Int:
        self._need(at, 8)
        var v = 0
        for k in range(8):
            v |= Int(self.b[at + k]) << (8 * k)
        return v

    def field(self, tbl: Int, slot: Int) raises -> Int:
        """Absolute position of the slot's value, or 0 when absent."""
        var vt = tbl - self.i32(tbl)
        var vsize = self.u16(vt)
        var o = 4 + 2 * slot
        if o + 2 > vsize:
            return 0
        var off = self.u16(vt + o)
        if off == 0:
            return 0
        return tbl + off

    def indirect(self, at: Int) raises -> Int:
        var t = at + self.u32(at)
        self._need(t, 1)
        return t

    def sub(self, tbl: Int, slot: Int) raises -> Int:
        """Table referenced by an offset slot, or 0 when absent."""
        var p = self.field(tbl, slot)
        if p == 0:
            return 0
        return self.indirect(p)

    def get_int(self, tbl: Int, slot: Int, n: Int, default: Int = 0) raises -> Int:
        """Scalar slot of n bytes (1, 2, 4 or 8), signed for 2/4/8."""
        var p = self.field(tbl, slot)
        if p == 0:
            return default
        if n == 1:
            return self.u8(p)
        if n == 2:
            var v = self.u16(p)
            return v - 0x10000 if v >= 0x8000 else v
        if n == 4:
            return self.i32(p)
        return self.i64(p)

    def vec_count(self, tbl: Int, slot: Int, elem: Int) raises -> Int:
        """Element count of a vector slot (0 when absent), size checked."""
        var p = self.field(tbl, slot)
        if p == 0:
            return 0
        var v = p + self.u32(p)
        var n = self.u32(v)
        if n > len(self.b) // elem + 1 or v + 4 + n * elem > len(self.b):
            raise Error("flatbuffer: vector exceeds buffer")
        return n

    def vec_start(self, tbl: Int, slot: Int) raises -> Int:
        var p = self.field(tbl, slot)
        if p == 0:
            return 0
        return p + self.u32(p) + 4

    def string_at(self, p: Int) raises -> String:
        """String whose offset field is at p."""
        var s = p + self.u32(p)
        var n = self.u32(s)
        self._need(s + 4, n)
        var out = List[UInt8](capacity=n)
        for i in range(n):
            out.append(self.b[s + 4 + i])
        return String(unsafe_from_utf8=Span(out))

    def string_slot(self, tbl: Int, slot: Int) raises -> String:
        var p = self.field(tbl, slot)
        if p == 0:
            return String("")
        return self.string_at(p)


# ---------------------------------------------------------------------------
# Arrays
# ---------------------------------------------------------------------------


def valid_utf8(data: List[UInt8], start: Int, end: Int) -> Bool:
    var i = start
    while i < end:
        var c = Int(data[i])
        if c < 0x80:
            i += 1
            continue
        var n: Int
        var lo = 0x80
        var hi = 0xBF
        if c >= 0xC2 and c <= 0xDF:
            n = 1
        elif c >= 0xE0 and c <= 0xEF:
            n = 2
            if c == 0xE0:
                lo = 0xA0
            elif c == 0xED:
                hi = 0x9F
        elif c >= 0xF0 and c <= 0xF4:
            n = 3
            if c == 0xF0:
                lo = 0x90
            elif c == 0xF4:
                hi = 0x8F
        else:
            return False
        if i + n >= end:
            return False
        for k in range(n):
            var d = Int(data[i + 1 + k])
            if k == 0:
                if d < lo or d > hi:
                    return False
            elif d < 0x80 or d > 0xBF:
                return False
        i += n + 1
    return True


struct ArrowArray(Copyable, Movable):
    """A decoded (plain, never dictionary-encoded) Arrow array.

    `kind` is a schema `K_*` constant. `valid` is the validity bitmap (empty
    means every row is valid). Fixed-width kinds keep `width` bytes per row in
    `data`; Utf8/Binary/List keep `offs` (length + 1 entries; Utf8/Binary bytes
    are in `data`); Struct keeps its children (`names` aligned)."""

    var kind: Int
    var length: Int
    var null_count: Int
    var width: Int
    var signed: Bool
    var unit: Int
    var valid: List[UInt8]
    var data: List[UInt8]
    var offs: List[Int]
    var children: List[ArcPointer[ArrowArray]]
    var names: List[String]

    def __init__(out self, kind: Int, length: Int):
        self.kind = kind
        self.length = length
        self.null_count = 0
        self.width = 0
        self.signed = False
        self.unit = 3
        self.valid = List[UInt8]()
        self.data = List[UInt8]()
        self.offs = List[Int]()
        self.children = List[ArcPointer[ArrowArray]]()
        self.names = List[String]()

    def is_varlen(self) -> Bool:
        return self.kind == K_UTF8 or self.kind == K_BINARY

    def valid_at(self, i: Int) -> Bool:
        if len(self.valid) == 0:
            return True
        return (Int(self.valid[i >> 3]) >> (i & 7)) & 1 == 1

    def int_at(self, i: Int) -> Int:
        """Integer / timestamp / duration value (two's complement; unsigned 64-bit
        values keep their bit pattern)."""
        var w = self.width
        var base = i * w
        var v = 0
        for k in range(w):
            v |= Int(self.data[base + k]) << (8 * k)
        if self.signed and w < 8 and w > 0:
            if v >= (1 << (8 * w - 1)):
                v -= 1 << (8 * w)
        return v

    def timestamp_ns(self, i: Int) -> Int:
        """Timestamp / duration value converted to nanoseconds."""
        var v = self.int_at(i)
        if self.unit == 0:
            return v * 1_000_000_000
        if self.unit == 1:
            return v * 1_000_000
        if self.unit == 2:
            return v * 1000
        return v

    def f64_at(self, i: Int) -> Float64:
        var base = i * self.width
        if self.width == 4:
            var bits = UInt32(0)
            for k in range(4):
                bits |= UInt32(self.data[base + k]) << UInt32(8 * k)
            return Float64(bitcast[DType.float32](bits))
        var bits = UInt64(0)
        for k in range(8):
            bits |= UInt64(self.data[base + k]) << UInt64(8 * k)
        return bitcast[DType.float64](bits)

    def bool_at(self, i: Int) -> Bool:
        return (Int(self.data[i >> 3]) >> (i & 7)) & 1 == 1

    def bytes_at(self, i: Int) -> List[UInt8]:
        """Value bytes of a Binary / Utf8 / FixedSizeBinary row."""
        var out = List[UInt8]()
        if self.is_varlen():
            var a = self.offs[i]
            var e = self.offs[i + 1]
            out.reserve(e - a)
            for k in range(a, e):
                out.append(self.data[k])
        else:
            var a = i * self.width
            out.reserve(self.width)
            for k in range(a, a + self.width):
                out.append(self.data[k])
        return out^

    def str_at(self, i: Int) raises -> String:
        var a = self.offs[i]
        var e = self.offs[i + 1]
        if not valid_utf8(self.data, a, e):
            raise Error("invalid UTF-8 in Utf8 column")
        return String(unsafe_from_utf8=Span(self.bytes_at(i)))

    def child(self, name: String) -> Int:
        """Index of the struct child called `name`, or -1."""
        for i in range(len(self.names)):
            if self.names[i] == name:
                return i
        return -1


struct RecordBatch(Copyable, Movable):
    """One decoded record batch: schema fields (top level) and plain columns."""

    var num_rows: Int
    var fields: List[Field]
    var columns: List[ArcPointer[ArrowArray]]
    var meta_keys: List[String]
    var meta_vals: List[String]

    def __init__(out self):
        self.num_rows = 0
        self.fields = List[Field]()
        self.columns = List[ArcPointer[ArrowArray]]()
        self.meta_keys = List[String]()
        self.meta_vals = List[String]()

    def index_of(self, name: String) -> Int:
        """Index of the top-level column called `name`, or -1."""
        for i in range(len(self.fields)):
            if self.fields[i].name == name:
                return i
        return -1


# ---------------------------------------------------------------------------
# Schema parsing
# ---------------------------------------------------------------------------


def _parse_field(fb: FbBuf, tbl: Int, depth: Int) raises -> Field:
    if depth > _MAX_DEPTH:
        raise Error("arrow schema: nesting too deep")
    var name = fb.string_slot(tbl, 0)
    var nullable = fb.get_int(tbl, 1, 1) != 0
    var tt = fb.get_int(tbl, 2, 1)
    var ty = fb.sub(tbl, 3)
    var f = Field(name, K_INT, nullable)
    if tt == _T_INT:
        f.kind = K_INT
        if ty == 0:
            raise Error("arrow schema: Int without type table")
        f.bits = fb.get_int(ty, 0, 4)
        f.signed = fb.get_int(ty, 1, 1) != 0
        if f.bits != 8 and f.bits != 16 and f.bits != 32 and f.bits != 64:
            raise Error("arrow schema: unsupported int width " + String(f.bits))
    elif tt == _T_FLOAT:
        var prec = 0
        if ty != 0:
            prec = fb.get_int(ty, 0, 2)
        if prec == 2:
            f.kind = K_FLOAT64
        elif prec == 1:
            f.kind = K_FLOAT32
        else:
            raise Error("arrow schema: half-float is not supported")
    elif tt == _T_BOOL:
        f.kind = K_BOOL
    elif tt == _T_UTF8:
        f.kind = K_UTF8
    elif tt == _T_BINARY:
        f.kind = K_BINARY
    elif tt == _T_FIXED_BINARY:
        f.kind = K_FIXED_BINARY
        if ty == 0:
            raise Error("arrow schema: FixedSizeBinary without type table")
        f.byte_width = fb.get_int(ty, 0, 4)
        if f.byte_width < 0 or f.byte_width > 1 << 20:
            raise Error("arrow schema: bad FixedSizeBinary width")
    elif tt == _T_TIMESTAMP:
        f.kind = K_TIMESTAMP
        if ty != 0:
            f.unit = fb.get_int(ty, 0, 2)
            f.tz = fb.string_slot(ty, 1)
        else:
            f.unit = 0
        if f.unit < 0 or f.unit > 3:
            raise Error("arrow schema: bad timestamp unit")
    elif tt == _T_DURATION:
        f.kind = K_DURATION
        if ty != 0:
            f.unit = fb.get_int(ty, 0, 2)
        if f.unit < 0 or f.unit > 3:
            raise Error("arrow schema: bad duration unit")
    elif tt == _T_STRUCT:
        f.kind = K_STRUCT
    elif tt == _T_LIST:
        f.kind = K_LIST
    else:
        raise Error(
            "arrow schema: unsupported type " + String(tt) + " in field " + name
        )

    var dict = fb.sub(tbl, 4)
    if dict != 0:
        f.dict_id = fb.get_int(dict, 0, 8)
        if f.dict_id < 0:
            raise Error("arrow schema: negative dictionary id")
        var it = fb.sub(dict, 1)
        f.index_bits = 32
        f.index_signed = True
        if it != 0:
            f.index_bits = fb.get_int(it, 0, 4)
            f.index_signed = fb.get_int(it, 1, 1) != 0
        if (
            f.index_bits != 8
            and f.index_bits != 16
            and f.index_bits != 32
            and f.index_bits != 64
        ):
            raise Error("arrow schema: bad dictionary index width")
        if f.kind == K_STRUCT or f.kind == K_LIST or f.kind == K_BOOL:
            raise Error("arrow schema: unsupported dictionary value type")

    var nc = fb.vec_count(tbl, 5, 4)
    if nc > _MAX_FIELDS:
        raise Error("arrow schema: too many children")
    var cs = fb.vec_start(tbl, 5)
    for i in range(nc):
        var ct = fb.indirect(cs + 4 * i)
        f.children.append(ArcPointer(_parse_field(fb, ct, depth + 1)))
    if f.kind == K_LIST and nc != 1:
        raise Error("arrow schema: List needs exactly one child")
    if f.kind != K_LIST and f.kind != K_STRUCT and nc != 0:
        raise Error("arrow schema: unexpected children")

    var nm = fb.vec_count(tbl, 6, 4)
    var ms = fb.vec_start(tbl, 6)
    for i in range(nm):
        var kv = fb.indirect(ms + 4 * i)
        f.meta_keys.append(fb.string_slot(kv, 0))
        f.meta_vals.append(fb.string_slot(kv, 1))
    return f^


def _parse_schema(fb: FbBuf, tbl: Int) raises -> Schema:
    if fb.get_int(tbl, 0, 2) != 0:
        raise Error("arrow schema: big endian is not supported")
    var s = Schema()
    var n = fb.vec_count(tbl, 1, 4)
    if n > _MAX_FIELDS:
        raise Error("arrow schema: too many fields")
    var fs = fb.vec_start(tbl, 1)
    for i in range(n):
        s.add_field(_parse_field(fb, fb.indirect(fs + 4 * i), 0))
    var nm = fb.vec_count(tbl, 2, 4)
    var ms = fb.vec_start(tbl, 2)
    for i in range(nm):
        var kv = fb.indirect(ms + 4 * i)
        s.add_metadata(fb.string_slot(kv, 0), fb.string_slot(kv, 1))
    return s^


def field_meta(f: Field, key: String) -> String:
    """Value of the field metadata `key` ("" when absent)."""
    for i in range(len(f.meta_keys)):
        if f.meta_keys[i] == key:
            return f.meta_vals[i]
    return String("")


# ---------------------------------------------------------------------------
# Record batch body
# ---------------------------------------------------------------------------


struct _Cursor(Movable):
    """Nodes and buffers of one record batch, consumed in schema order."""

    var node_len: List[Int]
    var node_nulls: List[Int]
    var buf_off: List[Int]
    var buf_len: List[Int]
    var ni: Int
    var bi: Int
    var codec: Int  # -1 none, 0 LZ4_FRAME, 1 ZSTD
    var out_total: Int  # SEC-010: cumulative decompressed bytes in this batch
    var gather_total: Int  # SEC-104: bytes materialised from dictionaries
    var budget_addr: Int  # SEC-100: shared in-flight budget (0 = none)

    def __init__(out self):
        self.codec = -1
        self.out_total = 0
        self.gather_total = 0
        self.budget_addr = 0
        self.node_len = List[Int]()
        self.node_nulls = List[Int]()
        self.buf_off = List[Int]()
        self.buf_len = List[Int]()
        self.ni = 0
        self.bi = 0

    def node(mut self, mut length: Int, mut nulls: Int) raises:
        if self.ni >= len(self.node_len):
            raise Error("record batch: fewer nodes than schema fields")
        length = self.node_len[self.ni]
        nulls = self.node_nulls[self.ni]
        self.ni += 1
        if length < 0 or nulls < -1 or nulls > length:
            raise Error("record batch: bad node length / null count")

    def buf(mut self, body: List[UInt8]) raises -> List[UInt8]:
        if self.bi >= len(self.buf_off):
            raise Error("record batch: fewer buffers than the schema needs")
        var off = self.buf_off[self.bi]
        var n = self.buf_len[self.bi]
        self.bi += 1
        if off < 0 or n < 0 or off > len(body) or n > len(body) - off:
            raise Error("record batch: buffer outside the message body")
        if self.codec >= 0 and n > 0:
            if n < 8:
                raise Error("record batch: compressed buffer too short")
            var ulen = 0
            for k in range(8):
                ulen |= Int(body[off + k]) << (8 * k)
            if ulen == -1:  # stored uncompressed
                var raw = List[UInt8](capacity=n - 8)
                for i in range(n - 8):
                    raw.append(body[off + 8 + i])
                return raw^
            if self.codec != 1:
                raise Error("record batch: LZ4 compressed bodies are not supported")
            if ulen < 0 or ulen > MAX_BATCH_OUT - self.out_total:
                raise Error("record batch: decompressed size exceeds limit")
            if not budget_reserve(self.budget_addr, ulen):
                raise Error("record batch: server decode budget exhausted")
            self.out_total += ulen
            return zstd_decompress(body, off + 8, n - 8, ulen)
        var out = List[UInt8](capacity=n)
        for i in range(n):
            out.append(body[off + i])
        return out^


def _fixed_width(f: Field) -> Int:
    if f.kind == K_INT:
        return f.bits // 8
    if f.kind == K_FLOAT64 or f.kind == K_TIMESTAMP or f.kind == K_DURATION:
        return 8
    if f.kind == K_FLOAT32:
        return 4
    if f.kind == K_FIXED_BINARY:
        return f.byte_width
    return 0


def _is_fixed(kind: Int) -> Bool:
    return (
        kind == K_INT
        or kind == K_FLOAT64
        or kind == K_FLOAT32
        or kind == K_TIMESTAMP
        or kind == K_DURATION
        or kind == K_FIXED_BINARY
    )


def _offsets(raw: List[UInt8], length: Int, limit: Int) raises -> List[Int]:
    """Parse and validate (length + 1) int32 offsets bounded by `limit`."""
    if len(raw) < (length + 1) * 4:
        raise Error("array: offsets buffer too small")
    var out = List[Int](capacity=length + 1)
    var prev = 0
    for i in range(length + 1):
        var v = (
            Int(raw[4 * i])
            | (Int(raw[4 * i + 1]) << 8)
            | (Int(raw[4 * i + 2]) << 16)
            | (Int(raw[4 * i + 3]) << 24)
        )
        if v >= 0x80000000:
            v -= 0x100000000
        if v < 0 or v < prev or v > limit:
            raise Error("array: offsets not monotonic or beyond data")
        out.append(v)
        prev = v
    return out^


def _empty_like(f: Field, length: Int) -> ArrowArray:
    var a = ArrowArray(f.kind, length)
    a.width = _fixed_width(f)
    a.signed = f.signed
    a.unit = f.unit
    if f.kind == K_UTF8 or f.kind == K_BINARY:
        a.offs.append(0)
    return a^


def _gather(dv: ArrowArray, idx: ArrowArray, mut cur: _Cursor) raises -> ArrowArray:
    """Materialise dictionary-encoded rows: dv[idx[i]] (null stays null)."""
    var out = ArrowArray(dv.kind, idx.length)
    out.width = dv.width
    out.signed = dv.signed
    out.unit = dv.unit
    out.valid = idx.valid.copy()
    out.null_count = idx.null_count
    if dv.is_varlen():
        out.offs.append(0)
    for i in range(idx.length):
        if not idx.valid_at(i):
            if dv.is_varlen():
                out.offs.append(len(out.data))
            else:
                for _ in range(dv.width):
                    out.data.append(0)
            continue
        var j = idx.int_at(i)
        # SEC-104: indices are 1 byte per row (and compress ~1000:1) but each can
        # name a large entry, so the materialised column is bounded explicitly.
        if len(out.data) + cur.gather_total > MAX_BATCH_OUT:
            raise Error("array: dictionary expansion exceeds the batch budget")
        if j < 0 or j >= dv.length:
            raise Error(
                "dictionary index " + String(j) + " out of range " + String(dv.length)
            )
        if dv.is_varlen():
            for k in range(dv.offs[j], dv.offs[j + 1]):
                out.data.append(dv.data[k])
            out.offs.append(len(out.data))
        else:
            for k in range(j * dv.width, (j + 1) * dv.width):
                out.data.append(dv.data[k])
    cur.gather_total += len(out.data)
    return out^


def _concat(mut a: ArrowArray, b: ArrowArray) raises:
    """Append the rows of `b` to `a` (delta dictionaries; flat kinds only)."""
    if a.kind != b.kind or a.width != b.width:
        raise Error("delta dictionary type differs from the dictionary")
    if a.is_varlen():
        var base = len(a.data)
        for k in range(len(b.data)):
            a.data.append(b.data[k])
        for i in range(1, len(b.offs)):
            a.offs.append(base + b.offs[i])
    else:
        for k in range(len(b.data)):
            a.data.append(b.data[k])
    a.length += b.length


def _read_array(
    f: Field,
    mut cur: _Cursor,
    body: List[UInt8],
    dicts: Dict[Int, ArrowArray],
    dict_fields: Dict[Int, Field],
    depth: Int,
) raises -> ArrowArray:
    if depth > _MAX_DEPTH:
        raise Error("record batch: nesting too deep")
    var length = 0
    var nulls = 0
    cur.node(length, nulls)
    # FUZZ-110: a node length near 2**63 made `length * width` wrap around, so
    # the "buffer too small" checks passed and column reads ran off the end.
    if length < 0 or length > _MAX_ROWS or nulls < -1 or nulls > length:
        raise Error("array " + f.name + ": implausible length or null count")
    var validity = cur.buf(body)
    var has_validity = len(validity) > 0
    if has_validity and len(validity) < (length + 7) // 8:
        raise Error("array " + f.name + ": validity bitmap too small")
    if nulls > 0 and not has_validity:
        raise Error("array " + f.name + ": null_count > 0 without validity bitmap")

    if f.dict_id >= 0:
        var iw = f.index_bits // 8
        var idata = cur.buf(body)
        if len(idata) < length * iw:
            raise Error("array " + f.name + ": index buffer too small")
        var idx = ArrowArray(K_INT, length)
        idx.width = iw
        idx.signed = f.index_signed
        idx.data = idata^
        if has_validity:
            idx.valid = validity^
        idx.null_count = nulls
        if f.dict_id in dicts:
            return _gather(dicts[f.dict_id], idx, cur)
        if f.dict_id in dict_fields:
            return _gather(_empty_like(dict_fields[f.dict_id], 0), idx, cur)
        raise Error("dictionary " + String(f.dict_id) + " was never defined")

    var a = ArrowArray(f.kind, length)
    a.null_count = nulls
    a.signed = f.signed
    a.unit = f.unit
    a.width = _fixed_width(f)
    if has_validity:
        a.valid = validity^
    if _is_fixed(f.kind):
        var d = cur.buf(body)
        if f.kind == K_FIXED_BINARY and a.width == 0:
            a.data = d^
            return a^
        if len(d) < length * a.width:
            raise Error("array " + f.name + ": data buffer too small")
        a.data = d^
    elif f.kind == K_BOOL:
        var d = cur.buf(body)
        if len(d) < (length + 7) // 8:
            raise Error("array " + f.name + ": bool buffer too small")
        a.data = d^
    elif f.kind == K_UTF8 or f.kind == K_BINARY:
        var raw = cur.buf(body)
        var d = cur.buf(body)
        a.offs = _offsets(raw, length, len(d))
        a.data = d^
    elif f.kind == K_LIST:
        var raw = cur.buf(body)
        var child = _read_array(
            f.children[0][], cur, body, dicts, dict_fields, depth + 1
        )
        a.offs = _offsets(raw, length, child.length)
        a.children.append(ArcPointer(child^))
        a.names.append(f.children[0][].name)
    elif f.kind == K_STRUCT:
        for i in range(len(f.children)):
            var c = _read_array(
                f.children[i][], cur, body, dicts, dict_fields, depth + 1
            )
            if c.length != length:
                raise Error("struct " + f.name + ": child length differs from parent")
            a.names.append(f.children[i][].name)
            a.children.append(ArcPointer(c^))
    else:
        raise Error("array " + f.name + ": unsupported type")
    return a^


def _load_cursor(fb: FbBuf, rb: Int, mut cur: _Cursor) raises -> Int:
    """Fill the cursor from a RecordBatch table; returns its row count."""
    var comp = fb.sub(rb, 3)
    if comp != 0:
        cur.codec = fb.get_int(comp, 0, 1)
        if cur.codec != 0 and cur.codec != 1:
            raise Error("record batch: unknown body compression")
        if fb.get_int(comp, 1, 1) != 0:
            raise Error("record batch: unknown compression method")
    var length = fb.get_int(rb, 0, 8)
    if length < 0 or length > _MAX_ROWS:
        raise Error("record batch: implausible length")
    var nn = fb.vec_count(rb, 1, 16)
    var ns = fb.vec_start(rb, 1)
    for i in range(nn):
        cur.node_len.append(fb.i64(ns + 16 * i))
        cur.node_nulls.append(fb.i64(ns + 16 * i + 8))
    var nb = fb.vec_count(rb, 2, 16)
    var bs = fb.vec_start(rb, 2)
    for i in range(nb):
        cur.buf_off.append(fb.i64(bs + 16 * i))
        cur.buf_len.append(fb.i64(bs + 16 * i + 8))
    return length


# ---------------------------------------------------------------------------
# The stream reader
# ---------------------------------------------------------------------------


struct IpcReader(Movable):
    """Reads one Arrow IPC stream. Keeps the schema and the dictionaries
    between `read` calls (OTAP delivers one stream in many payloads)."""

    var schema: Schema
    var has_schema: Bool
    var dicts: Dict[Int, ArrowArray]
    var dict_fields: Dict[Int, Field]
    var schemas_seen: Int
    var batches_read: Int
    var budget_addr: Int  # SEC-100: shared in-flight decoded-bytes budget, 0 = none

    def __init__(out self):
        self.budget_addr = 0
        self.schema = Schema()
        self.has_schema = False
        self.dicts = Dict[Int, ArrowArray]()
        self.dict_fields = Dict[Int, Field]()
        self.schemas_seen = 0
        self.batches_read = 0

    def _collect_dict_fields(mut self, f: Field):
        if f.dict_id >= 0 and f.dict_id not in self.dict_fields:
            var vf = f.copy()
            vf.dict_id = -1
            vf.index_bits = 0
            vf.children = List[ArcPointer[Field]]()
            self.dict_fields[f.dict_id] = vf^
        for i in range(len(f.children)):
            self._collect_dict_fields(f.children[i][])

    def _set_schema(mut self, var s: Schema):
        self.schema = s^
        self.has_schema = True
        self.schemas_seen += 1
        self.dicts = Dict[Int, ArrowArray]()
        self.dict_fields = Dict[Int, Field]()
        for i in range(len(self.schema.fields)):
            var fc = self.schema.fields[i].copy()
            self._collect_dict_fields(fc)

    def _dictionary(mut self, fb: FbBuf, msg: Int, body: List[UInt8]) raises:
        if not self.has_schema:
            raise Error("ipc: DictionaryBatch before the Schema")
        var d = msg
        var id = fb.get_int(d, 0, 8)
        var rb = fb.sub(d, 1)
        var is_delta = fb.get_int(d, 2, 1) != 0
        if rb == 0:
            raise Error("ipc: DictionaryBatch without data")
        if id not in self.dict_fields:
            raise Error("ipc: DictionaryBatch for unknown dictionary " + String(id))
        var cur = _Cursor()
        _ = _load_cursor(fb, rb, cur)
        var vf = self.dict_fields[id].copy()
        var empty = Dict[Int, ArrowArray]()
        var none = Dict[Int, Field]()
        var vals = _read_array(vf, cur, body, empty, none, 0)
        if is_delta:
            if id not in self.dicts:
                raise Error("ipc: delta dictionary " + String(id) + " has no base")
            if len(self.dicts[id].data) + len(vals.data) > MAX_BATCH_OUT:
                raise Error("ipc: dictionary " + String(id) + " grew past the cap")
            _concat(self.dicts[id], vals)
        else:
            self.dicts[id] = vals^

    def _record_batch(
        mut self, fb: FbBuf, msg: Int, body: List[UInt8]
    ) raises -> RecordBatch:
        if not self.has_schema:
            raise Error("ipc: RecordBatch before the Schema")
        var rb = msg
        var cur = _Cursor()
        cur.budget_addr = self.budget_addr
        try:
            var r = self._record_batch_in(fb, rb, cur, body)
            budget_release(self.budget_addr, cur.out_total)
            return r^
        except e:
            budget_release(self.budget_addr, cur.out_total)
            raise e^

    def _record_batch_in(
        mut self, fb: FbBuf, rb: Int, mut cur: _Cursor, body: List[UInt8]
    ) raises -> RecordBatch:
        var rows = _load_cursor(fb, rb, cur)
        var out = RecordBatch()
        out.num_rows = rows
        out.meta_keys = self.schema.meta_keys.copy()
        out.meta_vals = self.schema.meta_vals.copy()
        for i in range(len(self.schema.fields)):
            ref f = self.schema.fields[i]
            var c = _read_array(f, cur, body, self.dicts, self.dict_fields, 0)
            if c.length != rows:
                raise Error("column " + f.name + ": length differs from the batch")
            out.fields.append(f.copy())
            out.columns.append(ArcPointer(c^))
        self.batches_read += 1
        return out^

    def read(mut self, data: List[UInt8]) raises -> List[RecordBatch]:
        """Consume every complete message of `data` (schema, dictionaries and
        record batches) and return the record batches in order. Raises on
        malformed or truncated input."""
        var out = List[RecordBatch]()
        var pos = 0
        var n = len(data)
        while pos < n:
            if n - pos < 4:
                raise Error("ipc: truncated message prefix")
            var w = (
                Int(data[pos])
                | (Int(data[pos + 1]) << 8)
                | (Int(data[pos + 2]) << 16)
                | (Int(data[pos + 3]) << 24)
            )
            var mlen: Int
            if w == 0xFFFFFFFF:
                if n - pos < 8:
                    raise Error("ipc: truncated message prefix")
                mlen = (
                    Int(data[pos + 4])
                    | (Int(data[pos + 5]) << 8)
                    | (Int(data[pos + 6]) << 16)
                    | (Int(data[pos + 7]) << 24)
                )
                pos += 8
            else:
                mlen = w
                pos += 4
            if mlen == 0:
                break  # end of stream marker
            if mlen < 0 or mlen > 0x7FFFFFFF or mlen > n - pos:
                raise Error("ipc: metadata length exceeds the data")
            var meta = List[UInt8](capacity=mlen)
            for i in range(mlen):
                meta.append(data[pos + i])
            pos += mlen
            var fb = FbBuf(meta^)
            var root = fb.indirect(0)
            var version = fb.get_int(root, 0, 2)
            if version < 3:
                raise Error("ipc: unsupported metadata version " + String(version))
            var ht = fb.get_int(root, 1, 1)
            var hdr = fb.sub(root, 2)
            var blen = fb.get_int(root, 3, 8)
            if blen < 0 or blen > n - pos:
                raise Error("ipc: body length exceeds the data")
            var body = List[UInt8](capacity=blen)
            for i in range(blen):
                body.append(data[pos + i])
            pos += blen
            if pos % 8 != 0 and pos + (8 - pos % 8) <= n:
                var pad_ok = True
                for k in range(8 - pos % 8):
                    if data[pos + k] != 0:
                        pad_ok = False
                if pad_ok:
                    pos += 8 - pos % 8
            if hdr == 0:
                raise Error("ipc: message without header")
            if ht == _H_SCHEMA:
                self._set_schema(_parse_schema(fb, hdr))
            elif ht == _H_DICTIONARY:
                self._dictionary(fb, hdr, body)
            elif ht == _H_RECORD_BATCH:
                out.append(self._record_batch(fb, hdr, body))
            else:
                raise Error("ipc: unsupported message type " + String(ht))
        return out^
