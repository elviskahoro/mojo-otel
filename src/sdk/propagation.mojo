"""W3C Trace Context propagation (SDK-TRACE-*): `traceparent` / `tracestate`."""

from std.collections import Dict, Optional


struct SpanContext(Copyable, Movable):
    """Identifies a span for parenting and propagation. Invalid when the ids are
    empty (the default), which makes a span a root."""

    var trace_id: List[UInt8]  # 16 bytes
    var span_id: List[UInt8]  # 8 bytes
    var trace_flags: Int
    var trace_state: String  # raw `tracestate` header, passed through
    var is_remote: Bool

    def __init__(out self):
        self.trace_id = List[UInt8]()
        self.span_id = List[UInt8]()
        self.trace_flags = 0
        self.trace_state = ""
        self.is_remote = False

    def __init__(
        out self,
        var trace_id: List[UInt8],
        var span_id: List[UInt8],
        trace_flags: Int = 1,
        trace_state: String = "",
        is_remote: Bool = False,
    ):
        self.trace_id = trace_id^
        self.span_id = span_id^
        self.trace_flags = trace_flags
        self.trace_state = trace_state
        self.is_remote = is_remote

    def is_valid(self) -> Bool:
        return (
            len(self.trace_id) == 16
            and len(self.span_id) == 8
            and not _all_zero(self.trace_id)
            and not _all_zero(self.span_id)
        )

    def is_sampled(self) -> Bool:
        return (self.trace_flags & 1) == 1


def _all_zero(b: List[UInt8]) -> Bool:
    for i in range(len(b)):
        if b[i] != 0:
            return False
    return True


def to_hex(b: List[UInt8]) -> String:
    var digits = "0123456789abcdef"
    var d = digits.as_bytes()
    var out = String()
    for i in range(len(b)):
        var v = Int(b[i])
        out += chr(Int(d[v >> 4]))
        out += chr(Int(d[v & 15]))
    return out


def _nib(c: Int) -> Int:
    """Lowercase hex digit value, or -1."""
    if c >= 48 and c <= 57:
        return c - 48
    if c >= 97 and c <= 102:
        return c - 87
    return -1


def _hex_bytes(s: Span[UInt8, _], start: Int, n: Int) -> Optional[List[UInt8]]:
    """Decode n bytes of lowercase hex from s[start : start + 2n]."""
    var out = List[UInt8]()
    for i in range(n):
        var hi = _nib(Int(s[start + 2 * i]))
        var lo = _nib(Int(s[start + 2 * i + 1]))
        if hi < 0 or lo < 0:
            return None
        out.append(UInt8(hi * 16 + lo))
    return out^


def _is_lcalpha(c: Int) -> Bool:
    return c >= 97 and c <= 122


def _is_digit(c: Int) -> Bool:
    return c >= 48 and c <= 57


def _is_key_tail(c: Int) -> Bool:
    # lcalpha / DIGIT / "_" / "-" / "*" / "/"
    return (
        _is_lcalpha(c) or _is_digit(c) or c == 95 or c == 45 or c == 42 or c == 47
    )


def _valid_key(s: Span[UInt8, _], a: Int, b: Int) -> Bool:
    """W3C tracestate key s[a:b]: `simple-key` (lcalpha, up to 256 chars) or
    `tenant@system` (tenant <= 241 chars starting lcalpha/digit, system <= 14
    chars starting lcalpha)."""
    var n = b - a
    if n <= 0 or n > 256 + 1 + 14:
        return False
    var at = -1
    for i in range(a, b):
        var c = Int(s[i])
        if c == 64:
            if at >= 0:
                return False
            at = i
        elif not _is_key_tail(c):
            return False
    if at < 0:
        return n <= 256 and _is_lcalpha(Int(s[a]))
    var tenant = at - a
    var system = b - at - 1
    if tenant < 1 or tenant > 241 or system < 1 or system > 14:
        return False
    if not (_is_lcalpha(Int(s[a])) or _is_digit(Int(s[a]))):
        return False
    return _is_lcalpha(Int(s[at + 1]))


