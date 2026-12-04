from std.ffi import external_call
from std.time import monotonic
from mojo_otel.mem import Buf
from mojo_otel.server.sock import set_nonblock


def main() raises:
    var sv = Buf(8)
    _ = external_call["socketpair", Int32](Int32(1), Int32(1), Int32(0), sv.addr())
    var a = Int(sv.get_i32(0))
    set_nonblock(a)
    var tv = Buf(16)
    tv.set_int(0, 3)
    _ = external_call["setsockopt", Int32](Int32(a), Int32(0xFFFF), Int32(0x1006), tv.addr(), Int32(16))
    var b = Buf(16)
    var t0 = monotonic()
    var r = Int(external_call["recv", Int](Int32(a), b.addr(), 16, Int32(0)))
    print("PROBE recv ->", r, "after ms", (monotonic() - t0) // 1000000)
