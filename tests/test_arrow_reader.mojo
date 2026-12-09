"""OTAP-DEC-020..026: the pure-Mojo Arrow IPC reader reads pyarrow-written
streams (tests/pyref/gen_ipc_streams.py): ints of every width, floats, bool,
Utf8, Binary, FixedSizeBinary, Timestamp, Struct, List, nulls, field metadata,
dictionaries over Utf8 / Binary / FixedSizeBinary / Int64 with int32, uint8 and
uint16 indices, delta dictionaries (020: plain, 021: delta, 022: replacement,
023: integer, 024: binary, 025: fixed, 026: nested in a struct), and rejects
truncated streams with an error."""

from mojo_otel.arrow import *
from mojo_otel.arrow.reader import ArrowArray, IpcReader
from mojo_otel.arrow.schema import (
    K_INT,
    K_FLOAT64,
    K_FLOAT32,
    K_BOOL,
    K_UTF8,
    K_BINARY,
    K_FIXED_BINARY,
    K_TIMESTAMP,
    K_STRUCT,
    K_LIST,
)
from mojo_otel.arrow.testing import one_batch_stream
from mojo_otel.otap.decode.canon import hex
from std.memory import bitcast
from tests.pyref.harness import check, read_text, sh


def cell(a: ArrowArray, i: Int) raises -> String:
    if not a.valid_at(i):
        return "null"
    var k = a.kind
    if k == K_INT:
        if a.width == 8 and not a.signed:
            return String(UInt64(a.int_at(i)))
        return String(a.int_at(i))
    if k == K_TIMESTAMP:
        return String(a.int_at(i))
    if k == K_FLOAT64 or k == K_FLOAT32:
        return "d" + String(bitcast[DType.uint64](a.f64_at(i)))
    if k == K_BOOL:
        return "true" if a.bool_at(i) else "false"
    if k == K_UTF8:
        return "s(" + a.str_at(i) + ")"
    if k == K_BINARY or k == K_FIXED_BINARY:
        return "x" + hex(a.bytes_at(i))
    if k == K_STRUCT:
        var s = String("{")
        for c in range(len(a.children)):
            if c > 0:
                s += ","
            s += cell(a.children[c][], i)
        return s + "}"
    if k == K_LIST:
        var s = String("[")
        for j in range(a.offs[i], a.offs[i + 1]):
            if j > a.offs[i]:
                s += ","
            s += cell(a.children[0][], j)
        return s + "]"
    raise Error("cell: unhandled kind")


def check_file(name: String) raises:
    var path = "/tmp/otapdec_py/" + name
    var raw = List[UInt8]()
    with open(path + ".arrow", "r") as f:
        raw = f.read_bytes()
    var r = IpcReader()
    var batches = r.read(raw)
    var got = String("")
    for b in range(len(batches)):
        got += "batch\n"
        for row in range(batches[b].num_rows):
            for c in range(len(batches[b].columns)):
                if c > 0:
                    got += " | "
                got += cell(batches[b].columns[c][], row)
            got += "\n"
    var want = read_text(path + ".txt")
    if got != want:
        var gl = got.split("\n")
        var wl = want.split("\n")
        for i in range(min(len(gl), len(wl))):
            if gl[i] != wl[i]:
                raise Error(
                    name
                    + " line "
                    + String(i)
                    + ":\n got  "
                    + String(gl[i])
                    + "\n want "
                    + String(wl[i])
                )
        raise Error(name + ": line counts differ")
    # truncation must raise, never crash
    var errs = 0
    var cut = 1
    while cut < len(raw) - 8:
        var part = List[UInt8]()
        for k in range(cut):
            part.append(raw[k])
        var r2 = IpcReader()
        try:
            _ = r2.read(part)
        except:
            errs += 1
        cut += 1 + len(raw) // 60
    check(errs > 0, name + ": truncated streams are rejected")


def main() raises:
    check(
        sh(
            "mkdir -p /tmp/otapdec_py && python3 -I tests/pyref/gen_ipc_streams.py"
            " /tmp/otapdec_py"
        )
        == 0,
        "pyarrow generator",
    )
    check_file("plain")
    print("OTAP-DEC-020 ok")
    check_file("dict_delta")
    print("OTAP-DEC-021 ok")
    check_file("dict_replace")
    print("OTAP-DEC-022 ok")
    check_file("dict_int")
    print("OTAP-DEC-023 ok")
    check_file("dict_binary")
    print("OTAP-DEC-024 ok")
    check_file("dict_fixed")
    print("OTAP-DEC-025 ok")
    check_file("dict_struct")
    print("OTAP-DEC-026 ok")
    # our own writer's stream
    var s = Schema()
    s.add_field(int_field("a", 32, True))
    var b = RecordBatchBuilder()
    var ab = ArrayBuilder.fixed(4)
    ab.append_int(-7)
    b.add_column(ab.finish())
    var r = IpcReader()
    var bs = r.read(one_batch_stream(s, b))
    check(len(bs) == 1 and bs[0].columns[0][].int_at(0) == -7, "own writer stream")
