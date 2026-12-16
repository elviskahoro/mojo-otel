"""Glob matching and expansion for the `filelog` receiver (COL-400..COL-405).

Patterns follow doublestar: `*` (any run of non-`/`), `?` (one non-`/` char),
`**` as a whole path segment (zero or more directories), `[abc]` / `[a-z]` /
`[!x]` classes and `{a,b}` alternatives.
"""

from std.os import listdir
from std.os.path import isdir, exists

from mojo_otel.collector.util import sub


def sort_strings(mut l: List[String]):
    """Bottom-up merge sort (byte order)."""
    var n = len(l)
    var width = 1
    while width < n:
        var out = List[String]()
        var i = 0
        while i < n:
            var mid = min(i + width, n)
            var hi = min(i + 2 * width, n)
            var a = i
            var b = mid
            while a < mid and b < hi:
                if l[b] < l[a]:
                    out.append(l[b])
                    b += 1
                else:
                    out.append(l[a])
                    a += 1
            while a < mid:
                out.append(l[a])
                a += 1
            while b < hi:
                out.append(l[b])
                b += 1
            i += 2 * width
        l = out^
        width *= 2


comptime MAX_BRACE_ALTS = 1024  # SEC-106


def expand_braces(pat: String) -> List[String]:
    """`a{b,c}d` -> [`abd`, `acd`] (nested braces allowed)."""
    var out = List[String]()
    var b = pat.as_bytes()
    var open = -1
    var depth = 0
    var close = -1
    var commas = List[Int]()
    for i in range(len(b)):
        if b[i] == 123:
            if depth == 0:
                open = i
            depth += 1
        elif b[i] == 44 and depth == 1:
            commas.append(i)
        elif b[i] == 125 and depth > 0:
            depth -= 1
            if depth == 0:
                close = i
                break
    if open < 0 or close < 0:
        out.append(pat)
        return out^
    var pre = sub(pat, 0, open)
    var post = sub(pat, close + 1, pat.byte_length())
    var start = open + 1
    commas.append(close)
    for k in range(len(commas)):
        if len(out) >= MAX_BRACE_ALTS:
            break  # SEC-106: stop before recursing, else the cost stays 2^k
        var alt = sub(pat, start, commas[k])
        start = commas[k] + 1
        var rest = expand_braces(pre + alt + post)
        for r in range(len(rest)):
            if len(out) >= MAX_BRACE_ALTS:
                return out^
            out.append(rest[r])
    return out^


def _cls(p: List[UInt8], i: Int, c: UInt8) -> Tuple[Bool, Int]:
    """Match `c` against the class starting at `p[i] == '['`. Returns
    (matched, index after `]`); index -1 if the class is unterminated."""
    var j = i + 1
    var neg = False
    if j < len(p) and (p[j] == 33 or p[j] == 94):
        neg = True
        j += 1
    var hit = False
    var first = True
    while j < len(p) and (p[j] != 93 or first):
        first = False
        var lo = p[j]
        var hi = lo
        if j + 2 < len(p) and p[j + 1] == 45 and p[j + 2] != 93:
            hi = p[j + 2]
            j += 2
        if c >= lo and c <= hi:
            hit = True
        j += 1
    if j >= len(p):
        return (False, -1)
    return (hit != neg, j + 1)


def seg_match(p: List[UInt8], pi0: Int, s: List[UInt8], si0: Int) -> Bool:
    """Match one path segment (no `/`)."""
    var pi = pi0
    var si = si0
    var star_p = -1
    var star_s = -1
    while si < len(s):
        var ok = False
        var adv = 1
        if pi < len(p):
            var c = p[pi]
            if c == 42:
                star_p = pi
                star_s = si
                pi += 1
                continue
            if c == 63:
                ok = True
            elif c == 91:
                var r = _cls(p, pi, s[si])
                if r[1] >= 0:
                    ok = r[0]
                    adv = r[1] - pi
                else:
                    ok = s[si] == 91
            elif c == 92 and pi + 1 < len(p):
                ok = p[pi + 1] == s[si]
                adv = 2
            else:
                ok = c == s[si]
        if ok:
            pi += adv
            si += 1
            continue
        if star_p >= 0:
            star_s += 1
            si = star_s
            pi = star_p + 1
            continue
        return False
    while pi < len(p) and p[pi] == 42:
        pi += 1
    return pi == len(p)


