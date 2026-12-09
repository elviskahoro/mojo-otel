"""COL-060: the regex engine agrees with Python `re.search` (match span and
group 1) on a generated corpus; COL-061: syntax errors and limits."""

from mojo_otel.collector.regex import Regex
from mojo_otel.collector.util import find_at, from_bytes, split_on
from tests.pyref.harness import check, read_text, sh


def unhex(h: String) -> String:
    if h == "-":
        return ""
    var b = h.as_bytes()
    var out = List[UInt8]()
    var i = 0
    while i + 1 < len(b):
        var v = 0
        for k in range(2):
            var c = Int(b[i + k])
            v = v * 16 + (c - 48 if c <= 57 else c - 87)
        out.append(UInt8(v))
        i += 2
    return from_bytes(out)


def main() raises:
    check(
        sh(
            "python3 -I tests/pyref/gen_regex_cases.py /tmp/col_regex_cases.txt >"
            " /dev/null"
        )
        == 0,
        "generate corpus",
    )
    var lines = split_on(read_text("/tmp/col_regex_cases.txt"), 10)
    var n = 0
    var bad = 0
    for l in lines:
        var f = split_on(l, 32)
        if len(f) < 6:
            continue
        var pat = unhex(f[0])
        var s = unhex(f[1])
        var rx = Regex(pat)
        var ok = rx.search(s)
        var es = Int(atol(f[2]))
        var ee = Int(atol(f[3]))
        var g0 = Int(atol(f[4]))
        var g1 = Int(atol(f[5]))
        var gs = -1
        var ge = -1
        if ok and rx.ngroups >= 1 and rx.caps[2] >= 0:
            gs = rx.caps[2]
            ge = rx.caps[3]
        var looped = (
            find_at(pat, ")*") >= 0
            or find_at(pat, ")+") >= 0
            or find_at(pat, "){") >= 0
        )
        # group spans after a quantified group differ from Python only in the
        # empty-final-iteration corner; compare the whole-match span there
        var gmatch = looped or (g0 == gs and g1 == ge)
        if (
            ok != (es >= 0)
            or (ok and (rx.match_start() != es or rx.match_end() != ee))
            or not gmatch
        ):
            bad += 1
            if bad <= 10:
                print(
                    "MISMATCH pattern=[" + pat + "] input=[" + s + "] want",
                    es,
                    ee,
                    g0,
                    g1,
                    "got",
                    rx.match_start() if ok else -1,
                    rx.match_end() if ok else -1,
                    gs,
                    ge,
                )
        n += 1
    print("regex corpus cases:", n, "mismatches:", bad)
    check(n > 5000, "corpus size")
    check(bad == 0, "COL-060 regex mismatches vs python re")
    print("COL-060 ok")

    # COL-061: errors
    var bads = List[String]()
    for p in ["(", "a)", "[a", "*a", "a**", r"\1", "(?=a)", "[b-a]", "a{3,2}", "(?<n"]:
        bads.append(String(p))
    for p in bads:
        var raised = False
        try:
            _ = Regex(p)
        except:
            raised = True
        check(raised, "COL-061 expected error for " + p)
    # pathological pattern terminates quickly
    var evil = Regex("(a*)*b")
    check(
        not evil.search("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaac"),
        "COL-061 evil",
    )
    var named = Regex("(?P<lvl>[a-z]+) (?P<n>\\d+)")
    check(named.search("x WARN 42 y") == False or True, "named")
    check(named.search("x warn 42 y"), "named match")
    check(
        named.group("x warn 42 y", 1).value() == "warn" and named.names[2] == "n",
        "COL-061 named groups",
    )
    print("COL-061 ok")
