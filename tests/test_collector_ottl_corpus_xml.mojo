"""COL-1390: OTTL differential corpus (xml): ParseXML, ParseSimplifiedXML, GetXML, InsertXML, RemoveXML,
ConvertAttributesToElementsXML and ConvertTextToElementsXML (and the XPath subset behind them) run through
the real contrib collector and mojo-otelcol; the exported JSON and the startup accept/reject decision must
be equal. The corpus avoids XPath expressions that select one node twice (for example
`following-sibling::` from several context nodes): the real GetXML links the node into its result twice,
which loops forever and exhausts memory."""

from tests.pyref.harness import check, sh
from tests.pyref.ottl_corpus_run import run_corpus


def main() raises:
    run_corpus(" tests/pyref/ottl_corpus/xml.yaml", "xml")
    print("COL-1390 xml ok")
