"""bcrypt (COL-1500): `$2a$` / `$2b$` / `$2y$` password hashes, pure Mojo.

EksBlowfish (Provos & Mazieres): Blowfish whose key schedule is repeated
2^cost times over the key and the salt, then the 24-byte constant
"OrpheanBeholderScryDoubt" is encrypted 64 times. Matches Go's
golang.org/x/crypto/bcrypt (what the contrib collector's basicauth uses):
the key is the password plus a NUL byte and only its first 72 bytes count
(a longer password equals its 72-byte prefix, as in Go and OpenBSD),
the salt is 22 bcrypt-base64 characters (16 bytes), the hash 31 characters
(23 bytes). Cost 4..31; the caller bounds the accepted cost.
"""

from mojo_otel.collector.blowfish_tables import blowfish_pi_hex

comptime BCRYPT_ALPHABET = (
    "./ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
)


def _hexv(c: UInt8) -> UInt32:
    if c >= 97:
        return UInt32(c) - 87
    if c >= 65:
        return UInt32(c) - 55
    return UInt32(c) - 48


struct _Blowfish(Movable):
    var p: List[UInt32]
    var s: List[UInt32]

    def __init__(out self):
        self.p = List[UInt32](length=18, fill=0)
        self.s = List[UInt32](length=1024, fill=0)
        var h = blowfish_pi_hex()
        var b = h.as_bytes()
        for w in range(18 + 1024):
            var v = UInt32(0)
            for k in range(8):
                v = (v << 4) | _hexv(b[w * 8 + k])
            if w < 18:
                self.p[w] = v
            else:
                self.s[w - 18] = v

    @always_inline
    def _enc(self, mut l: UInt32, mut r: UInt32):
        var P = self.p.unsafe_ptr()
        var S = self.s.unsafe_ptr()
        var xl = l ^ P[unsafe_offset=0]
        var xr = r
        for i in range(1, 17, 2):
            var a = (
                S[unsafe_offset=Int(xl >> 24)]
                + S[unsafe_offset=256 + Int((xl >> 16) & 255)]
            )
            xr ^= (
                (a ^ S[unsafe_offset=512 + Int((xl >> 8) & 255)])
                + S[unsafe_offset=768 + Int(xl & 255)]
            ) ^ P[unsafe_offset=i]
            var c = (
                S[unsafe_offset=Int(xr >> 24)]
                + S[unsafe_offset=256 + Int((xr >> 16) & 255)]
            )
            xl ^= (
                (c ^ S[unsafe_offset=512 + Int((xr >> 8) & 255)])
                + S[unsafe_offset=768 + Int(xr & 255)]
            ) ^ P[unsafe_offset=i + 1]
        xr ^= P[unsafe_offset=17]
        l = xr
        r = xl

    def expand(mut self, key: List[UInt8], salt: List[UInt32]):
        """Blowfish key schedule folded with `salt` (4 words; empty = none)."""
        var j = 0
        var n = len(key)
        for i in range(18):
            var w = UInt32(0)
            for _k in range(4):
                w = (w << 8) | UInt32(key[j])
                j += 1
                if j == n:
                    j = 0
            self.p[i] ^= w
        var l = UInt32(0)
        var r = UInt32(0)
        var sj = 0
        var salted = len(salt) == 4
        for i in range(0, 18, 2):
            if salted:
                l ^= salt[sj]
                r ^= salt[sj + 1]
                sj = (sj + 2) & 3
            self._enc(l, r)
            self.p[i] = l
            self.p[i + 1] = r
        for i in range(0, 1024, 2):
            if salted:
                l ^= salt[sj]
                r ^= salt[sj + 1]
                sj = (sj + 2) & 3
            self._enc(l, r)
            self.s[i] = l
            self.s[i + 1] = r


def bcrypt_b64_decode(s: String, nbytes: Int) -> Optional[List[UInt8]]:
    """bcrypt base64 (no padding) to exactly `nbytes` bytes; None if invalid."""
    var t = BCRYPT_ALPHABET.as_bytes()
    var out = List[UInt8]()
    var acc = 0
    var nbits = 0
    for c in s.as_bytes():
        var v = -1
        for k in range(64):
            if t[k] == c:
                v = k
                break
        if v < 0:
            return None
        acc = ((acc << 6) | v) & 0xFFFFFF
        nbits += 6
        if nbits >= 8:
            nbits -= 8
            out.append(UInt8((acc >> nbits) & 0xFF))
    if len(out) < nbytes:
        return None
    while len(out) > nbytes:
        _ = out.pop()
    return out^


