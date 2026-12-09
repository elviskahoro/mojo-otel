"""Test helpers: spawn/stop the Python reference servers, read their output."""

from mojo_otel.mem import cstr
from std.ffi import external_call


def sh(cmd: String) -> Int:
    var c = cmd
    return Int(external_call["system", Int32](cstr(c)))


def sleep_ms(ms: Int):
    _ = external_call["usleep", Int32](UInt32(ms * 1000))


def read_text(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def file_exists(path: String) -> Bool:
    return sh("test -f " + path) == 0


def start_grpc_server(
    name: String, tls: Bool = False, extra: String = ""
) raises -> Int:
    """Start tests/pyref/grpc_server.py in the background; return its port."""
    var prefix = "/tmp/mojo_otel_" + name
    _ = sh("rm -f " + prefix + ".port " + prefix + ".pid " + prefix + "_ca.pem")
    var cmd = "python3 tests/pyref/grpc_server.py --name " + name + " --max-secs 120"
    if tls:
        cmd += " --tls"
    cmd += " " + extra
    _ = sh(cmd + " > " + prefix + ".log 2>&1 &")
    for _i in range(300):
        if file_exists(prefix + ".port"):
            var t = read_text(prefix + ".port")
            return Int(atol(String(t.strip())))
        sleep_ms(50)
    raise Error("server " + name + " did not start; see " + prefix + ".log")


def stop_server(name: String):
    var prefix = "/tmp/mojo_otel_" + name
    _ = sh("kill $(cat " + prefix + ".pid) 2>/dev/null")


def ca_path(name: String) -> String:
    return "/tmp/mojo_otel_" + name + "_ca.pem"


def check(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


def payload(n: Int, seed: Int = 0) -> List[UInt8]:
    """Deterministic non-repeating-ish bytes."""
    var o = List[UInt8](capacity=n)
    var x = seed * 7919 + 13
    for _i in range(n):
        x = (x * 1103515245 + 12345) & 0x7FFFFFFF
        o.append(UInt8((x >> 16) & 0xFF))
    return o^


def same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def text(b: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(b))


def start_raw_server(name: String, scenario: String) raises -> Int:
    var prefix = "/tmp/mojo_otel_" + name
    _ = sh("rm -f " + prefix + ".port " + prefix + ".pid")
    _ = sh(
        "python3 tests/pyref/raw_h2_server.py --name "
        + name
        + " --scenario "
        + scenario
        + " > "
        + prefix
        + ".log 2>&1 &"
    )
    for _i in range(200):
        if file_exists(prefix + ".port"):
            var t = read_text(prefix + ".port")
            return Int(atol(String(t.strip())))
        sleep_ms(50)
    raise Error("raw server " + name + " did not start; see " + prefix + ".log")


def start_mux_server(name: String, scenario: String) raises -> Int:
    var prefix = "/tmp/mojo_otel_" + name
    _ = sh("rm -f " + prefix + ".port " + prefix + ".pid")
    _ = sh(
        "python3 tests/pyref/raw_h2_mux_server.py --name "
        + name
        + " --scenario "
        + scenario
        + " > "
        + prefix
        + ".log 2>&1 &"
    )
    for _i in range(200):
        if file_exists(prefix + ".port"):
            var t = read_text(prefix + ".port")
            return Int(atol(String(t.strip())))
        sleep_ms(50)
    raise Error("mux server " + name + " did not start; see " + prefix + ".log")