def _valid_value(s: Span[UInt8, _], a: Int, b: Int) -> Bool:
    """1..256 chars in 0x20-0x7E except `,` and `=`, not ending in a space."""
    var n = b - a
    if n < 1 or n > 256:
        return False
    for i in range(a, b):
        var c = Int(s[i])
        if c < 0x20 or c > 0x7E or c == 44 or c == 61:
            return False
    return Int(s[b - 1]) != 0x20


def normalize_tracestate(header: String) -> Optional[String]:
    """Validate a `tracestate` header per W3C Trace Context: comma separated
    `key=value` members (optional space/tab around members, empty members
    skipped), at most 32 members, valid key and value syntax, no duplicate
    keys. Returns the header with whitespace trimmed (members joined by `,`),
    or None when invalid."""
    var s = header.as_bytes()
    var n = len(s)
    var out = String()
    var count = 0
    var keys = List[String]()
    var i = 0
    while i <= n:
        var j = i
        while j < n and Int(s[j]) != 44:
            j += 1
        var a = i
        var b = j
        while a < b and (Int(s[a]) == 32 or Int(s[a]) == 9):
            a += 1
        while b > a and (Int(s[b - 1]) == 32 or Int(s[b - 1]) == 9):
            b -= 1
        if b > a:
            var eq = -1
            for k in range(a, b):
                if Int(s[k]) == 61:
                    eq = k
                    break
            if eq < 0 or not _valid_key(s, a, eq) or not _valid_value(s, eq + 1, b):
                return None
            var key = String()
            var member = String()
            for k in range(a, b):
                member += chr(Int(s[k]))
                if k < eq:
                    key += chr(Int(s[k]))
            for k in range(len(keys)):
                if keys[k] == key:
                    return None
            keys.append(key^)
            count += 1
            if count > 32:
                return None
            if count > 1:
                out += ","
            out += member
        i = j + 1
    return out^


def is_valid_tracestate(header: String) -> Bool:
    var r = normalize_tracestate(header)
    return Bool(r)


def format_traceparent(ctx: SpanContext) -> String:
    var f = ctx.trace_flags & 0xFF
    var fb = List[UInt8]()
    fb.append(UInt8(f))
    var flags = to_hex(fb)
    return "00-" + to_hex(ctx.trace_id) + "-" + to_hex(ctx.span_id) + "-" + flags


def parse_traceparent(
    header: String, trace_state: String = ""
) -> Optional[SpanContext]:
    """Parse a `traceparent` header. None when malformed (bad lengths, uppercase
    or non-hex digits, all-zero ids, version ff, wrong separators). Versions
    above 00 may carry extra trailing `-` fields. The result is marked remote."""
    var s = header.as_bytes()
    var n = len(s)
    if n < 55:
        return None
    if s[2] != 45 or s[35] != 45 or s[52] != 45:
        return None
    var ver = _hex_bytes(s, 0, 1)
    if not ver:
        return None
    var v = Int(ver.value()[0])
    if v == 255:
        return None
    if v == 0 and n != 55:
        return None
    if v != 0 and n > 55 and s[55] != 45:
        return None
    var tid = _hex_bytes(s, 3, 16)
    var sid = _hex_bytes(s, 36, 8)
    var fl = _hex_bytes(s, 53, 1)
    if not tid or not sid or not fl:
        return None
    # An invalid tracestate is discarded (W3C); the traceparent still applies.
    var ts = normalize_tracestate(trace_state).or_else("")
    var ctx = SpanContext(
        tid.take(), sid.take(), Int(fl.value()[0]), ts, True
    )
    if not ctx.is_valid():
        return None
    return ctx^


def inject_context(ctx: SpanContext, mut carrier: Dict[String, String]):
    """Write `traceparent` (and `tracestate` if set) into a header carrier."""
    if not ctx.is_valid():
        return
    carrier["traceparent"] = format_traceparent(ctx)
    if ctx.trace_state.byte_length() > 0:
        carrier["tracestate"] = ctx.trace_state


def extract_context(carrier: Dict[String, String]) -> SpanContext:
    """Read a remote parent from a carrier; invalid (root) when absent/malformed."""
    var tp = carrier.get("traceparent")
    if not tp:
        return SpanContext()
    var ts = carrier.get("tracestate").or_else("")
    var r = parse_traceparent(tp.value(), ts)
    if not r:
        return SpanContext()
    return r.take()