def bcrypt_b64_encode(d: List[UInt8]) -> String:
    var t = BCRYPT_ALPHABET.as_bytes()
    var o = List[UInt8]()
    var i = 0
    while i < len(d):
        var c1 = Int(d[i])
        i += 1
        o.append(t[c1 >> 2])
        c1 = (c1 & 3) << 4
        if i >= len(d):
            o.append(t[c1])
            break
        var c2 = Int(d[i])
        i += 1
        c1 |= c2 >> 4
        o.append(t[c1])
        c1 = (c2 & 15) << 2
        if i >= len(d):
            o.append(t[c1])
            break
        c2 = Int(d[i])
        i += 1
        c1 |= c2 >> 6
        o.append(t[c1])
        o.append(t[c2 & 63])
    return String(unsafe_from_utf8=o)


def bcrypt_cost(hash: String) -> Int:
    """The cost of a well-formed bcrypt hash, -1 when it is not one."""
    var b = hash.as_bytes()
    if len(b) != 60 or b[0] != 36 or b[1] != 50 or b[3] != 36 or b[6] != 36:
        return -1
    if b[2] != 97 and b[2] != 98 and b[2] != 121:  # a b y
        return -1
    if b[4] < 48 or b[4] > 57 or b[5] < 48 or b[5] > 57:
        return -1
    var cost = Int(b[4] - 48) * 10 + Int(b[5] - 48)
    if cost < 4 or cost > 31:
        return -1
    if not bcrypt_b64_decode(String(unsafe_from_utf8=List[UInt8](b[7:29])), 16):
        return -1
    return cost


def bcrypt_hash(pw: String, hash: String) -> String:
    """Hash `pw` with the cost and salt of `hash`: the full 60-character
    string, "" when `hash` is malformed. Only the first 72 bytes of `pw` count."""
    var cost = bcrypt_cost(hash)
    var pb = pw.as_bytes()
    if cost < 0:
        return ""
    var hb = hash.as_bytes()
    var sb = (
        bcrypt_b64_decode(String(unsafe_from_utf8=List[UInt8](hb[7:29])), 16)
        .value()
        .copy()
    )
    var key = List[UInt8](pb[0:72] if len(pb) > 72 else pb)
    key.append(0)
    var salt = List[UInt32]()
    for i in range(4):
        salt.append(
            (UInt32(sb[4 * i]) << 24)
            | (UInt32(sb[4 * i + 1]) << 16)
            | (UInt32(sb[4 * i + 2]) << 8)
            | UInt32(sb[4 * i + 3])
        )
    var bf = _Blowfish()
    bf.expand(key, salt)
    var nosalt = List[UInt32]()
    for _r in range(1 << cost):
        bf.expand(key, nosalt)
        bf.expand(sb, nosalt)
    var ct = "OrpheanBeholderScryDoubt".as_bytes()
    var c = List[UInt32](length=6, fill=0)
    for i in range(6):
        c[i] = (
            (UInt32(ct[4 * i]) << 24)
            | (UInt32(ct[4 * i + 1]) << 16)
            | (UInt32(ct[4 * i + 2]) << 8)
            | UInt32(ct[4 * i + 3])
        )
    for _r in range(64):
        for j in range(0, 6, 2):
            var l = c[j]
            var r = c[j + 1]
            bf._enc(l, r)
            c[j] = l
            c[j + 1] = r
    var raw = List[UInt8]()
    for i in range(6):
        raw.append(UInt8(c[i] >> 24))
        raw.append(UInt8((c[i] >> 16) & 255))
        raw.append(UInt8((c[i] >> 8) & 255))
        raw.append(UInt8(c[i] & 255))
    _ = raw.pop()  # 23 of the 24 bytes
    return String(unsafe_from_utf8=List[UInt8](hb[0:29])) + bcrypt_b64_encode(raw)
