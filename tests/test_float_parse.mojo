"""COL-FLT-001..003: `parse_float` (YAML config, OTLP/JSON bodies, OTTL literals).

001: the result is bit-for-bit what Python's float() gives, on a corpus of boundary cases
     (rounding ties, subnormals, overflow, 20,000-digit strings) and random decimal strings.
002: syntax that is not a decimal number is rejected.
003: no case takes long: a hand-rolled version spun for an hour on `1e99999999999` (reachable
     from untrusted JSON), so every case must finish in well under a second.
"""

from std.memory import bitcast
from std.time import monotonic
from mojo_otel.collector.yaml import parse_float
from tests.pyref.harness import check, read_text, sh

comptime CASES = "/tmp/mo_float_cases.tsv"


def hex_val(c: Int) -> Int:
    if c >= 48 and c <= 57:
        return c - 48
    return c - 87  # a-f


def parse_bits(h: String) -> UInt64:
    var v = UInt64(0)
    for b in h.as_bytes():
        v = (v << 4) | UInt64(hex_val(Int(b)))
    return v


def main() raises:
    check(
        sh("python3 -I tests/pyref/float_cases.py " + CASES + " > /dev/null") == 0,
        "generate the float corpus",
    )
    var lines = read_text(CASES).split("\n")
    var n = 0
    var bad_value = 0
    var bad_reject = 0
    var slow = 0
    var shown = 0
    for li in range(len(lines)):
        var line = String(lines[li])
        if line.byte_length() == 0:
            continue
        var tab = line.find("\t")
        if not tab:
            continue
        var text = String(line[byte = : tab.value()])
        var want = String(line[byte = tab.value() + 1 :])
        var t0 = monotonic()
        var r = parse_float(text)
        var ms = Int((monotonic() - t0) // 1_000_000)
        n += 1
        if ms > 250:
            slow += 1
            if shown < 10:
                print("SLOW", ms, "ms:", String(text[byte=:40]))
                shown += 1
        if want == "-":
            if r:
                bad_reject += 1
                if shown < 10:
                    print("accepted but must be rejected:", text)
                    shown += 1
            continue
        if not r:
            bad_value += 1
            if shown < 10:
                print("rejected but is a number:", String(text[byte=:60]))
                shown += 1
            continue
        var got = bitcast[DType.uint64](r.value())
        if got != parse_bits(want):
            bad_value += 1
            if shown < 10:
                print(
                    "value differs:",
                    String(text[byte=:60]),
                    "got",
                    hex(got),
                    "want",
                    want,
                )
                shown += 1
    print("cases:", n)
    check(
        bad_value == 0,
        "COL-FLT-001 " + String(bad_value) + " values differ from Python",
    )
    check(
        bad_reject == 0,
        "COL-FLT-002 " + String(bad_reject) + " invalid texts were accepted",
    )
    check(slow == 0, "COL-FLT-003 " + String(slow) + " cases were slow")
    check(n > 5000, "COL-FLT corpus too small: " + String(n))
    print("COL-FLT-001..003 ok")
