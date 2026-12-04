"""Generate regex cases for tests/test_collector_regex.mojo: python `re` is the
oracle, configured to match Go RE2 where the dialects differ (re.ASCII for
\\w \\d \\s \\b; RE2's `$` is Python's `\\Z`: end of text only).
Line: hex(pattern) hex(input) start end g1start g1end (-1 = none)."""
import random
import re
import signal
import sys


class _TO(Exception):
    pass


def _alarm(*a):
    raise _TO()


signal.signal(signal.SIGALRM, _alarm)

random.seed(20260101)
ATOMS = ["a", "b", "c", "x", ".", "[ab]", "[^a]", "[a-c]", r"\d", r"\w", r"\s", r"\W", "_", "é", "1"]


def gen(depth=0):
    n = random.randint(1, 3)
    parts = []
    for _ in range(n):
        r = random.random()
        if depth < 2 and r < 0.2:
            inner = gen(depth + 1)
            if random.random() < 0.3:
                inner += "|" + gen(depth + 1)
            a = random.choice(["(%s)", "(?:%s)", "(?P<g>%s)"]) % inner
        else:
            a = random.choice(ATOMS)
        q = random.random()
        if q < 0.15:
            a += "*"
        elif q < 0.3:
            a += "+"
        elif q < 0.4:
            a += "?"
        elif q < 0.45:
            a += "{%d,%d}" % (random.randint(0, 2), random.randint(2, 3))
        elif q < 0.5:
            a += "{2}"
        if q < 0.5 and q >= 0.4 or (q < 0.4 and random.random() < 0.15):
            a += "?" if not a.endswith("?") or a.endswith("}") else ""
        parts.append(a)
    s = "".join(parts)
    if depth == 0:
        if random.random() < 0.15:
            s = "^" + s
        if random.random() < 0.15:
            s += "$"
        if random.random() < 0.1:
            s = r"\b" + s
        if random.random() < 0.2:
            s += "|" + gen(1)
        if random.random() < 0.15:
            s = "(?i)" + s
    return s


FIXED = [
    r"(?i)(alert|crit|emerg|fatal)", r"(?i)(error|err)", r"(?P<0>(\{\s*\".*\}))",
    r"(?i)(?P<0>\b(alert|crit|emerg|fatal|error|err|warn|notice|debug|dbug|trace))",
    r"^a.*c$", r"(a*)*b", r"(a|ab)(c|bcd)(d*)", r"x*", r"", r"a{2,3}?", r"\bfoo\b",
]
INPUT_CH = "abcx _1\nAB-é"


def main():
    out = open(sys.argv[1], "w")
    pats = FIXED[:]
    while len(pats) < 1500:
        pats.append(gen())
    n = 0
    for p in pats:
        try:
            rx = re.compile(p.replace("$", r"\Z"), re.ASCII)
        except re.error:
            continue
        inputs = ["", "abc", "ERROR: Fatal x {  \"a\": 1} done", "a foo b", "xabcabcd é"]
        for _ in range(6):
            inputs.append("".join(random.choice(INPUT_CH) for _ in range(random.randint(0, 12))))
        for s in inputs:
            signal.setitimer(signal.ITIMER_REAL, 0.2)
            try:
                m = rx.search(s)
            except _TO:
                continue
            finally:
                signal.setitimer(signal.ITIMER_REAL, 0)
            if m:
                sb = len(s[: m.start()].encode())
                eb = len(s[: m.end()].encode())
                if rx.groups >= 1 and m.start(1) >= 0:
                    g0 = len(s[: m.start(1)].encode())
                    g1 = len(s[: m.end(1)].encode())
                else:
                    g0 = g1 = -1
            else:
                sb = eb = g0 = g1 = -1
            out.write("%s %s %d %d %d %d\n" % (p.encode().hex() or "-", s.encode().hex() or "-", sb, eb, g0, g1))
            n += 1
    print(n)


main()
