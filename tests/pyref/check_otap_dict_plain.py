"""usage: check_otap_dict_plain.py PREFIX 'NBATCH N'. OTAP-DICT-004: with N
distinct attribute keys (> 65536) the key column goes u8 -> u16 -> plain Utf8;
every width change is a schema reset (new schema_id) and all keys survive."""
import sys, os
sys.path.insert(0, os.path.dirname(__file__))
from check_dict_lib import *

prefix = sys.argv[1]
nb, n = (int(x) for x in sys.argv[2].split())
st = streams(load_bars(prefix, nb))
at = st[31]
widths = [col_widths(t, "key") for _, t in at]
assert widths == ["u8", "u16", "plain"], widths
assert str(at[-1][1].schema.field("key").type) == "string"
keys = []
for _, t in at:
    keys += t.column("key").to_pylist()
assert sorted(keys) == sorted(f"pk{i}" for i in range(n))
print("check_otap_dict_plain ok", [s for s, _ in at])
