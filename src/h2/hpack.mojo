"""HPACK (RFC 7541): static + dynamic tables, integer/string coding, Huffman.

Written fresh for mojo-otel; behaviour cross-checked against RFC 7541
examples. Design informed by github.com/nsalerni/mojo-http2 (Apache-2.0).
"""

from mojo_otel.h2.huffman_table import huffman_codes_hex, huffman_lengths_hex


struct Header(Copyable, Movable):
    var name: String
    var value: String

    def __init__(out self, name: String, value: String):
        self.name = name
        self.value = value


def _hexval(c: UInt8) -> Int:
    if c >= 97:
        return Int(c) - 97 + 10
    return Int(c) - 48


def _static_table() -> List[Header]:
    var t = List[Header]()
    t.append(Header(":authority", ""))
    t.append(Header(":method", "GET"))
    t.append(Header(":method", "POST"))
    t.append(Header(":path", "/"))
    t.append(Header(":path", "/index.html"))
    t.append(Header(":scheme", "http"))
    t.append(Header(":scheme", "https"))
    t.append(Header(":status", "200"))
    t.append(Header(":status", "204"))
    t.append(Header(":status", "206"))
    t.append(Header(":status", "304"))
    t.append(Header(":status", "400"))
    t.append(Header(":status", "404"))
    t.append(Header(":status", "500"))
    t.append(Header("accept-charset", ""))
    t.append(Header("accept-encoding", "gzip, deflate"))
    t.append(Header("accept-language", ""))
    t.append(Header("accept-ranges", ""))
    t.append(Header("accept", ""))
    t.append(Header("access-control-allow-origin", ""))
    t.append(Header("age", ""))
    t.append(Header("allow", ""))
    t.append(Header("authorization", ""))
    t.append(Header("cache-control", ""))
    t.append(Header("content-disposition", ""))
    t.append(Header("content-encoding", ""))
    t.append(Header("content-language", ""))
    t.append(Header("content-length", ""))
    t.append(Header("content-location", ""))
    t.append(Header("content-range", ""))
    t.append(Header("content-type", ""))
    t.append(Header("cookie", ""))
    t.append(Header("date", ""))
    t.append(Header("etag", ""))
    t.append(Header("expect", ""))
    t.append(Header("expires", ""))
    t.append(Header("from", ""))
    t.append(Header("host", ""))
    t.append(Header("if-match", ""))
    t.append(Header("if-modified-since", ""))
    t.append(Header("if-none-match", ""))
    t.append(Header("if-range", ""))
    t.append(Header("if-unmodified-since", ""))
    t.append(Header("last-modified", ""))
    t.append(Header("link", ""))
    t.append(Header("location", ""))
    t.append(Header("max-forwards", ""))
    t.append(Header("proxy-authenticate", ""))
    t.append(Header("proxy-authorization", ""))
    t.append(Header("range", ""))
    t.append(Header("referer", ""))
    t.append(Header("refresh", ""))
    t.append(Header("retry-after", ""))
    t.append(Header("server", ""))
    t.append(Header("set-cookie", ""))
    t.append(Header("strict-transport-security", ""))
    t.append(Header("transfer-encoding", ""))
    t.append(Header("user-agent", ""))
    t.append(Header("vary", ""))
    t.append(Header("via", ""))
    t.append(Header("www-authenticate", ""))
    return t^


