"""State directory helpers for the OpAMP agent (OPAMP-050..): random bytes,
UUIDs, `mkdir -p`, atomic file writes, instance uid persistence."""

from std.ffi import external_call

from mojo_otel.collector.pqueue import mkdir_p
from mojo_otel.collector.util import hex_of, mono_ms
from mojo_otel.mem import Buf, cstr


def random_bytes(n: Int) -> List[UInt8]:
    """`n` bytes from /dev/urandom (a time-seeded xorshift if it cannot be read)."""
    var b = Buf(n + 1)
    var path = String("/dev/urandom")
    var mode = String("rb")
    var fp = external_call["fopen", Int](cstr(path), cstr(mode))
    var got = 0
    if fp != 0:
        got = Int(external_call["fread", Int](b.addr(), 1, n, fp))
        _ = external_call["fclose", Int32](fp)
    _ = path.byte_length()
    _ = mode.byte_length()
    var out = List[UInt8](capacity=n)
    var x = UInt64(mono_ms()) * 6364136223846793005 + 1442695040888963407
    for i in range(n):
        if i < got:
            out.append(b.get(i))
        else:
            x ^= x << 13
            x ^= x >> 7
            x ^= x << 17
            out.append(UInt8(x & 0xFF))
    return out^


def unix_nanos() -> UInt64:
    """Wall clock, nanoseconds since the epoch (gettimeofday: `clock_gettime`
    clashes with the stdlib declaration, see sdk/logger.mojo)."""
    var b = Buf(16)
    _ = external_call["gettimeofday", Int32](b.addr(), 0)
    return UInt64(b.get_int(0)) * 1000000000 + UInt64(b.get_int(8)) * 1000


def new_instance_uid() -> List[UInt8]:
    """A UUIDv7-style id (48-bit unix ms, version 7, random tail), as the
    contrib opamp extension generates."""
    var r = random_bytes(16)
    var ms = unix_nanos() // 1000000
    for i in range(6):
        r[i] = UInt8((ms >> UInt64(8 * (5 - i))) & 0xFF)
    r[6] = (r[6] & 0x0F) | 0x70
    r[8] = (r[8] & 0x3F) | 0x80
    return r^


def uuid_string(u: List[UInt8]) -> String:
    var h = hex_of(u)
    if len(u) != 16:
        return h
    return (
        String(h[byte=0:8])
        + "-"
        + String(h[byte=8:12])
        + "-"
        + String(h[byte=12:16])
        + "-"
        + String(h[byte=16:20])
        + "-"
        + String(h[byte=20:32])
    )


def _nibble(c: UInt8) -> Int:
    if c >= 48 and c <= 57:
        return Int(c) - 48
    if c >= 97 and c <= 102:
        return Int(c) - 87
    if c >= 65 and c <= 70:
        return Int(c) - 55
    return -1


def parse_uuid(text: String) raises -> List[UInt8]:
    """16 bytes from a UUID string (hyphens optional)."""
    var digits = List[Int]()
    for c in text.strip().as_bytes():
        if c == 45:
            continue
        var v = _nibble(c)
        if v < 0:
            raise Error("instance_uid '" + text + "' is not a UUID")
        digits.append(v)
    if len(digits) != 32:
        raise Error("instance_uid '" + text + "' must be 16 bytes (32 hex digits)")
    var out = List[UInt8]()
    for i in range(16):
        out.append(UInt8(digits[2 * i] * 16 + digits[2 * i + 1]))
    return out^


def path_exists(path: String) -> Bool:
    var p = path
    var rc = external_call["access", Int32](cstr(p), Int32(0))
    _ = p.byte_length()
    return rc == 0


def write_atomic(path: String, text: String) raises:
    """Write `text` to `path` through a temp file and rename (never a torn file)."""
    var tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
    var a = tmp
    var b = path
    var rc = external_call["rename", Int32](cstr(a), cstr(b))
    _ = a.byte_length()
    _ = b.byte_length()
    if rc != 0:
        raise Error("cannot rename " + tmp + " to " + path)


def read_file(path: String) -> String:
    """File contents, or "" when it does not exist."""
    var text = String("")
    if not path_exists(path):
        return text^
    try:
        with open(path, "r") as f:
            text = f.read()
    except:
        text = String("")
    return text^


def remove_file(path: String):
    var p = path
    _ = external_call["unlink", Int32](cstr(p))
    _ = p.byte_length()


def load_or_create_uid(state_dir: String) raises -> List[UInt8]:
    """The persisted instance uid, generating and persisting one on first run."""
    mkdir_p(state_dir)
    var path = state_dir + "/instance_uid"
    var t = read_file(path)
    if t.strip() != "":
        try:
            return parse_uuid(String(t.strip()))
        except:
            pass  # corrupt file: replace it
    var u = new_instance_uid()
    write_atomic(path, uuid_string(u) + "\n")
    return u^


def save_uid(state_dir: String, u: List[UInt8]) raises:
    mkdir_p(state_dir)
    write_atomic(state_dir + "/instance_uid", uuid_string(u) + "\n")
