"""COL-1390: OTTL differential corpus (fmt): the hash, flow-id, user-agent and log message parser
functions (XXH3, XXH128, CommunityID, UserAgent, ParseCEF/CLF/ELF/LEEF) run through the real contrib collector
and mojo-otelcol; the exported JSON and the startup accept/reject decision must be equal."""

from tests.pyref.harness import check, sh
from tests.pyref.ottl_corpus_run import run_corpus


def main() raises:
    run_corpus(
        (
            " tests/pyref/ottl_corpus/xxh.yaml"
            " tests/pyref/ottl_corpus/community_id.yaml"
            " tests/pyref/ottl_corpus/useragent.yaml"
            " tests/pyref/ottl_corpus/logparse.yaml"
        ),
        "fmt",
    )
    print("COL-1390 fmt ok")
