"""Print `name hex` lines: reference protobuf encodings for test_proto_*.mojo."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from arrow_pb import ArrowPayload, BatchArrowRecords, BatchStatus  # noqa: E402


def payload(n, seed=0):
    out = bytearray()
    x = seed * 7919 + 13
    for _ in range(n):
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        out.append((x >> 16) & 0xFF)
    return bytes(out)


def emit(name, msg):
    print(name, msg.SerializeToString().hex() or "-")


emit("bar_empty", BatchArrowRecords())

b = BatchArrowRecords(batch_id=1)
p = b.arrow_payloads.add(); p.schema_id = "schema-1"; p.type = 30; p.record = payload(5, 1)
emit("bar_one", b)

b = BatchArrowRecords(batch_id=-1, headers=payload(20, 9))
for i, (sid, t, n) in enumerate([("a", 1, 300), ("logs/v2", 30, 0), ("zz" * 70, 45, 129)]):
    p = b.arrow_payloads.add(); p.schema_id = sid; p.type = t; p.record = payload(n, i)
emit("bar_multi", b)

emit("bar_bigid", BatchArrowRecords(batch_id=(1 << 62) + 12345))
emit("bar_minid", BatchArrowRecords(batch_id=-(1 << 63)))

b = BatchArrowRecords(batch_id=3)
p = b.arrow_payloads.add(); p.type = 0
p = b.arrow_payloads.add(); p.schema_id = "x"; p.type = 11; p.record = payload(70000, 4)
emit("bar_big", b)

emit("st_ok", BatchStatus(batch_id=0))
emit("st_err", BatchStatus(batch_id=7, status_code=14, status_message="unavailable: slow é"))
emit("st_all_codes", BatchStatus(batch_id=123456789012, status_code=16, status_message="m"))
emit("pl_basic", ArrowPayload(schema_id="s", type=26, record=b"\x00\xff"))
