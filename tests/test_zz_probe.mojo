from std.ffi import external_call
from std.time import monotonic
from mojo_otel.mem import Buf
from mojo_otel.server.sock import set_nonblock


def main() raises:
    var sv = Buf(8)
    _ = external_call["socketpair", Int32](Int32(1), Int32(1), Int32(0), sv.addr())
    var a = Int(sv.get_i32(0))
    set_nonblock(a)
    var fl = Int(external_call["fcntl", Int32](Int32(a), Int32(3), Int32(0)))
    print("PROBE F_GETFL after set_nonblock =", fl, "(O_NONBLOCK=4 set:", (fl & 4) != 0, ")")
    var tv = Buf(16)
    tv.set_int(0, 3)
    _ = external_call["setsockopt", Int32](Int32(a), Int32(0xFFFF), Int32(0x1006), tv.addr(), Int32(16))
    var b = Buf(16)
    var t0 = monotonic()
    var r = Int(external_call["recv", Int](Int32(a), b.addr(), 16, Int32(0)))
    print("PROBE recv ->", r, "after ms", (monotonic() - t0) // 1000000)
    var pth = String("/tmp/probe_open")
    var fd = Int(external_call["open", Int32](Int(pth.as_c_string_span().ptr()), Int32(0x601), Int32(0o644)))
    print("PROBE open fd", fd)
    var t = String("ls -l /tmp/probe_open")
    _ = external_call["system", Int32](Int(t.as_c_string_span().ptr()))
