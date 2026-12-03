"""Arrow IPC stream writer: schema/record-batch/dictionary-batch messages."""

from std.collections import Dict

from .column import Column, ArrayBuilder
from .dictionary import DictValues
from .flatbuf import FlatBuilder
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
    K_DENSE_UNION,
)

# Arrow Type union tags
comptime _T_INT = 2
comptime _T_FLOAT = 3
comptime _T_BINARY = 4
comptime _T_UTF8 = 5
comptime _T_BOOL = 6
comptime _T_TIMESTAMP = 10
comptime _T_LIST = 12
comptime _T_STRUCT = 13
comptime _T_UNION = 14
comptime _T_FIXED_BINARY = 15
comptime _T_DURATION = 18

# MessageHeader union tags
comptime _H_SCHEMA = 1
comptime _H_DICTIONARY = 2
comptime _H_RECORD_BATCH = 3


def _empty_table(mut b: FlatBuilder) -> Int:
    b.start_table(0)
    return b.end_table()


def _int_table(mut b: FlatBuilder, bits: Int, signed: Bool) -> Int:
    b.start_table(2)
    b.add_scalar(0, bits, 4)
    if signed:
        b.add_scalar(1, 1, 1)
    return b.end_table()


def _kv_vector(mut b: FlatBuilder, keys: List[String], vals: List[String]) -> Int:
    if len(keys) == 0:
        return 0
    var offs = List[Int]()
    for i in range(len(keys)):
        var k = b.create_string(keys[i])
        var v = b.create_string(vals[i])
        b.start_table(2)
        b.add_offset(0, k)
        b.add_offset(1, v)
        offs.append(b.end_table())
    return b.create_offset_vector(offs)


def _build_field(mut b: FlatBuilder, f: Field) -> Int:
    var child_offs = List[Int]()
    for i in range(len(f.children)):
        child_offs.append(_build_field(b, f.children[i][]))
    var children_vec = 0
    if len(child_offs) > 0:
        children_vec = b.create_offset_vector(child_offs)
    var meta = _kv_vector(b, f.meta_keys, f.meta_vals)

    var type_type = 0
    var type_off = 0
    var k = f.kind
    if k == K_INT:
        type_type = _T_INT
        type_off = _int_table(b, f.bits, f.signed)
    elif k == K_FLOAT64 or k == K_FLOAT32:
        type_type = _T_FLOAT
        b.start_table(1)
        if k == K_FLOAT64:
            b.add_scalar(0, 2, 2)
        else:
            b.add_scalar(0, 1, 2)
        type_off = b.end_table()
    elif k == K_BOOL:
        type_type = _T_BOOL
        type_off = _empty_table(b)
    elif k == K_UTF8:
        type_type = _T_UTF8
        type_off = _empty_table(b)
    elif k == K_BINARY:
        type_type = _T_BINARY
        type_off = _empty_table(b)
    elif k == K_FIXED_BINARY:
        type_type = _T_FIXED_BINARY
        b.start_table(1)
        b.add_scalar(0, f.byte_width, 4)
        type_off = b.end_table()
    elif k == K_TIMESTAMP:
        type_type = _T_TIMESTAMP
        var tz = 0
        if f.tz.byte_length() > 0:
            tz = b.create_string(f.tz)
        b.start_table(2)
        b.add_scalar(0, f.unit, 2)
        b.add_offset(1, tz)
        type_off = b.end_table()
    elif k == K_DURATION:
        type_type = _T_DURATION
        b.start_table(1)
        b.add_scalar(0, f.unit, 2)
        type_off = b.end_table()
    elif k == K_STRUCT:
        type_type = _T_STRUCT
        type_off = _empty_table(b)
    elif k == K_LIST:
        type_type = _T_LIST
        type_off = _empty_table(b)
    elif k == K_DENSE_UNION:
        type_type = _T_UNION
        var ids = b.create_i32_vector(f.union_ids)
        b.start_table(2)
        b.add_scalar(0, 1, 2)  # Dense
        b.add_offset(1, ids)
        type_off = b.end_table()

    var dict_off = 0
    if f.dict_id >= 0:
        var it = _int_table(b, f.index_bits, False)
        b.start_table(4)
        b.add_scalar(0, f.dict_id, 8)
        b.add_offset(1, it)
        dict_off = b.end_table()

    var name = b.create_string(f.name)
    b.start_table(7)
    b.add_offset(0, name)
    if f.nullable:
        b.add_scalar(1, 1, 1)
    b.add_scalar(2, type_type, 1)
    b.add_offset(3, type_off)
    b.add_offset(4, dict_off)
    b.add_offset(5, children_vec)
    b.add_offset(6, meta)
    return b.end_table()


