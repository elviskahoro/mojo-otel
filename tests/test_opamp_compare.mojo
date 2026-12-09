"""OPAMP-401: compare mojo-otelcol's OpAMP messages and remote-config flow with
the real contrib `opamp` extension and `opampsupervisor` (v0.166.0) against the
same reference server. Intentional differences are whitelisted in
tests/pyref/opamp_compare.py and documented in docs/collector.md. Skips when
build/otelcol/otelcol-contrib or build/opampsupervisor/opampsupervisor is
missing (scripts/fetch_otelcol.sh, scripts/fetch_opampsupervisor.sh). Ports 15055-15060."""

from tests.pyref.harness import check, sh


def main() raises:
    if (
        sh("bash scripts/fetch_otelcol.sh && bash scripts/fetch_opampsupervisor.sh")
        != 0
    ):
        print(
            "test_opamp_compare: skipped (cannot fetch the real collector /"
            " opampsupervisor)"
        )
        return
    var rc = sh("python3 tests/pyref/opamp_compare.py > /tmp/opamp_compare.out 2>&1")
    _ = sh("cat /tmp/opamp_compare.out")
    check(rc == 0, "opamp_compare.py failed (see output above)")
    print("test_opamp_compare: done")
