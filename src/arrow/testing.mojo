"""Helpers shared by the arrow tests: write bytes to a file, run a checker."""

from std.python import Python

from .column import ArrayBuilder, Column
from .schema import Schema
from .writer import StreamWriter, RecordBatchBuilder


def write_file(path: String, data: List[UInt8]) raises:
    var py = Python.import_module("builtins")
    var ba = py.bytearray()
    for i in range(len(data)):
        ba.append(Int(data[i]))
    var f = py.open(path, "wb")
    _ = f.write(ba)
    _ = f.close()


def run_checker(script: String, path: String, scenario: String = "") raises:
    """Run `pixi run python3 -I tests/pyref/<script> <path> <scenario>`; raise on
    failure (checker output included in the error)."""
    var sp = Python.import_module("subprocess")
    var cmd = Python.list()
    cmd.append("pixi")
    cmd.append("run")
    cmd.append("python3")
    cmd.append("-I")
    cmd.append("tests/pyref/" + script)
    cmd.append(path)
    cmd.append(scenario)
    var r = sp.run(cmd, capture_output=True, text=True)
    if Int(py=r.returncode) != 0:
        raise Error(
            "checker "
            + script
            + " "
            + scenario
            + " failed:\n"
            + String(r.stdout)
            + String(r.stderr)
        )


def one_batch_stream(schema: Schema, batch: RecordBatchBuilder) raises -> List[UInt8]:
    """schema + one batch + EOS."""
    var w = StreamWriter()
    var out = w.write_schema(schema)
    out.extend(w.write_batch(batch))
    out.extend(w.finish())
    return out^


def bytes_of(s: String) -> List[UInt8]:
    var out = List[UInt8]()
    var b = s.as_bytes()
    for i in range(len(b)):
        out.append(b[i])
    return out^


def int_column(width: Int, vals: List[Int], null_rows: List[Int]) -> Column:
    """Fixed-width int column; rows listed in null_rows are null."""
    var b = ArrayBuilder.fixed(width)
    for i in range(len(vals)):
        var is_null = False
        for j in range(len(null_rows)):
            if null_rows[j] == i:
                is_null = True
        if is_null:
            b.append_null()
        else:
            b.append_int(vals[i])
    return b.finish()