def _message(
    mut b: FlatBuilder, header_type: Int, header: Int, body_len: Int
) -> List[UInt8]:
    b.start_table(5)
    b.add_scalar(0, 4, 2)  # MetadataVersion V5
    b.add_scalar(1, header_type, 1)
    b.add_offset(2, header)
    b.add_scalar(3, body_len, 8)
    var m = b.end_table()
    return b.finish(m)


def encode_schema_message(schema: Schema) -> List[UInt8]:
    var b = FlatBuilder()
    var foffs = List[Int]()
    for i in range(len(schema.fields)):
        foffs.append(_build_field(b, schema.fields[i]))
    var fv = b.create_offset_vector(foffs)
    var meta = _kv_vector(b, schema.meta_keys, schema.meta_vals)
    b.start_table(4)
    b.add_offset(1, fv)
    b.add_offset(2, meta)
    var s = b.end_table()
    return _message(b, _H_SCHEMA, s, 0)


struct _Flat(Movable):
    var node_len: List[Int]
    var node_nulls: List[Int]
    var buf_off: List[Int]
    var buf_len: List[Int]
    var body: List[UInt8]

    def __init__(out self):
        self.node_len = List[Int]()
        self.node_nulls = List[Int]()
        self.buf_off = List[Int]()
        self.buf_len = List[Int]()
        self.body = List[UInt8]()

    def add_buffer(mut self, data: List[UInt8]):
        self.buf_off.append(len(self.body))
        self.buf_len.append(len(data))
        for i in range(len(data)):
            self.body.append(data[i])
        while len(self.body) % 8 != 0:
            self.body.append(0)


def _flatten(mut fl: _Flat, c: Column):
    fl.node_len.append(c.length)
    fl.node_nulls.append(c.null_count)
    if c.has_validity:
        fl.add_buffer(c.validity)
    for i in range(len(c.buffers)):
        fl.add_buffer(c.buffers[i])
    for i in range(len(c.children)):
        _flatten(fl, c.children[i][])


def _record_batch_table(
    mut b: FlatBuilder, length: Int, cols: List[Column], mut body: List[UInt8]
) -> Int:
    var fl = _Flat()
    for i in range(len(cols)):
        _flatten(fl, cols[i])
    var nn = len(fl.node_len)
    b.start_vector(16, nn, 8)
    var i = nn - 1
    while i >= 0:
        b.place(fl.node_nulls[i], 8)
        b.place(fl.node_len[i], 8)
        i -= 1
    var nodes = b.end_vector(nn)
    var nb = len(fl.buf_off)
    b.start_vector(16, nb, 8)
    i = nb - 1
    while i >= 0:
        b.place(fl.buf_len[i], 8)
        b.place(fl.buf_off[i], 8)
        i -= 1
    var bufs = b.end_vector(nb)
    b.start_table(5)
    b.add_scalar(0, length, 8)
    b.add_offset(1, nodes)
    b.add_offset(2, bufs)
    body = fl.body.copy()
    return b.end_table()


def _frame(meta: List[UInt8], body: List[UInt8], mut out: List[UInt8]):
    # meta is already padded so that 8 + len(meta) is a multiple of 8.
    for _ in range(4):
        out.append(0xFF)
    var n = len(meta)
    for i in range(4):
        out.append(UInt8((n >> (8 * i)) & 0xFF))
    for i in range(len(meta)):
        out.append(meta[i])
    for i in range(len(body)):
        out.append(body[i])


