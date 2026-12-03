"""Write pyarrow IPC streams and the expected text dump of every record batch
(OTAP-DEC-020..): usage gen_ipc_streams.py OUTDIR. For each scenario NAME it
writes OUTDIR/NAME.arrow and OUTDIR/NAME.txt (one line per row: columns
separated by ' | ', values formatted like tests/test_arrow_reader.mojo)."""
import struct
import sys

import pyarrow as pa


def fbits(v):
    return str(struct.unpack("<Q", struct.pack("<d", float(v)))[0])


def fmt(v, t):
    if v is None:
        return "null"
    if pa.types.is_dictionary(t):
        return fmt(v, t.value_type)
    if pa.types.is_boolean(t):
        return "true" if v else "false"
    if pa.types.is_integer(t):
        return str(v)
    if pa.types.is_floating(t):
        return "d" + fbits(v)
    if pa.types.is_timestamp(t):
        return str(int(v.value if hasattr(v, "value") else v))
    if pa.types.is_string(t):
        return "s(" + v + ")"
    if pa.types.is_binary(t) or pa.types.is_fixed_size_binary(t):
        return "x" + v.hex()
    if pa.types.is_struct(t):
        return "{" + ",".join(fmt(v[f.name], f.type) for f in t) + "}"
    if pa.types.is_list(t):
        return "[" + ",".join(fmt(x, t.value_type) for x in v) + "]"
    raise SystemExit("unhandled " + str(t))


def dump(batch):
    out = []
    for i in range(batch.num_rows):
        row = []
        for c in range(batch.num_columns):
            col = batch.column(c)
            t = col.type
            sc = col[i]
            v = sc.as_py() if not pa.types.is_timestamp(t) else (None if not sc.is_valid else sc.value)
            row.append(fmt(v, t))
        out.append(" | ".join(row))
    return out


def write(outdir, name, batches, deltas=False, unify=False):
    opts = pa.ipc.IpcWriteOptions(emit_dictionary_deltas=deltas)
    lines = []
    with pa.OSFile(f"{outdir}/{name}.arrow", "wb") as sink:
        with pa.ipc.new_stream(sink, batches[0].schema, options=opts) as w:
            for b in batches:
                w.write_batch(b)
                lines.append("batch")
                lines.extend(dump(b))
    open(f"{outdir}/{name}.txt", "w").write("\n".join(lines) + "\n")


def main():
    out = sys.argv[1]
    # plain types with nulls and metadata
    fields = [
        pa.field("i8", pa.int8()), pa.field("u16", pa.uint16()),
        pa.field("i32", pa.int32()), pa.field("u64", pa.uint64()),
        pa.field("i64", pa.int64(), metadata={"encoding": "delta"}),
        pa.field("f32", pa.float32()), pa.field("f64", pa.float64()),
        pa.field("b", pa.bool_()), pa.field("s", pa.string()),
        pa.field("y", pa.binary()), pa.field("fx", pa.binary(4)),
        pa.field("ts", pa.timestamp("ns", tz="UTC")),
        pa.field("st", pa.struct([pa.field("a", pa.int32()), pa.field("t", pa.string())])),
        pa.field("l", pa.list_(pa.uint64())),
    ]
    sch = pa.schema(fields)
    def mk(n, off):
        r = range(off, off + n)
        return pa.record_batch([
            pa.array([None if i % 4 == 0 else i - 5 for i in r], pa.int8()),
            pa.array([None if i % 5 == 1 else i * 100 for i in r], pa.uint16()),
            pa.array([None if i % 3 == 0 else -i * 70000 for i in r], pa.int32()),
            pa.array([None if i % 6 == 0 else (1 << 63) + i for i in r], pa.uint64()),
            pa.array([i * 1000003 - 5 for i in r], pa.int64()),
            pa.array([None if i % 2 else i * 0.5 for i in r], pa.float32()),
            pa.array([None if i % 7 == 3 else i / 3 for i in r], pa.float64()),
            pa.array([None if i % 3 == 1 else i % 2 == 0 for i in r], pa.bool_()),
            pa.array([None if i % 4 == 2 else "str é" + str(i) * (i % 3) for i in r], pa.string()),
            pa.array([None if i % 4 == 1 else bytes([i, 255, 0]) * (i % 3) for i in r], pa.binary()),
            pa.array([None if i % 5 == 2 else bytes([i, i, 1, 2]) for i in r], pa.binary(4)),
            pa.array([None if i % 4 == 3 else 1_700_000_000_000_000_000 + i for i in r], pa.timestamp("ns", tz="UTC")),
            pa.array([None if i % 4 == 0 else {"a": None if i % 3 == 0 else i, "t": "t" + str(i)} for i in r], sch.field("st").type),
            pa.array([None if i % 5 == 0 else list(range(i % 4)) for i in r], pa.list_(pa.uint64())),
        ], schema=sch)
    write(out, "plain", [mk(11, 0), mk(0, 11), mk(5, 20)])

    # dictionaries: default int32 index, u8 index, delta, replacement
    def dic(vals, idx, itype, vtype=pa.string()):
        return pa.DictionaryArray.from_arrays(pa.array(idx, itype), pa.array(vals, vtype))
    def dbatch(vals, idx, itype, vtype=pa.string()):
        a = dic(vals, idx, itype, vtype)
        return pa.record_batch([a, pa.array(list(range(len(idx))), pa.int32())],
                               names=["d", "n"])
    b1 = dbatch(["a", "bb", "ccc"], [0, 1, None, 2, 1], pa.int32())
    b2 = dbatch(["a", "bb", "ccc", "dddd"], [3, 3, 0, None, 2], pa.int32())
    write(out, "dict_delta", [b1, b2], deltas=True)
    r1 = dbatch(["a", "bb"], [0, 1, 1], pa.uint8())
    r2 = dbatch(["x", "y", "z"], [2, 0, None, 1], pa.uint8())
    write(out, "dict_replace", [r1, r2], deltas=False)
    i1 = dbatch([10, -20, 30], [0, 1, 2, None], pa.uint16(), pa.int64())
    i2 = dbatch([10, -20, 30, 1 << 40], [3, 3, 1], pa.uint16(), pa.int64())
    write(out, "dict_int", [i1, i2], deltas=True)
    y1 = dbatch([b"\x00\x01", b"zz"], [1, 0, 0], pa.uint8(), pa.binary())
    write(out, "dict_binary", [y1])
    f1 = dbatch([b"abcd", b"efgh"], [1, 0, None], pa.uint8(), pa.binary(4))
    write(out, "dict_fixed", [f1])
    # struct with a dictionary child
    t = pa.struct([pa.field("k", pa.dictionary(pa.uint8(), pa.string())), pa.field("v", pa.int32())])
    sa = pa.StructArray.from_arrays([dic(["p", "q"], [0, 1, 1, None], pa.uint8()), pa.array([1, 2, 3, 4], pa.int32())], fields=list(t))
    write(out, "dict_struct", [pa.record_batch([sa], names=["s"])])


main()
