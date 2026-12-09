"""COL-1390: OTTL differential corpus (hist): extract_percentile_metric,
convert_exponential_histogram_to_histogram and merge_histogram_buckets run through the real contrib collector
and mojo-otelcol; the exported JSON (floats within the entry's tolerance) and the startup accept/reject
decision must be equal."""

from tests.pyref.harness import check, sh
from tests.pyref.ottl_corpus_run import run_corpus


def main() raises:
    run_corpus(
        (
            " tests/pyref/ottl_corpus/hist_funcs.yaml"
            " tests/pyref/ottl_corpus/hist_merge.yaml"
            " tests/pyref/ottl_corpus/datapoint_types.yaml"
        ),
        "hist",
    )
    print("COL-1390 hist ok")
