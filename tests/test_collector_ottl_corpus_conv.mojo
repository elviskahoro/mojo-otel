"""COL-1390: OTTL differential corpus (conv): every entry runs through the real
contrib collector and mojo-otelcol ($MOJO_OTELCOL_BIN, built by scripts/test.sh)
and the exported JSON, and the startup accept/reject decision, must be equal
(entries with an `xfail` reason are documented known gaps)."""

from tests.pyref.harness import check, sh
from tests.pyref.ottl_corpus_run import run_corpus


def main() raises:
    run_corpus(" tests/pyref/ottl_corpus/log_converters.yaml", "conv")
    print("COL-1390 conv ok")
