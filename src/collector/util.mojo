"""Small string/env/time helpers shared by the collector (COL-*)."""

from std.os import getenv as os_getenv, setenv as os_setenv
from std.time import monotonic

from mojo_otel.mem import byte_at, cstr


def sub(s: String, a: Int, b: Int) -> String:
    """Bytes [a, b) of `s` (clamped)."""
    var n = s.byte_length()
    var lo = a if a > 0 else 0
    var hi = b if b < n else n
    if lo >= hi:
        return String("")
    return String(s[byte=lo:hi])


def from_bytes(b: List[UInt8]) -> String:
    return String(from_utf8_lossy=Span(b))


def is_space(c: UInt8) -> Bool:
    return c == 32 or c == 9 or c == 10 or c == 13


def trim(s: String) -> String:
    var b = s.as_bytes()
    var lo = 0
    var hi = len(b)
    while lo < hi and is_space(b[lo]):
        lo += 1
    while hi > lo and is_space(b[hi - 1]):
        hi -= 1
    return sub(s, lo, hi)


def starts_with(s: String, p: String) -> Bool:
    var a = s.as_bytes()
    var b = p.as_bytes()
    if len(b) > len(a):
        return False
    for i in range(len(b)):
        if a[i] != b[i]:
            return False
    return True


def find_at(s: String, p: String, start: Int = 0) -> Int:
    """Byte index of the first occurrence of `p` at or after `start`, or -1."""
    var a = s.as_bytes()
    var b = p.as_bytes()
    var n = len(a)
    var m = len(b)
    var i = start
    while i + m <= n:
        var ok = True
        for k in range(m):
            if a[i + k] != b[k]:
                ok = False
                break
        if ok:
            return i
        i += 1
    return -1


def split_on(s: String, sep: UInt8) -> List[String]:
    var out = List[String]()
    var b = s.as_bytes()
    var start = 0
    for i in range(len(b)):
        if b[i] == sep:
            out.append(sub(s, start, i))
            start = i + 1
    out.append(sub(s, start, len(b)))
    return out^


def lower(s: String) -> String:
    var out = List[UInt8]()
    for c in s.as_bytes():
        out.append(c + 32 if c >= 65 and c <= 90 else c)
    return from_bytes(out)


def upper(s: String) -> String:
    var out = List[UInt8]()
    for c in s.as_bytes():
        out.append(c - 32 if c >= 97 and c <= 122 else c)
    return from_bytes(out)


def getenv_opt(name: String) -> Optional[String]:
    var v = os_getenv(name, "\x01unset\x01")
    if v == "\x01unset\x01":
        return None
    return v


def setenv(name: String, value: String):
    _ = os_setenv(name, value, True)


def mono_ms() -> Int:
    """Monotonic clock in milliseconds."""
    return Int(monotonic()) // 1000000


def hex_of(b: List[UInt8]) -> String:
    var d = "0123456789abcdef".as_bytes()
    var out = List[UInt8]()
    for x in b:
        out.append(d[Int(x >> 4)])
        out.append(d[Int(x & 15)])
    return from_bytes(out)
