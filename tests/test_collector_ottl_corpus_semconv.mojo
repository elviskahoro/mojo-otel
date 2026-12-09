"""COL-1390: OTTL differential corpus (semconv): set_semconv_span_name for every span kind and semconv
attribute family (http, rpc, db, messaging), the version rules (1.37.0 to 1.43.0, fully qualified rpc method from
1.39.0) and its argument checks, against the real contrib collector."""

from tests.pyref.harness import check, sh
from tests.pyref.ottl_corpus_run import run_corpus


def main() raises:
    run_corpus(
        " tests/pyref/ottl_corpus/semconv.yaml tests/pyref/ottl_corpus/span_kind.yaml",
        "semconv",
    )
    print("COL-1390 semconv ok")