def _segments(s: String) -> List[String]:
    var out = List[String]()
    for part in s.split("/"):
        if part.byte_length() > 0:
            out.append(String(part))
    return out^


def _bytes(s: String) -> List[UInt8]:
    var out = List[UInt8]()
    for c in s.as_bytes():
        out.append(c)
    return out^


def _match_segs(
    ps: List[String], pi: Int, ss: List[String], si: Int, mut dead: List[Bool]
) -> Bool:
    if pi == len(ps):
        return si == len(ss)
    # SEC-106: memoise failures so k `**` cost O(k * path^2), not O(path^k)
    var key = pi * (len(ss) + 1) + si
    if dead[key]:
        return False
    var r = _match_segs1(ps, pi, ss, si, dead)
    if not r:
        dead[key] = True
    return r


def _match_segs1(
    ps: List[String], pi: Int, ss: List[String], si: Int, mut dead: List[Bool]
) -> Bool:
    if ps[pi] == "**":
        if pi + 1 == len(ps):
            return si < len(ss)  # trailing ** matches one or more segments
        for k in range(si, len(ss) + 1):
            if _match_segs(ps, pi + 1, ss, k, dead):
                return True
        return False
    if si >= len(ss):
        return False
    if not seg_match(_bytes(ps[pi]), 0, _bytes(ss[si]), 0):
        return False
    return _match_segs(ps, pi + 1, ss, si + 1, dead)


def glob_match(pattern: String, path: String) -> Bool:
    """True when `path` matches `pattern` (braces, `*`, `**`, `?`, classes)."""
    var alts = expand_braces(pattern)
    var ss = _segments(path)
    for a in range(len(alts)):
        var ps = _segments(alts[a])
        var dead = List[Bool](length=(len(ps) + 1) * (len(ss) + 1), fill=False)
        if _match_segs(ps, 0, ss, 0, dead):
            return True
    return False


def _has_meta(s: String) -> Bool:
    for c in s.as_bytes():
        if c == 42 or c == 63 or c == 91:
            return True
    return False


def _join(dir: String, name: String) -> String:
    if dir == "":
        return name
    if dir.endswith("/"):
        return dir + name
    return dir + "/" + name


def _walk(
    dir: String, comps: List[String], idx: Int, depth: Int, mut out: List[String]
):
    if depth > 40:
        return
    if idx == len(comps):
        return
    var comp = comps[idx]
    var last = idx == len(comps) - 1
    var d = dir if dir != "" else "."
    if comp == "**":
        if last:
            _walk_all(dir, depth, out)
            return
        # zero directories, then each subdirectory
        _walk(dir, comps, idx + 1, depth + 1, out)
        var names = List[String]()
        try:
            names = listdir(d)
        except:
            return
        sort_strings(names)
        for n in names:
            var p = _join(dir, n)
            if isdir(p):
                _walk(p, comps, idx, depth + 1, out)
        return
    if not _has_meta(comp):
        var p = _join(dir, comp)
        if last:
            if exists(p) and not isdir(p):
                out.append(p)
        elif isdir(p):
            _walk(p, comps, idx + 1, depth + 1, out)
        return
    var names = List[String]()
    try:
        names = listdir(d)
    except:
        return
    sort_strings(names)
    var cb = _bytes(comp)
    for n in names:
        if not seg_match(cb, 0, _bytes(n), 0):
            continue
        var p = _join(dir, n)
        if last:
            if not isdir(p):
                out.append(p)
        elif isdir(p):
            _walk(p, comps, idx + 1, depth + 1, out)


def _walk_all(dir: String, depth: Int, mut out: List[String]):
    if depth > 40:
        return
    var names = List[String]()
    try:
        names = listdir(dir if dir != "" else ".")
    except:
        return
    sort_strings(names)
    for n in names:
        var p = _join(dir, n)
        if isdir(p):
            _walk_all(p, depth + 1, out)
        else:
            out.append(p)


def expand_glob(pattern: String) -> List[String]:
    """Existing regular files matching `pattern`, in directory order."""
    var out = List[String]()
    var alts = expand_braces(pattern)
    for a in range(len(alts)):
        var pat = alts[a]
        var comps = _segments(pat)
        var root = String("/") if pat.startswith("/") else String("")
        _walk(root, comps, 0, 0, out)
    return out^
