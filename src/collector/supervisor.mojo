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
from std.os import getenv
from std.sys import CompilationTarget

from mojo_otel.collector.config import CollectorConfig, Kind, parse_config
from mojo_otel.collector.extensions import HealthCheck
from mojo_otel.collector.stats import SelfMetrics
from mojo_otel.collector.util import hex_of, mono_ms
from mojo_otel.collector.yaml import Node
from mojo_otel.mem import Buf, peek_int, poke_int
from mojo_otel.opamp.agent import OpampAgent
from mojo_otel.opamp.manager import (
    ConfigState,
    opamp_settings_of,
    remote_to_node,
    health_for,
    validate_text,
)
from mojo_otel.opamp.proto import RCS_APPLIED, RCS_APPLYING, RCS_FAILED
from mojo_otel.opamp.state import mkdir_p, read_file, unix_nanos, write_atomic
from mojo_otel.server.http1 import HttpHandler, HttpRequest, HttpResponse, HttpServer
from mojo_otel.server.sock import PollFd, poll_fds

comptime EXIT_STARTUP = 78  # worker could not build/start (config, bind)
comptime KILL_AFTER_MS = 30000


def cpu_count() -> Int:
    var n = Int(external_call["sysconf", Int](Int32(84)))  # _SC_NPROCESSORS_ONLN
    return n if n > 0 else 1


def self_exe() raises -> String:
    var b = Buf(4096)
    var n = 0
    comptime if CompilationTarget.is_macos():
        var sz = Buf(4)
        sz.set_i32(0, 4095)
        if external_call["_NSGetExecutablePath", Int32](b.addr(), sz.addr()) == 0:
            while n < 4095 and b.get(n) != 0:
                n += 1
        _ = sz.get(0)
    else:
        n = Int(
            external_call["readlink", Int](
                Int("/proc/self/exe".as_c_string_span().ptr()), b.addr(), 4095
            )
        )
    if n <= 0:
        raise Error("--workers > 1 cannot find the executable path")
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
    var r = Int(
        external_call["waitpid", Int32](Int32(pid), st.addr(), Int32(1))
    )  # WNOHANG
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


