"""mojo-otelcol: collector binary.

    mojo-otelcol --config path.yaml        run
    mojo-otelcol validate --config path    validate (parse, check, build components)
    mojo-otelcol --version
    mojo-otelcol --config path.yaml --workers N|auto    N worker processes (Linux)
Flags: --workers N|auto (or service.workers; default 1), --exit-when-done (stop once finite receivers are exhausted),
--stats (print self-metrics JSON at exit).
SIGHUP reloads the config file; the `opamp` extension reports to and takes remote config from an OpAMP server.
Build: mojo build -I build -I . cmd/mojo-otelcol/main.mojo -o mojo-otelcol
"""

from std.sys import CompilationTarget, argv

from std.ffi import external_call

from mojo_otel.collector.config import parse_config, parse_workers
from mojo_otel.collector.pipeline import Collector, open_hup_fd, open_stop_signalfd
from mojo_otel.opamp.manager import run_managed
from mojo_otel.collector.supervisor import (
    EXIT_STARTUP,
    cpu_count,
    run_supervisor,
    write_text,
)
from mojo_otel.collector.util import mono_ms, setenv

comptime VERSION = "0.1.0"


def _read(path: String) raises -> String:
    var text = String("")
    with open(path, "r") as f:
        text = f.read()
    return text^


def _usage():
    print(
        "usage: mojo-otelcol [validate] --config <file> [--workers N|auto]"
        " [--exit-when-done] [--stats] | --version"
    )


def main() raises:
    # SEC-050: files this process creates (file exporter output, queue/state files,
    # effective configs) are owner-only, like the real collector (0600).
    _ = external_call["umask", Int32](Int32(0o077))
    var args = argv()
    var config = String("")
    var validate = False
    var once = False
    var stats = False
    var workers = -1  # -1: from config; 0 = auto
    var worker_id = -1  # internal: set on worker processes by the supervisor
    var stats_file = String("")
    var err_file = String("")
    var i = 1
    while i < len(args):
        var a = String(args[i])
        if a == "--version" or a == "version":
            print("mojo-otelcol " + VERSION)
            return
        elif a == "validate":
            validate = True
        elif a == "--config" and i + 1 < len(args):
            i += 1
            config = String(args[i])
        elif a == "--exit-when-done":
            once = True
        elif a == "--stats":
            stats = True
        elif a == "--workers" and i + 1 < len(args):
            i += 1
            try:
                workers = parse_workers(String(args[i]))
            except e:
                raise Error("--workers: " + String(e))
        elif a == "--worker-id" and i + 1 < len(args):
            i += 1
            worker_id = Int(atol(String(args[i])))
        elif a == "--stats-file" and i + 1 < len(args):
            i += 1
            stats_file = String(args[i])
        elif a == "--err-file" and i + 1 < len(args):
            i += 1
            err_file = String(args[i])
        else:
            _usage()
            raise Error("unknown argument '" + a + "'")
        i += 1
    if config == "":
        _usage()
        raise Error("--config is required")
    var cfg = parse_config(_read(config))
    for w in cfg.warnings:
        print("warning: " + w)
    if len(cfg.errors) > 0:
        print(cfg.error_text())
        raise Error("invalid configuration: " + String(len(cfg.errors)) + " error(s)")
    if workers < 0:
        workers = cfg.workers
    if workers == 0:
        workers = cpu_count()
    comptime if CompilationTarget.is_macos():
        # SO_REUSEPORT does not load-balance on macOS (the kernel hands every
        # connection to one socket) and workers lean on Linux PR_SET_PDEATHSIG.
        if workers > 1 and worker_id < 0:
            print(
                "warning: --workers > 1 is Linux-only; running a single process on"
                " macOS"
            )
            workers = 1
    if validate:
        _ = Collector.build(cfg)
        print("configuration is valid")
        return
    if workers > 1 and worker_id < 0:
        var fd = open_stop_signalfd()
        var hup = open_hup_fd()
        var rc = run_supervisor(cfg, config, workers, once, stats, fd, hup)
        if rc != 0:
            external_call["exit", NoneType](Int32(rc))
        return
    if worker_id >= 0:
        # worker process of a supervisor: share the receiver ports, die with the parent
        setenv("MOJO_OTELCOL_REUSEPORT", "1")
        setenv("MOJO_OTELCOL_WORKER_ID", String(worker_id))
        setenv("MOJO_OTELCOL_WORKERS", String(workers))
        comptime if not CompilationTarget.is_macos():
            _ = external_call["prctl", Int32](
                Int32(1), Int(15)
            )  # PR_SET_PDEATHSIG, SIGTERM
    if worker_id < 0:
        # single process: managed loop (SIGHUP reload, opamp extension)
        var sfd = open_stop_signalfd()
        var hfd = open_hup_fd()
        var done = run_managed(config, _read(config), once, sfd, hfd)
        if stats_file != "":
            write_text(stats_file, done[].engine.metrics.to_lines())
        elif stats:
            print(done[].engine.metrics.dump())
        return
    var col = Collector()
    try:
        col = Collector.build(cfg, max(worker_id, 0), workers)
        var fd = open_stop_signalfd()
        col.run(fd, once)
    except e:
        if worker_id < 0:
            raise e^
        if err_file != "":
            write_text(err_file, String(e))
        print("error: " + String(e))
        external_call["exit", NoneType](Int32(1 if col.ran else EXIT_STARTUP))
    if stats_file != "":
        write_text(stats_file, col.engine.metrics.to_lines())
    elif stats:
        print(col.engine.metrics.dump())
