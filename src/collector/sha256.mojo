"""SHA-256 (for the attributes processor `hash` action)."""

from std.utils import StaticTuple

from mojo_otel.collector.util import hex_of

comptime _K = StaticTuple[UInt64, 64](
    0x428A2F98,
    0x71374491,
    0xB5C0FBCF,
    0xE9B5DBA5,
    0x3956C25B,
    0x59F111F1,
    0x923F82A4,
    0xAB1C5ED5,
    0xD807AA98,
    0x12835B01,
    0x243185BE,
    0x550C7DC3,
    0x72BE5D74,
    0x80DEB1FE,
    0x9BDC06A7,
    0xC19BF174,
    0xE49B69C1,
    0xEFBE4786,
    0x0FC19DC6,
    0x240CA1CC,
    0x2DE92C6F,
    0x4A7484AA,
    0x5CB0A9DC,
    0x76F988DA,
    0x983E5152,
    0xA831C66D,
    0xB00327C8,
    0xBF597FC7,
    0xC6E00BF3,
    0xD5A79147,
    0x06CA6351,
    0x14292967,
    0x27B70A85,
    0x2E1B2138,
    0x4D2C6DFC,
    0x53380D13,
    0x650A7354,
    0x766A0ABB,
    0x81C2C92E,
    0x92722C85,
    0xA2BFE8A1,
    0xA81A664B,
    0xC24B8B70,
    0xC76C51A3,
    0xD192E819,
    0xD6990624,
    0xF40E3585,
    0x106AA070,
    0x19A4C116,
    0x1E376C08,
    0x2748774C,
    0x34B0BCB5,
    0x391C0CB3,
    0x4ED8AA4A,
    0x5B9CCA4F,
    0x682E6FF3,
    0x748F82EE,
    0x78A5636F,
    0x84C87814,
    0x8CC70208,
    0x90BEFFFA,
    0xA4506CEB,
    0xBEF9A3F7,
    0xC67178F2,
)

comptime _M = UInt64(0xFFFFFFFF)


def _rotr(x: UInt64, n: Int) -> UInt64:
    return ((x >> UInt64(n)) | (x << UInt64(32 - n))) & _M


def sha256(data: Span[UInt8, _]) -> List[UInt8]:
    var h = List[UInt64]()
    h.append(0x6A09E667)
    h.append(0xBB67AE85)
    h.append(0x3C6EF372)
    h.append(0xA54FF53A)
    h.append(0x510E527F)
    h.append(0x9B05688C)
    h.append(0x1F83D9AB)
    h.append(0x5BE0CD19)
    var msg = List[UInt8]()
    for c in data:
        msg.append(c)
    var bitlen = UInt64(len(data)) * 8
    msg.append(0x80)
    while len(msg) % 64 != 56:
        msg.append(0)
    for i in range(8):
        msg.append(UInt8((bitlen >> UInt64(56 - 8 * i)) & 0xFF))
    var w = List[UInt64](length=64, fill=0)
    for blk in range(len(msg) // 64):
        for t in range(16):
            var o = blk * 64 + t * 4
            w[t] = (
                (UInt64(msg[o]) << 24)
                | (UInt64(msg[o + 1]) << 16)
                | (UInt64(msg[o + 2]) << 8)
                | UInt64(msg[o + 3])
            )
        for t in range(16, 64):
            var s0 = _rotr(w[t - 15], 7) ^ _rotr(w[t - 15], 18) ^ (w[t - 15] >> 3)
            var s1 = _rotr(w[t - 2], 17) ^ _rotr(w[t - 2], 19) ^ (w[t - 2] >> 10)
            w[t] = (w[t - 16] + s0 + w[t - 7] + s1) & _M
        var a = h[0]
        var b = h[1]
        var c = h[2]
        var d = h[3]
        var e = h[4]
        var f = h[5]
        var g = h[6]
        var hh = h[7]
        for t in range(64):
            var S1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25)
            var ch = (e & f) ^ ((~e & _M) & g)
            var t1 = (hh + S1 + ch + _K[t] + w[t]) & _M
            var S0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22)
            var maj = (a & b) ^ (a & c) ^ (b & c)
            var t2 = (S0 + maj) & _M
            hh = g
            g = f
            f = e
            e = (d + t1) & _M
            d = c
            c = b
            b = a
            a = (t1 + t2) & _M
        h[0] = (h[0] + a) & _M
        h[1] = (h[1] + b) & _M
        h[2] = (h[2] + c) & _M
        h[3] = (h[3] + d) & _M
        h[4] = (h[4] + e) & _M
        h[5] = (h[5] + f) & _M
        h[6] = (h[6] + g) & _M
        h[7] = (h[7] + hh) & _M
    var out = List[UInt8]()
    for i in range(8):
        for k in range(4):
            out.append(UInt8((h[i] >> UInt64(24 - 8 * k)) & 0xFF))
    return out^


def sha256_hex(s: String) -> String:
    return hex_of(sha256(s.as_bytes()))
