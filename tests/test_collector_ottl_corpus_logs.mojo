"""COL-1390: OTTL differential corpus (logs): every entry runs through the real
contrib collector and mojo-otelcol ($MOJO_OTELCOL_BIN, built by scripts/test.sh)
and the exported JSON, and the startup accept/reject decision, must be equal
(entries with an `xfail` reason are documented known gaps)."""

from tests.pyref.harness import check, sh
from tests.pyref.ottl_corpus_run import run_corpus


def main() raises:
    check(
        sh("python3 -I tests/pyref/ottl_inventory.py --check") == 0,
        "COL-1391 docs/ottl-coverage.md is stale or inconsistent",
    )
    print("COL-1391 ok")
    run_corpus(
        (
            " tests/pyref/ottl_corpus/log_editors.yaml"
            " tests/pyref/ottl_corpus/log_basic.yaml"
            " tests/pyref/ottl_corpus/clickstack.yaml"
            " tests/pyref/ottl_corpus/readme_examples.yaml"
            " tests/pyref/ottl_corpus/regex_re2.yaml"
        ),
        "logs",
    )
    print("COL-1390 logs ok")
