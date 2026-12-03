"""Shared helpers for the dictionary-encoding checkers."""
import os, sys
sys.path.insert(0, os.path.dirname(__file__))
import pyarrow as pa
from arrow_pb import BatchArrowRecords

BASE = 1_700_000_000_000_000_000


def attrs_of(i):
    """Mirror of dict_attrs() in dict_data.mojo as {key: python value}."""
    return {f"k{i % 10}": f"v{i % 5}", f"dyn.{i}": i, "s": f"val-{i}"}


def load_bars(prefix, n):
    bars = []
    for j in range(n):
        m = BatchArrowRecords()
        m.ParseFromString(open(f"{prefix}{j}.pb", "rb").read())
        bars.append(m)
    return bars


def streams(bars):
    """{payload type: [(schema_id, table), ...]} one entry per IPC stream, in
    the order the streams started. Payloads sharing a schema_id form one
    stream (no repeated schema message)."""
    raw = {}
    for b in bars:
        for pl in b.arrow_payloads:
            lst = raw.setdefault(pl.type, [])
            if lst and lst[-1][0] == pl.schema_id:
                lst[-1][1].append(pl.record)
            else:
                assert all(s != pl.schema_id for s, _ in lst), "schema_id reused"
                lst.append((pl.schema_id, [pl.record]))
    out = {}
    for t, lst in raw.items():
        out[t] = []
        for sid, recs in lst:
            data = b"".join(recs) + b"\xff\xff\xff\xff\x00\x00\x00\x00"
            out[t].append((sid, pa.ipc.open_stream(data).read_all()))
    return out


def width(field):
    """'u8' / 'u16' for a dictionary field, 'plain' otherwise."""
    t = field.type
    if pa.types.is_dictionary(t):
        return "u%d" % t.index_type.bit_width
    return "plain"


def col_widths(tbl, name):
    f = tbl.schema.field(name.split(".")[0])
    for part in name.split(".")[1:]:
        f = f.type.field(part)
    return width(f)


def expected_attr_rows(n):
    """Multiset of (key, type, value) for n records."""
    rows = []
    for i in range(n):
        for k, v in attrs_of(i).items():
            rows.append((k, 1 if isinstance(v, str) else 2, v))
    return sorted(rows)


def attr_rows(tables):
    rows = []
    for t in tables:
        for r in t.to_pylist():
            v = r["str"] if r["type"] == 1 else r["int"]
            rows.append((r["key"], r["type"], v))
    return sorted(rows)
