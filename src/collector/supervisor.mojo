"""Multi-process scaling (COL-600..COL-609): `mojo-otelcol --workers N`.

Mojo here has no safe threads, so the collector scales across cores with
processes. The supervisor (the process the user starts) never touches
telemetry. It `fork`s and immediately `execv`s `/proc/self/exe` N times as
`--worker-id i --workers N` (a fork-then-exec of a prebuilt argv touches no
runtime state, so the Mojo runtime threads cannot be a problem), then:

- every worker runs the whole pipeline on its own poll loop and binds the
  receiver ports with SO_REUSEPORT (env `MOJO_OTELCOL_REUSEPORT=1`), so the
  kernel spreads accepted connections across workers;
- restarts a worker that dies (non-zero exit or signal) with exponential
  backoff (100 ms doubling to 5 s; reset after 10 s of uptime);
- a worker that fails to start (exit 78: bad component settings, port in use
  by a non-reuseport socket) on its first launch is fatal: the supervisor
  prints that error once, terminates the others and exits 1;
- SIGTERM/SIGINT: forwards SIGTERM to every worker (graceful drain), waits for
  all (SIGKILL after 30 s) and exits 0 when every worker exited cleanly;
- serves `health_check` itself (workers do not): 200 when every worker is
  running, 503 otherwise, with per-worker counts;
- with `--stats`, workers write their self-metrics to files at exit and the
  supervisor prints the sum.
Workers die with the supervisor (PR_SET_PDEATHSIG)."""

from std.ffi import external_call

from mojo_otel.collector.config import CollectorConfig, Kind
from mojo_otel.collector.extensions import HealthCheck
from mojo_otel.collector.stats import SelfMetrics
from mojo_otel.collector.util import mono_ms
from mojo_otel.mem import Buf, peek_int, poke_int
from mojo_otel.server.http1 import HttpHandler, HttpRequest, HttpResponse, HttpServer
from mojo_otel.server.sock import PollFd, poll_fds

comptime EXIT_STARTUP = 78  # worker could not build/start (config, bind)
comptime KILL_AFTER_MS = 30000


def cpu_count() -> Int:
    var n = Int(external_call["sysconf", Int](Int32(84)))  # _SC_NPROCESSORS_ONLN
    return n if n > 0 else 1


def self_exe() raises -> String:
    var b = Buf(4096)
    var n = Int(external_call["readlink", Int](Int("/proc/self/exe".as_c_string_span().ptr()), b.addr(), 4095))
    if n <= 0:
        raise Error("--workers > 1 needs Linux (/proc/self/exe)")
    var bytes = List[UInt8]()
    for i in range(n):
        bytes.append(b.get(i))
    return String(from_utf8_lossy=Span(bytes))


def _spawn(args: List[String]) -> Int:
    """fork + execv(args[0], args). Returns the child pid or -1."""
    var n = len(args)
    var total = 8 * (n + 1)
    for a in args:
        total += a.byte_length() + 1
    var b = Buf(total)
    var off = 8 * (n + 1)
    for i in range(n):
        b.set_int(8 * i, b.addr() + off)
        for c in args[i].as_bytes():
            b.set(off, c)
            off += 1
        off += 1  # NUL (Buf is zero-filled)
    var path = b.get_int(0)
    var argv = b.addr()
    var pid = Int(external_call["fork", Int32]())
    if pid == 0:
        _ = external_call["execv", Int32](path, argv)
        _ = external_call["_exit", Int32](Int32(127))
    _ = b.get(0)  # keepalive
    return pid


def _waitpid(pid: Int) -> Tuple[Int, Int]:
    """(pid or 0 if still running, raw wait status)."""
    var st = Buf(8)
    var r = Int(external_call["waitpid", Int32](Int32(pid), st.addr(), Int32(1)))  # WNOHANG
    return (r, st.get_i32(0))


def _kill(pid: Int, sig: Int):
    if pid > 0:
        _ = external_call["kill", Int32](Int32(pid), Int32(sig))


def _read_text(path: String) -> String:
    try:
        with open(path, "r") as f:
            return f.read()
    except:
        return String("")


def _unlink(path: String):
    var p = path
    _ = external_call["unlink", Int32](Int(p.as_c_string_span().ptr()))
    _ = p.byte_length()


def write_text(path: String, text: String):
    try:
        with open(path, "w") as f:
            f.write(text)
    except:
        pass


struct SupervisorHealth(HttpHandler):
    """health_check for the whole group. `state` is the address of an Int
    array owned by the supervisor: [workers, restarts, up_0 .. up_{N-1}]."""

    var path: String
    var state: Int
    var started_ms: Int

    def __init__(out self, path: String, state: Int):
        self.path = path
        self.state = state
        self.started_ms = mono_ms()

    def handle(mut self, req: HttpRequest, mut resp: HttpResponse) raises:
        if req.path != self.path:
            resp.status = 404
            resp.set_text("not found")
            return
        var n = peek_int(self.state)
        var up = 0
        for i in range(n):
            up += peek_int(self.state + 8 * (2 + i))
        resp.set_header("content-type", "application/json")
        var body = String('{"status":"')
        if up == n:
            resp.status = 200
            body += "Server available"
        else:
            resp.status = 503
            body += "Server not ready"
        body += '","workers":' + String(n) + ',"workers_up":' + String(up)
        body += ',"restarts":' + String(peek_int(self.state + 8))
        body += ',"uptime_ms":' + String(mono_ms() - self.started_ms) + "}"
        resp.set_text(body)


