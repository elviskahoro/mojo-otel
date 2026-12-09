"""COL-1390: OTTL differential corpus (ctx): every entry runs through the real
contrib collector and mojo-otelcol ($MOJO_OTELCOL_BIN, built by scripts/test.sh)
and the exported JSON, and the startup accept/reject decision, must be equal
(entries with an `xfail` reason are documented known gaps)."""

from tests.pyref.harness import check, sh
from tests.pyref.ottl_corpus_run import run_corpus


def main() raises:
    run_corpus(
        (
            " tests/pyref/ottl_corpus/span.yaml tests/pyref/ottl_corpus/spanevent.yaml"
            " tests/pyref/ottl_corpus/metric.yaml"
            " tests/pyref/ottl_corpus/datapoint.yaml"
            " tests/pyref/ottl_corpus/resource_scope.yaml"
            " tests/pyref/ottl_corpus/filter.yaml"
            " tests/pyref/ottl_corpus/time_funcs.yaml"
            " tests/pyref/ottl_corpus/parsers_misc.yaml"
            " tests/pyref/ottl_corpus/csv_url.yaml"
            " tests/pyref/ottl_corpus/metric_agg.yaml"
            " tests/pyref/ottl_corpus/dp_summary.yaml"
            " tests/pyref/ottl_corpus/quantile.yaml"
            " tests/pyref/ottl_corpus/paths_real.yaml"
            " tests/pyref/ottl_corpus/hash_misc.yaml"
            " tests/pyref/ottl_corpus/fn_args.yaml"
        ),
        "ctx",
    )
    print("COL-1390 ctx ok")
