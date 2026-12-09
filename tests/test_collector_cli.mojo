"""COL-180: CLI: --version, validate, clear startup errors and exit codes."""

from mojo_otel.collector.util import find_at
from tests.pyref.colproc import use_binary
from tests.pyref.harness import check, read_text, sh


def run(args: String, outfile: String) -> Int:
    var cmd = String("")
    if use_binary():
        cmd = "$MOJO_OTELCOL_BIN " + args
    else:
        cmd = "pixi run mojo run -I build -I . cmd/mojo-otelcol/main.mojo " + args
    return sh(cmd + " > " + outfile + " 2>&1")


def write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def main() raises:
    check(
        run("--version", "/tmp/col_cli.out") == 0
        and find_at(read_text("/tmp/col_cli.out"), "mojo-otelcol 0.1.0") >= 0,
        "COL-180 --version",
    )
    write(
        "/tmp/col_cli_good.yaml",
        (
            "receivers:\n  otlp:\n    protocols:\n      grpc:\n        endpoint:"
            " 127.0.0.1:14560\nexporters:\n  debug:\n  nop:\nservice:\n  pipelines:\n  "
            "  logs:\n      receivers: [otlp]\n      exporters: [debug]\n"
        ),
    )
    check(
        run("validate --config /tmp/col_cli_good.yaml", "/tmp/col_cli.out") == 0,
        "COL-180 validate ok",
    )
    var out = read_text("/tmp/col_cli.out")
    check(
        find_at(out, "configuration is valid") >= 0
        and find_at(out, "unused exporter 'nop'") >= 0,
        "COL-180 valid + unused warning: " + out,
    )
    var bad = List[List[String]]()
    def_bad(
        bad,
        (
            "receivers:\n  otlp:\nexporters:\n  debug:\nservice:\n  pipelines:\n   "
            " logs:\n      receivers: [otlp]\n      exporters: [debug]\n"
        ),
        "'protocols' must enable at least one",
    )
    def_bad(
        bad,
        (
            "receivers:\n  otlp:\n    protocols:\n      thrift:\nexporters:\n "
            " debug:\nservice:\n  pipelines:\n    logs:\n      receivers: [otlp]\n     "
            " exporters: [debug]\n"
        ),
        "unknown protocol 'thrift'",
    )
    def_bad(
        bad,
        (
            "receivers:\n  testdata:\nexporters:\n  clickhouse:\nservice:\n "
            " pipelines:\n    logs:\n      receivers: [testdata]\n      exporters:"
            " [clickhouse]\n"
        ),
        "'endpoint' is required",
    )
    def_bad(
        bad,
        (
            "receivers:\n  testdata:\nprocessors:\n  batch:\n    timeout:"
            " soon\nexporters:\n  debug:\nservice:\n  pipelines:\n    logs:\n     "
            " receivers: [testdata]\n      processors: [batch]\n      exporters:"
            " [debug]\n"
        ),
        "expects a duration",
    )
    def_bad(
        bad,
        (
            "receivers:\n  testdata:\nprocessors:\n  transform:\n    log_statements:\n "
            "     - context: log\n        statements:\n          - set(log.nope,"
            " 1)\nexporters:\n  debug:\nservice:\n  pipelines:\n    logs:\n     "
            " receivers: [testdata]\n      processors: [transform]\n      exporters:"
            " [debug]\n"
        ),
        "unknown path",
    )
    def_bad(
        bad,
        (
            "receivers:\n  testdata:\nexporters:\n  debug:\nservice:\n  pipelines:\n   "
            " logs:\n      receivers: [testdata]\n      exporters: [nope]\n"
        ),
        "exporter 'nope' is not defined",
    )
    for i in range(len(bad)):
        write("/tmp/col_cli_bad.yaml", bad[i][0])
        check(
            run("validate --config /tmp/col_cli_bad.yaml", "/tmp/col_cli.out") != 0,
            "COL-181 expected failure: " + bad[i][1],
        )
        out = read_text("/tmp/col_cli.out")
        check(
            find_at(out, bad[i][1]) >= 0,
            "COL-181 expected '" + bad[i][1] + "' in: " + out,
        )
    check(
        run("validate --config /tmp/col_cli_missing.yaml", "/tmp/col_cli.out") != 0
        and find_at(read_text("/tmp/col_cli.out"), "No such file") >= 0,
        "COL-181 missing file",
    )
    check(run("--bogus", "/tmp/col_cli.out") != 0, "COL-181 unknown flag")
    # a port already in use is a clear startup error
    _ = sh(
        'python3 -I -c "import'
        " socket,time;s=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind(('127.0.0.1',14561));s.listen(1);time.sleep(60)\""
        " & echo $! > /tmp/col_cli_py.pid"
    )
    _ = sh("sleep 1")
    write(
        "/tmp/col_cli_busy.yaml",
        (
            "receivers:\n  otlp:\n    protocols:\n      grpc:\n        endpoint:"
            " 127.0.0.1:14561\nexporters:\n  debug:\nservice:\n  pipelines:\n   "
            " logs:\n      receivers: [otlp]\n      exporters: [debug]\n"
        ),
    )
    var rc = run("--config /tmp/col_cli_busy.yaml", "/tmp/col_cli.out")
    _ = sh("kill $(cat /tmp/col_cli_py.pid) 2>/dev/null")
    out = read_text("/tmp/col_cli.out")
    check(
        rc != 0 and find_at(out, "cannot start grpc listener on 127.0.0.1:14561") >= 0,
        "COL-182 port in use: " + out,
    )
    print("COL-180 ok")


def def_bad(mut l: List[List[String]], text: String, needle: String):
    var x = List[String]()
    x.append(text)
    x.append(needle)
    l.append(x^)
