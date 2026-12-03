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
    var ctx = SpanContext(
        tid.take(), sid.take(), Int(fl.value()[0]), trace_state, True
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
