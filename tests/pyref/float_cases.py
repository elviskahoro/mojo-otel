"""Write the parse_float differential corpus: `text<TAB>bits` lines, bits being the IEEE-754
double Python's float() gives (hex, 16 digits), or `-` when the text must be rejected.
usage: float_cases.py OUT"""
import random, struct, sys

def bits(x):
    return struct.pack(">d", x).hex()

fixed = [
    "0", "-0", "+0.0", "0.75", "0.1", "0.2", "0.3", "1", "-1.5", "2e3", "2E3", "1e+5", "1E-5", ".5", "5.", "+.5e1",
    "00012.50", "1e23", "8.41e21", "9007199254740993", "9007199254740992", "9007199254740995",
    "2.2250738585072011e-308", "2.2250738585072014e-308", "4.9406564584124654e-324",
    "2.4703282292062327e-324", "2.4703282292062328e-324", "5e-324", "1e-324",
    "1.7976931348623157e308", "1.7976931348623158e308", "1.7976931348623159e308", "1e309", "-1e309", "1e400",
    "1e-400", "-1e-400", "0.000000000000000000001", "123456789012345678901234567890",
    "0.1000000000000000055511151231257827", "0.1000000000000000055511151231257828",
    "1e99999999999", "1e999999999999999999", "1e99999999999999999999999999", "-1e99999999999999999999999999",
    "1e-99999999999999999999999999", "0e99999999999999999999999999", "0.0e-99999999999999999999999999",
    "1" + "0" * 400, "0." + "0" * 400 + "1", "0." + "0" * 400 + "1e400", "1" + "0" * 400 + "e-400",
    "1" + "0" * 20000, "0." + "9" * 20000, "3." + "1" * 5000 + "e5",
]
bad = ["", "-", "+", ".", "e5", "1e", "1e+", "1e-", "1.2.3", "1_0", "0x10", "nan", "inf", "-inf", "1f", " 1", "1 ",
       "--1", "1e5.5", "1,5", "١٢", "1e5e5", "+-1", "1.e", ".e1"]

rnd = random.Random(20260209)
rand = []
for _ in range(3000):
    nd = rnd.randint(1, 40)
    ds = "".join(rnd.choice("0123456789") for _ in range(nd))
    p = rnd.randint(0, nd)
    txt = ds[:p] + ("." + ds[p:] if p < nd or rnd.random() < 0.2 else "")
    if txt in ("", ".") or not any(c.isdigit() for c in txt):
        txt = "1" + txt
    if rnd.random() < 0.6:
        txt += rnd.choice("eE") + rnd.choice(["", "+", "-"]) + str(rnd.randint(0, 340))
    if rnd.random() < 0.2:
        txt = rnd.choice("+-") + txt
    rand.append(txt)
for _ in range(2000):  # shortest repr of random doubles: must round-trip exactly
    x = struct.unpack(">d", struct.pack(">Q", rnd.getrandbits(64)))[0]
    if x != x or x in (float("inf"), float("-inf")):
        continue
    rand.append(repr(x))

with open(sys.argv[1], "w") as f:
    for t in fixed + rand:
        f.write(t + "\t" + bits(float(t)) + "\n")
    for t in bad:
        f.write(t + "\t-\n")
print("cases:", len(fixed) + len(rand) + len(bad))