struct Huffman(Movable):
    """Huffman codec for HPACK strings (canonical code decoding)."""

    var codes: List[UInt32]
    var lens: List[Int]
    # Canonical decode tables indexed by code length 0..30.
    var first_code: List[Int]
    var count: List[Int]
    var offset: List[Int]
    var sorted_syms: List[Int]

    def __init__(out self):
        self.codes = List[UInt32]()
        self.lens = List[Int]()
        var ch = huffman_codes_hex()
        var lh = huffman_lengths_hex()
        var cb = ch.as_bytes()
        var lb = lh.as_bytes()
        for s in range(257):
            var c = 0
            for k in range(8):
                c = c * 16 + _hexval(cb[s * 8 + k])
            self.codes.append(UInt32(c))
            self.lens.append(_hexval(lb[s * 2]) * 16 + _hexval(lb[s * 2 + 1]))
        self.first_code = List[Int](length=32, fill=0)
        self.count = List[Int](length=32, fill=0)
        self.offset = List[Int](length=32, fill=0)
        self.sorted_syms = List[Int]()
        for s in range(257):
            self.count[self.lens[s]] += 1
        var idx = 0
        for L in range(1, 31):
            self.offset[L] = idx
            self.first_code[L] = -1
            for s in range(257):
                if self.lens[s] == L:
                    if self.first_code[L] < 0:
                        self.first_code[L] = Int(self.codes[s])
                    self.sorted_syms.append(s)
                    idx += 1

    def encoded_length(self, s: Span[UInt8, _]) -> Int:
        var bits = 0
        for i in range(len(s)):
            bits += self.lens[Int(s[i])]
        return (bits + 7) // 8

    def encode(self, s: Span[UInt8, _], mut out: List[UInt8]):
        var acc = UInt64(0)
        var nbits = 0
        for i in range(len(s)):
            var sym = Int(s[i])
            acc = (acc << UInt64(self.lens[sym])) | UInt64(self.codes[sym])
            nbits += self.lens[sym]
            while nbits >= 8:
                out.append(UInt8((acc >> UInt64(nbits - 8)) & 0xFF))
                nbits -= 8
        if nbits > 0:
            var pad = 8 - nbits
            acc = (acc << UInt64(pad)) | UInt64((1 << pad) - 1)
            out.append(UInt8(acc & 0xFF))

    def decode(self, data: Span[UInt8, _]) raises -> List[UInt8]:
        var out = List[UInt8]()
        var code = 0
        var length = 0
        for i in range(len(data)):
            var b = Int(data[i])
            for k in range(7, -1, -1):
                code = (code << 1) | ((b >> k) & 1)
                length += 1
                if length > 30:
                    raise Error("hpack: invalid huffman code")
                var fc = self.first_code[length]
                if fc >= 0 and code - fc >= 0 and code - fc < self.count[length]:
                    var sym = self.sorted_syms[self.offset[length] + code - fc]
                    if sym == 256:
                        raise Error("hpack: EOS in huffman string")
                    out.append(UInt8(sym))
                    code = 0
                    length = 0
        # Remaining bits must be a prefix of EOS (all ones) and < 8 bits.
        if length > 7 or code != (1 << length) - 1:
            if length > 0:
                raise Error("hpack: invalid huffman padding")
        return out^


def encode_int(
    mut out: List[UInt8], value: Int, prefix_bits: Int, first_byte_flags: Int
):
    var maxp = (1 << prefix_bits) - 1
    if value < maxp:
        out.append(UInt8(first_byte_flags | value))
        return
    out.append(UInt8(first_byte_flags | maxp))
    var v = value - maxp
    while v >= 128:
        out.append(UInt8((v & 0x7F) | 0x80))
        v >>= 7
    out.append(UInt8(v))


def decode_int(data: Span[UInt8, _], mut pos: Int, prefix_bits: Int) raises -> Int:
    if pos >= len(data):
        raise Error("hpack: truncated integer")
    var maxp = (1 << prefix_bits) - 1
    var v = Int(data[pos]) & maxp
    pos += 1
    if v < maxp:
        return v
    var shift = 0
    while True:
        if pos >= len(data):
            raise Error("hpack: truncated integer")
        if shift > 56:
            raise Error("hpack: integer overflow")
        var b = Int(data[pos])
        pos += 1
        v += (b & 0x7F) << shift
        shift += 7
        # FUZZ-120: a 9-byte continuation could wrap to a negative length that
        # slipped past every bounds check; no HPACK integer needs more than 31 bits.
        if v < 0 or v > 0x7FFFFFFF:
            raise Error("hpack: integer too large")
        if (b & 0x80) == 0:
            return v


def _entry_size(name: String, value: String) -> Int:
    return name.byte_length() + value.byte_length() + 32


struct DynamicTable(Movable):
    var entries: List[Header]  # index 0 = newest
    var size: Int
    var max_size: Int

    def __init__(out self, max_size: Int = 4096):
        self.entries = List[Header]()
        self.size = 0
        self.max_size = max_size

    def _evict(mut self):
        while self.size > self.max_size and len(self.entries) > 0:
            var last = self.entries.pop()
            self.size -= _entry_size(last.name, last.value)

    def set_max_size(mut self, n: Int):
        self.max_size = n
        self._evict()

    def add(mut self, name: String, value: String):
        var sz = _entry_size(name, value)
        if sz > self.max_size:
            self.entries.clear()
            self.size = 0
            return
        self.entries.insert(0, Header(name, value))
        self.size += sz
        self._evict()