def _private_tmpdir() raises -> String:
    """A fresh owner-only (0700) directory from mkdtemp(3)."""
    var t = getenv("TMPDIR")
    var base = t if t != "" else String("/tmp")
    var tmpl = base + "/mojo-otelcol-XXXXXX"
    var b = List[UInt8]()
    for c in tmpl.as_bytes():
        b.append(c)
    b.append(0)
    var r = external_call["mkdtemp", Int](b.unsafe_ptr())
    var out = String(from_utf8_lossy=Span(b)[: len(b) - 1])
    _ = b[0]
    if r == 0:
        raise Error("cannot create a private temporary directory under " + base)
    return out^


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
    exe: String,
    config: String,
    i: Int,
    n: Int,
    once: Bool,
    stats_file: String,
    err_file: String,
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
    cfg: CollectorConfig,
    base_config: String,
    n: Int,
    once: Bool,
    stats: Bool,
    stop_fd: Int,
    hup_fd: Int = -1,
) raises -> Int:
    """Run `n` workers until stopped. Returns the process exit status.

    The supervisor also runs the `opamp` extension and handles SIGHUP: a new
    configuration (remote or file) is validated here, written to
    `<state_dir>/effective-<generation>.yaml` and applied by a rolling restart
    of the workers, one at a time, each given 0.5 s to prove it started. A
    worker that cannot start the new config (exit 78) aborts the roll: the
    workers already restarted go back to the previous config and the failure
    is reported (RemoteConfigStatus FAILED)."""
    var exe = self_exe()
    if (
        exe.byte_length() >= 4
        and String(exe[byte = exe.byte_length() - 4 :]) == "/mojo"
    ):
        raise Error("--workers > 1 needs the built binary (mojo build), not `mojo run`")
    var prefix = _private_tmpdir() + "/w"  # SEC-051: not a predictable /tmp name
    var config = base_config  # config file path workers are started with
    var agents = List[OpampAgent]()
    var osettings = opamp_settings_of(cfg)
    var sdir = osettings[0].state_dir if len(osettings) > 0 else String("")
    var cs = ConfigState(base_config, read_file(base_config), sdir)
    var generation = 0
    var health_cfg = cfg.copy()
    if len(osettings) > 0:
        var restored = List[UInt8]()
        if osettings[0].accepts_remote_config:
            restored = cs.load_persisted()
        if len(restored) > 0:
            try:
                var t = cs.effective()
                if validate_text(t) == "":
                    mkdir_p(sdir)
                    config = sdir + "/effective-0.yaml"
                    write_atomic(config, t)
                    health_cfg = parse_config(t)
                else:
                    cs.remote = Node(Node.MAP)
                    restored = List[UInt8]()
            except:
                cs.remote = Node(Node.MAP)
                restored = List[UInt8]()
        agents.append(OpampAgent(osettings[0].copy()))
        if len(restored) > 0:
            agents[0].set_remote_status(restored, RCS_APPLIED, "")
            agents[0].rcs_dirty = False
        agents[0].set_health(health_for(health_cfg, unix_nanos()))
        try:
            agents[0].set_effective_config(cs.effective())
        except:
            pass
    var prev_config = config
    var planned = List[Bool]()
    var roll_active = False
    var roll_idx = 0
    var roll_phase = 0
    var roll_back = False
    var roll_hash = List[UInt8]()
    var roll_remote = Node(Node.MAP)
    var roll_base = String("")
    var roll_from_remote = False
    var roll_error = String("")
    var roll_end = 0
    var hup_pending = False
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
        planned.append(False)
    # health_check served by the supervisor
    var hsrv = List[HttpServer[SupervisorHealth]]()
    for i in range(len(cfg.service_extensions)):
        var d = cfg.extensions[
            cfg.find(Kind.EXTENSION, cfg.service_extensions[i])
        ].copy()
        if d.type_name == "health_check":
            var hc = HealthCheck.from_config(d.settings)
            try:
                hsrv.append(
                    HttpServer[SupervisorHealth](
                        SupervisorHealth(hc.path, state.addr()), hc.host, hc.port
                    )
                )
            except e:
                raise Error(
                    "health_check: cannot listen on "
                    + hc.host
                    + ":"
                    + String(hc.port)
                    + ": "
                    + String(e)
                )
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
                    if planned[i] and not stopping:
                        planned[i] = False  # rolling restart: respawned below
                        gen[i] = 0
                        next_start[i] = now
                    elif stopping:
                        if (normal and code != 0) or (
                            not normal and sig != 15 and sig != 9
                        ):
                            rc = 1
                    elif normal and code == 0:
                        done[i] = True
                    elif (
                        normal
                        and code == EXIT_STARTUP
                        and gen[i] == 1
                        and roll_active
                        and roll_idx == i
                    ):
                        roll_error = String(
                            _read_text(prefix + ".w" + String(i) + ".err").strip()
                        )
                        if roll_error == "":
                            roll_error = (
                                "worker "
                                + String(i)
                                + " could not start the new configuration"
                            )
                        config = prev_config  # the respawn below must already use the previous config
                        gen[i] = 0
                        next_start[i] = now
                    elif normal and code == EXIT_STARTUP and gen[i] == 1:
                        var msg = _read_text(prefix + ".w" + String(i) + ".err")
                        print(
                            "error: worker "
                            + String(i)
                            + " failed to start: "
                            + String(msg.strip())
                        )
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
                            "warning: worker "
                            + String(i)
                            + " (pid "
                            + String(pid)
                            + ") exited "
                            + (
                                ("with code " + String(code)) if normal else (
                                    "on signal " + String(sig)
                                )
                            )
                            + "; restarting in "
                            + String(delay)
                            + " ms"
                        )
            if pids[i] == 0 and not done[i] and not stopping and now >= next_start[i]:
                var sf = String("")
                if stats:
                    sf = prefix + ".w" + String(i) + ".g" + String(gen[i]) + ".stats"
                    stat_files.append(sf)
                var pid = _spawn(
                    _worker_args(
                        exe, config, i, n, once, sf, prefix + ".w" + String(i) + ".err"
                    )
                )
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
        if roll_active and not stopping:
            if roll_error != "":
                # a worker refused the new config: restart the ones already on it with the previous config
                print("error: rolling restart failed: " + roll_error)
                if roll_from_remote and len(agents) > 0:
                    agents[0].set_remote_status(roll_hash, RCS_FAILED, roll_error)
                    agents[0].flush(now)
                config = prev_config
                roll_error = String("")
                if roll_idx == 0:
                    roll_active = False
                else:
                    roll_back = True
                    roll_end = roll_idx
                    roll_idx = 0
                    roll_phase = 0
                    roll_from_remote = False
            elif roll_phase == 0:
                if roll_idx >= roll_end:
                    roll_active = False
                    if not roll_back:
                        if roll_from_remote:
                            cs.remote = roll_remote.copy()
                            cs.have_remote = True
                            try:
                                cs.persist(roll_hash)
                            except e:
                                print(
                                    "opamp: cannot persist the remote config: "
                                    + String(e)
                                )
                            print(
                                "opamp: remote config " + hex_of(roll_hash) + " applied"
                            )
                        else:
                            cs.base_text = roll_base
                            print("reloaded " + base_config)
                        try:
                            health_cfg = parse_config(cs.effective())
                        except:
                            pass
                        if len(agents) > 0:
                            agents[0].set_health(health_for(health_cfg, unix_nanos()))
                            try:
                                agents[0].set_effective_config(cs.effective())
                            except:
                                pass
                            if roll_from_remote:
                                agents[0].set_remote_status(roll_hash, RCS_APPLIED, "")
                            agents[0].flush(now)
                    roll_back = False
                else:
                    planned[roll_idx] = True
                    if pids[roll_idx] > 0:
                        _kill(pids[roll_idx], 15)
                        roll_phase = 1
                    else:
                        planned[roll_idx] = False
                        gen[roll_idx] = 0
                        next_start[roll_idx] = now
                        roll_phase = 1
            elif roll_phase == 1:
                if pids[roll_idx] > 0 and not planned[roll_idx]:
                    roll_phase = 2
            elif roll_phase == 2:
                if pids[roll_idx] > 0 and now - started[roll_idx] >= 500:
                    roll_idx += 1
                    roll_phase = 0
        if not roll_active and not stopping:
            var new_text = String("")
            var begin = False
            var remote_new = Node(Node.MAP)
            var err = String("")
            if len(agents) > 0 and agents[0].has_remote():
                var rc = agents[0].pop_remote()
                roll_hash = rc.hash.copy()
                roll_from_remote = True
                agents[0].set_remote_status(rc.hash, RCS_APPLYING, "")
                agents[0].flush(now)
                try:
                    remote_new = remote_to_node(rc)
                    new_text = cs.compose_with(cs.base_text, remote_new)
                    err = validate_text(new_text)
                except e:
                    err = String(e)
                if err != "":
                    print(
                        "opamp: remote config " + hex_of(rc.hash) + " rejected: " + err
                    )
                    agents[0].set_remote_status(rc.hash, RCS_FAILED, err)
                    agents[0].flush(now)
                else:
                    begin = True
            elif hup_pending:
                hup_pending = False
                roll_from_remote = False
                var file_text = read_file(base_config)
                try:
                    new_text = cs.compose_with(file_text, cs.remote)
                    err = validate_text(
                        new_text
                    ) if file_text.strip() != "" else String(
                        "cannot read " + base_config
                    )
                except e:
                    err = String(e)
                if err != "":
                    print(
                        "error: reload of "
                        + base_config
                        + " failed: "
                        + err
                        + "; keeping the running configuration"
                    )
                else:
                    roll_base = file_text
                    begin = True
            if begin:
                try:
                    var dir = sdir if sdir != "" else _private_tmpdir()
                    mkdir_p(dir)
                    if generation == 0:
                        write_atomic(dir + "/effective-0.yaml", cs.effective())
                        prev_config = dir + "/effective-0.yaml"
                    else:
                        prev_config = config
                    generation += 1
                    config = dir + "/effective-" + String(generation) + ".yaml"
                    write_atomic(config, new_text)
                    roll_remote = remote_new^
                    roll_active = True
                    roll_idx = 0
                    roll_end = n
                    roll_phase = 0
                    roll_back = False
                except e:
                    print("error: cannot stage the new configuration: " + String(e))
                    if roll_from_remote and len(agents) > 0:
                        agents[0].set_remote_status(roll_hash, RCS_FAILED, String(e))
                        agents[0].flush(now)
        if stopping and now - stop_at > KILL_AFTER_MS:
            for i in range(n):
                _kill(pids[i], 9)
            stop_at = now
        var fds = List[PollFd]()
        if stop_fd >= 0:
            fds.append(PollFd(stop_fd, 1))
        for h in range(len(hsrv)):
            hsrv[h].fds(fds)
        var hup_at = len(fds)
        if hup_fd >= 0:
            fds.append(PollFd(hup_fd, 1))
        if len(agents) > 0:
            agents[0].fds(fds)
        _ = poll_fds(fds, 0 if (len(agents) > 0 and agents[0].has_buffered()) else 50)
        for h in range(len(hsrv)):
            hsrv[h].service(fds)
        if hup_fd >= 0 and fds[hup_at].revents != 0:
            var junk = Buf(64)
            _ = external_call["recv", Int](Int32(hup_fd), junk.addr(), 64, Int32(0))
            _ = junk.get(0)  # keepalive (freed before recv otherwise)
            hup_pending = True
        if len(agents) > 0:
            agents[0].service(fds, mono_ms())
            agents[0].tick(mono_ms())
        if stop_fd >= 0 and not stopping and fds[0].revents != 0:
            stopping = True
            stop_at = mono_ms()
            for i in range(n):
                _kill(pids[i], 15)
    if len(agents) > 0:
        agents[0].shutdown()
    for h in range(len(hsrv)):
        hsrv[h].close()
    if stats:
        var total = SelfMetrics()
        for f in stat_files:
            total.merge_lines(_read_text(f))
        var js = total.dump()
        print(
            String(js[byte = 0 : js.byte_length() - 1])
            + ',"workers":'
            + String(n)
            + ',"restarts":'
            + String(restarts)
            + "}"
        )
    for f in stat_files:
        _unlink(f)
    for i in range(n):
        _unlink(prefix + ".w" + String(i) + ".err")
    return rc