def _worker_args(
    exe: String, config: String, i: Int, n: Int, once: Bool, stats_file: String, err_file: String
) -> List[String]:
    var a = List[String]()
    a.append(exe)
    a.append("--config")
    a.append(config)
    a.append("--worker-id")
    a.append(String(i))
    a.append("--workers")
    a.append(String(n))
    a.append("--err-file")
    a.append(err_file)
    if stats_file != "":
        a.append("--stats-file")
        a.append(stats_file)
    if once:
        a.append("--exit-when-done")
    return a^


def run_supervisor(
    cfg: CollectorConfig, config: String, n: Int, once: Bool, stats: Bool, stop_fd: Int
) raises -> Int:
    """Run `n` workers until stopped. Returns the process exit status."""
    var exe = self_exe()
    if exe.byte_length() >= 4 and String(exe[byte = exe.byte_length() - 4 :]) == "/mojo":
        raise Error("--workers > 1 needs the built binary (mojo build), not `mojo run`")
    var prefix = String("/tmp/mojo-otelcol-") + String(Int(external_call["getpid", Int32]()))
    var pids = List[Int]()
    var started = List[Int]()
    var gen = List[Int]()
    var next_start = List[Int]()
    var fails = List[Int]()
    var done = List[Bool]()
    var stat_files = List[String]()
    var state = Buf(8 * (n + 2))
    state.set_int(0, n)
    for i in range(n):
        pids.append(0)
        started.append(0)
        gen.append(0)
        next_start.append(0)
        fails.append(0)
        done.append(False)
    # health_check served by the supervisor
    var hsrv = List[HttpServer[SupervisorHealth]]()
    for i in range(len(cfg.service_extensions)):
        var d = cfg.extensions[cfg.find(Kind.EXTENSION, cfg.service_extensions[i])].copy()
        if d.type_name == "health_check":
            var hc = HealthCheck.from_config(d.settings)
            try:
                hsrv.append(HttpServer[SupervisorHealth](SupervisorHealth(hc.path, state.addr()), hc.host, hc.port))
            except e:
                raise Error("health_check: cannot listen on " + hc.host + ":" + String(hc.port) + ": " + String(e))
    var rc = 0
    var stopping = False
    var stop_at = 0
    var restarts = 0
    while True:
        var now = mono_ms()
        var alive = 0
        var pending = 0
        for i in range(n):
            if pids[i] > 0:
                var w = _waitpid(pids[i])
                if w[0] == pids[i]:
                    var st = w[1]
                    var code = (st >> 8) & 0xFF
                    var sig = st & 0x7F
                    var normal = (st & 0x7F) == 0
                    var lived = now - started[i]
                    var pid = pids[i]
                    pids[i] = 0
                    state.set_int(8 * (2 + i), 0)
                    if stopping:
                        if (normal and code != 0) or (not normal and sig != 15 and sig != 9):
                            rc = 1
                    elif normal and code == 0:
                        done[i] = True
                    elif normal and code == EXIT_STARTUP and gen[i] == 1:
                        var msg = _read_text(prefix + ".w" + String(i) + ".err")
                        print("error: worker " + String(i) + " failed to start: " + String(msg.strip()))
                        rc = 1
                        stopping = True
                        stop_at = now
                        for k in range(n):
                            _kill(pids[k], 15)
                    else:
                        restarts += 1
                        state.set_int(8, restarts)
                        fails[i] = 0 if lived > 10000 else fails[i] + 1
                        var delay = 100
                        for _ in range(fails[i] - 1 if fails[i] > 0 else 0):
                            delay = delay * 2 if delay < 5000 else 5000
                        next_start[i] = now + delay
                        print(
                            "warning: worker " + String(i) + " (pid " + String(pid) + ") exited "
                            + (("with code " + String(code)) if normal else ("on signal " + String(sig)))
                            + "; restarting in " + String(delay) + " ms"
                        )
            if pids[i] == 0 and not done[i] and not stopping and now >= next_start[i]:
                var sf = String("")
                if stats:
                    sf = prefix + ".w" + String(i) + ".g" + String(gen[i]) + ".stats"
                    stat_files.append(sf)
                var pid = _spawn(_worker_args(exe, config, i, n, once, sf, prefix + ".w" + String(i) + ".err"))
                if pid < 0:
                    raise Error("fork failed")
                gen[i] += 1
                pids[i] = pid
                started[i] = now
                state.set_int(8 * (2 + i), 1)
            if pids[i] > 0:
                alive += 1
            elif not done[i]:
                pending += 1
        if alive == 0 and (pending == 0 or stopping):
            break
        if stopping and now - stop_at > KILL_AFTER_MS:
            for i in range(n):
                _kill(pids[i], 9)
            stop_at = now
        var fds = List[PollFd]()
        if stop_fd >= 0:
            fds.append(PollFd(stop_fd, 1))
        for h in range(len(hsrv)):
            hsrv[h].fds(fds)
        _ = poll_fds(fds, 50)
        for h in range(len(hsrv)):
            hsrv[h].service(fds)
        if stop_fd >= 0 and not stopping and fds[0].revents != 0:
            stopping = True
            stop_at = mono_ms()
            for i in range(n):
                _kill(pids[i], 15)
    for h in range(len(hsrv)):
        hsrv[h].close()
    if stats:
        var total = SelfMetrics()
        for f in stat_files:
            total.merge_lines(_read_text(f))
        var js = total.dump()
        print(String(js[byte = 0 : js.byte_length() - 1]) + ',"workers":' + String(n) + ',"restarts":' + String(restarts) + "}")
    for f in stat_files:
        _unlink(f)
    for i in range(n):
        _unlink(prefix + ".w" + String(i) + ".err")
    return rc