struct HpackDecoder(Movable):
    var table: DynamicTable
    var static_t: List[Header]
    var huff: Huffman
    var max_table_setting: Int  # upper bound we advertised (SETTINGS_HEADER_TABLE_SIZE)
    var max_list: Int  # cap on the decoded header list (name + value + 32 per field)

    def __init__(out self, max_table_size: Int = 4096):
        self.max_list = 262144
        self.table = DynamicTable(max_table_size)
        self.static_t = _static_table()
        self.huff = Huffman()
        self.max_table_setting = max_table_size

    def _lookup(self, idx: Int) raises -> Header:
        if idx <= 0:
            raise Error("hpack: index 0")
        if idx <= 61:
            return Header(self.static_t[idx - 1].name, self.static_t[idx - 1].value)
        var d = idx - 62
        if d >= len(self.table.entries):
            raise Error("hpack: index out of range " + String(idx))
        return Header(self.table.entries[d].name, self.table.entries[d].value)

    def _read_string(self, data: Span[UInt8, _], mut pos: Int) raises -> String:
        if pos >= len(data):
            raise Error("hpack: truncated string")
        var huff = (Int(data[pos]) & 0x80) != 0
        var n = decode_int(data, pos, 7)
        if pos + n > len(data):
            raise Error("hpack: truncated string body")
        var raw = List[UInt8](capacity=n)
        for i in range(n):
            raw.append(data[pos + i])
        pos += n
        if huff:
            raw = self.huff.decode(Span(raw))
        return String(unsafe_from_utf8=Span(raw))

    def decode(mut self, data: Span[UInt8, _]) raises -> List[Header]:
        var out = List[Header]()
        var pos = 0
        var total = 0
        while pos < len(data):
            # FUZZ-121 (HPACK bomb): a 16 KiB block of 1-byte indexed references
            # to a 4 KiB dynamic-table entry expands to 64 MiB; bound the list.
            if total > self.max_list:
                raise Error("hpack: decoded header list too large")
            var b = Int(data[pos])
            if (b & 0x80) != 0:
                var idx = decode_int(data, pos, 7)
                out.append(self._lookup(idx))
                total += (
                    out[len(out) - 1].name.byte_length()
                    + out[len(out) - 1].value.byte_length()
                    + 32
                )
            elif (b & 0x40) != 0:
                var idx = decode_int(data, pos, 6)
                var name: String
                if idx == 0:
                    name = self._read_string(data, pos)
                else:
                    name = self._lookup(idx).name
                var value = self._read_string(data, pos)
                self.table.add(name, value)
                total += name.byte_length() + value.byte_length() + 32
                out.append(Header(name, value))
            elif (b & 0x20) != 0:
                var n = decode_int(data, pos, 5)
                if n > self.max_table_setting:
                    raise Error("hpack: table size update too large")
                self.table.set_max_size(n)
            else:
                # literal without indexing (0000) or never indexed (0001)
                var idx = decode_int(data, pos, 4)
                var name: String
                if idx == 0:
                    name = self._read_string(data, pos)
                else:
                    name = self._lookup(idx).name
                var value = self._read_string(data, pos)
                total += name.byte_length() + value.byte_length() + 32
                out.append(Header(name, value))
        if total > self.max_list:
            raise Error("hpack: decoded header list too large")
        return out^


struct HpackEncoder(Movable):
    var table: DynamicTable
    var static_t: List[Header]
    var huff: Huffman
    var use_huffman: Bool
    var pending_size_update: Int  # -1 if none

    def __init__(out self, max_table_size: Int = 4096, use_huffman: Bool = True):
        self.table = DynamicTable(max_table_size)
        self.static_t = _static_table()
        self.huff = Huffman()
        self.use_huffman = use_huffman
        self.pending_size_update = -1

    def set_max_table_size(mut self, n: Int):
        """Apply the peer's SETTINGS_HEADER_TABLE_SIZE."""
        self.table.set_max_size(n)
        self.pending_size_update = n

    def _write_string(self, mut out: List[UInt8], s: String):
        var b = s.as_bytes()
        if self.use_huffman and self.huff.encoded_length(b) < len(b):
            encode_int(out, self.huff.encoded_length(b), 7, 0x80)
            self.huff.encode(b, out)
        else:
            encode_int(out, len(b), 7, 0)
            for i in range(len(b)):
                out.append(b[i])

    def encode(mut self, headers: List[Header]) -> List[UInt8]:
        var out = List[UInt8]()
        if self.pending_size_update >= 0:
            encode_int(out, self.pending_size_update, 5, 0x20)
            self.pending_size_update = -1
        for h in range(len(headers)):
            var name = headers[h].name
            var value = headers[h].value
            var full = 0
            var name_idx = 0
            for i in range(61):
                if self.static_t[i].name == name:
                    if name_idx == 0:
                        name_idx = i + 1
                    if self.static_t[i].value == value:
                        full = i + 1
                        break
            if full == 0:
                for i in range(len(self.table.entries)):
                    if self.table.entries[i].name == name:
                        if name_idx == 0:
                            name_idx = 62 + i
                        if self.table.entries[i].value == value:
                            full = 62 + i
                            break
            if full > 0:
                encode_int(out, full, 7, 0x80)
                continue
            # Literal with incremental indexing.
            encode_int(out, name_idx, 6, 0x40)
            if name_idx == 0:
                self._write_string(out, name)
            self._write_string(out, value)
            self.table.add(name, value)
        return out^