struct RecordBatchBuilder(Movable):
    """Collects one column per schema field (in order) plus dictionaries."""

    var columns: List[Column]
    var dicts: List[DictValues]

    def __init__(out self):
        self.columns = List[Column]()
        self.dicts = List[DictValues]()

    def add_column(mut self, var c: Column):
        self.columns.append(c^)

    def add_dictionary(mut self, var d: DictValues):
        self.dicts.append(d^)

    def num_rows(self) -> Int:
        if len(self.columns) == 0:
            return 0
        return self.columns[0].length


struct StreamWriter(Movable):
    """Produces IPC stream bytes. `write_schema` starts a (new) stream and
    resets dictionary state; call `finish()` first to terminate a prior one."""

    var schema: Schema
    var emitted: Dict[Int, Int]
    var delta_dictionaries: Bool

    def __init__(out self, delta_dictionaries: Bool = True):
        self.schema = Schema()
        self.emitted = Dict[Int, Int]()
        self.delta_dictionaries = delta_dictionaries

    def write_schema(mut self, schema: Schema) -> List[UInt8]:
        self.schema = schema.copy()
        self.emitted = Dict[Int, Int]()
        var meta = encode_schema_message(schema)
        var out = List[UInt8]()
        _frame(meta, List[UInt8](), out)
        return out^

    def _dictionary_batch(
        mut self, d: DictValues, start: Int, delta: Bool, mut out: List[UInt8]
    ) raises:
        var ab = ArrayBuilder.varlen()
        if d.fixed_width > 0:
            ab = ArrayBuilder.fixed(d.fixed_width)
        for i in range(start, len(d.values)):  # `start` is relative to d.offset
            if d.fixed_width > 0:
                ab.append_fixed(d.values[i])
            else:
                ab.append_bytes(d.values[i])
        var cols = List[Column]()
        cols.append(ab.finish())
        var b = FlatBuilder()
        var body = List[UInt8]()
        var rb = _record_batch_table(b, len(d.values) - start, cols, body)
        b.start_table(3)
        b.add_scalar(0, d.id, 8)
        b.add_offset(1, rb)
        if delta:
            b.add_scalar(2, 1, 1)
        var t = b.end_table()
        var meta = _message(b, _H_DICTIONARY, t, len(body))
        _frame(meta, body, out)

    def write_batch(mut self, batch: RecordBatchBuilder) raises -> List[UInt8]:
        if len(batch.columns) != len(self.schema.fields):
            raise Error("column count does not match schema")
        for i in range(len(batch.columns)):
            if batch.columns[i].length != batch.num_rows():
                raise Error("column length mismatch in record batch")
        var out = List[UInt8]()
        for i in range(len(batch.dicts)):
            ref d = batch.dicts[i]
            var prev = -1
            var got = self.emitted.get(d.id)
            if got:
                prev = got.value()
            var n = d.total()
            if prev < 0 or d.replace or not self.delta_dictionaries or n < prev:
                if d.offset > 0:
                    raise Error("full dictionary needed but only a tail was given")
                self._dictionary_batch(d, 0, False, out)
            elif n > prev:
                if prev < d.offset:
                    raise Error("dictionary tail starts after the sent entries")
                self._dictionary_batch(d, prev - d.offset, True, out)
            self.emitted[d.id] = n
        var b = FlatBuilder()
        var body = List[UInt8]()
        var rb = _record_batch_table(b, batch.num_rows(), batch.columns, body)
        var meta = _message(b, _H_RECORD_BATCH, rb, len(body))
        _frame(meta, body, out)
        return out^

    def finish(mut self) -> List[UInt8]:
        """End-of-stream marker."""
        var out = List[UInt8]()
        for _ in range(4):
            out.append(0xFF)
        for _ in range(4):
            out.append(0)
        return out^
