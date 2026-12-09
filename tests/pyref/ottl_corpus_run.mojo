"""Shared driver for the OTTL differential corpus tests (COL-1390): runs
tests/pyref/ottl_diff.py on corpus files against the real contrib collector
(scripts/fetch_otelcol.sh) and the built mojo-otelcol ($MOJO_OTELCOL_BIN)."""

from tests.pyref.harness import check, sh


def run_corpus(files: String, tag: String) raises:
    check(
        sh('test -n "$MOJO_OTELCOL_BIN"') == 0,
        "MOJO_OTELCOL_BIN is not set (scripts/test.sh builds it)",
    )
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch the real collector")
    var cmd = "python3 -I tests/pyref/ottl_diff.py " + files
    cmd += ' --real build/otelcol/otelcol-contrib --mojo "$MOJO_OTELCOL_BIN"'
    cmd += " --verify-stats tests/pyref/ottl_corpus_stats.json"
    var rc = sh(cmd)
    check(
        rc == 0,
        "COL-1390 "
        + tag
        + ": the OTTL corpus differs from the real collector beyond the documented"
        " xfail entries (see FAIL lines above)",
    )
