"""mojo-otelcol: collector binary.

    mojo-otelcol --config path.yaml        run
    mojo-otelcol validate --config path    validate (parse, check, build components)
    mojo-otelcol --version
Flags: --exit-when-done (stop once finite receivers are exhausted),
--stats (print self-metrics JSON at exit).
Build: mojo build -I build -I . cmd/mojo-otelcol/main.mojo -o mojo-otelcol
"""

from std.sys import argv

from mojo_otel.collector.config import parse_config
from mojo_otel.collector.pipeline import Collector, open_stop_signalfd

comptime VERSION = "0.1.0"


def _read(path: String) raises -> String:
    var text = String("")
    with open(path, "r") as f:
        text = f.read()
    return text^


def _usage():
    print("usage: mojo-otelcol [validate] --config <file> [--exit-when-done] [--stats] | --version")


def main() raises:
    var args = argv()
    var config = String("")
    var validate = False
    var once = False
    var stats = False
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
    var col = Collector.build(cfg)
    if validate:
        print("configuration is valid")
        return
    var fd = open_stop_signalfd()
    col.run(fd, once)
    if stats:
        print(col.engine.metrics.dump())
