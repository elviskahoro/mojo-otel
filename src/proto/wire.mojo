"""Protobuf wire format primitives: varint, tags, length-delimited fields.

Written fresh for mojo-otel; the field-walking approach is informed by
github.com/nsalerni/protomojo (Apache-2.0).
"""

comptime WT_VARINT = 0
comptime WT_I64 = 1
comptime WT_LEN = 2
comptime WT_I32 = 5


def put_varint(mut buf: List[UInt8], value: UInt64):
    var v = value
    while v >= 0x80:
        buf.append(UInt8((v & 0x7F) | 0x80))
        v >>= 7
    buf.append(UInt8(v))


def put_tag(mut buf: List[UInt8], field: Int, wire_type: Int):
    put_varint(buf, (UInt64(field) << 3) | UInt64(wire_type))


def put_int64_field(mut buf: List[UInt8], field: Int, value: Int64):
    """Proto3 int64/enum field: omitted when zero. Negatives use 10 bytes."""
    if value == 0:
        return
    put_tag(buf, field, WT_VARINT)
    put_varint(buf, _as_u64(value))


def _as_u64(value: Int64) -> UInt64:
    return value.cast[DType.uint64]()


def put_bytes_field(mut buf: List[UInt8], field: Int, data: Span[UInt8, _]):
    """Proto3 bytes/string field: omitted when empty."""
    if len(data) == 0:
        return
    put_tag(buf, field, WT_LEN)
    put_varint(buf, UInt64(len(data)))
    for i in range(len(data)):
        buf.append(data[i])


def put_message_field(mut buf: List[UInt8], field: Int, data: Span[UInt8, _]):
    """Embedded message / repeated element: always written, even if empty."""
    put_tag(buf, field, WT_LEN)
    put_varint(buf, UInt64(len(data)))
    for i in range(len(data)):
        buf.append(data[i])


def put_string_field(mut buf: List[UInt8], field: Int, s: String):
    put_bytes_field(buf, field, s.as_bytes())


struct Reader(Movable):
    """Cursor over a protobuf-encoded byte buffer (owns a copy)."""

    var data: List[UInt8]
    var pos: Int

    def __init__(out self, data: Span[UInt8, _]):
        self.data = List[UInt8](capacity=len(data))
        for i in range(len(data)):
            self.data.append(data[i])
        self.pos = 0

    def at_end(self) -> Bool:
        return self.pos >= len(self.data)

    def read_varint(mut self) raises -> UInt64:
        var result = UInt64(0)
        var shift = 0
        while True:
            if self.pos >= len(self.data):
                raise Error("proto: truncated varint")
            if shift >= 70:
                raise Error("proto: varint too long")
            var b = self.data[self.pos]
            self.pos += 1
            result |= UInt64(b & 0x7F) << UInt64(shift)
            if (b & 0x80) == 0:
                return result
            shift += 7

    def read_tag(mut self, mut field: Int, mut wire_type: Int) raises:
        var t = self.read_varint()
        field = Int(t >> 3)
        wire_type = Int(t & 7)
        if field == 0:
            raise Error("proto: field number 0")

    def read_len_bytes(mut self) raises -> List[UInt8]:
        var n = Int(self.read_varint())
        if n < 0 or self.pos + n > len(self.data):
            raise Error("proto: truncated length-delimited field")
        var out = List[UInt8](capacity=n)
        for i in range(n):
            out.append(self.data[self.pos + i])
        self.pos += n
        return out^

    def skip(mut self, wire_type: Int) raises:
        if wire_type == WT_VARINT:
            _ = self.read_varint()
        elif wire_type == WT_I64:
            self._advance(8)
        elif wire_type == WT_I32:
            self._advance(4)
        elif wire_type == WT_LEN:
            _ = self.read_len_bytes()
        else:
            raise Error("proto: unsupported wire type " + String(wire_type))

    def _advance(mut self, n: Int) raises:
        if self.pos + n > len(self.data):
            raise Error("proto: truncated fixed field")
        self.pos += n


def bytes_to_string(b: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(b))
