"""Start / stop the Rust otap-dataflow engine (build/dfe/df_engine) for e2e tests.
Output files follow the config's `{signal}_{core_id}_{generation}` template."""

from tests.pyref.harness import check, sh, sleep_ms


def dfe_up(name: String, port: Int) raises:
    """Build the engine, remove old /tmp/dfe_<name>_* output, start it with
    tests/pyref/dfe_<name>.yaml and wait until `port` accepts connections."""
    check(sh("bash scripts/build_dfe.sh") == 0, "build df_engine")
    _ = sh("rm -f /tmp/dfe_" + name + "_*.jsonl /tmp/dfe_" + name + ".pid")
    _ = sh(
        "build/dfe/df_engine --config tests/pyref/dfe_"
        + name
        + ".yaml > /tmp/dfe_"
        + name
        + ".log 2>&1 & echo $! > /tmp/dfe_"
        + name
        + ".pid"
    )
    for _i in range(100):
        if (
            sh("bash -c 'exec 3<>/dev/tcp/127.0.0.1/" + String(port) + "' 2>/dev/null")
            == 0
        ):
            return
        sleep_ms(100)
    raise Error("df_engine did not start; see /tmp/dfe_" + name + ".log")


def dfe_down(name: String):
    _ = sh("kill $(cat /tmp/dfe_" + name + ".pid) 2>/dev/null")
