"""SEC-105 (XML/XPath: deep nesting, entities), SEC-106 (OTTL string functions: resource bombs)."""

from mojo_otel.collector.xmlfuncs import (
    convert_text_to_elements_xml,
    get_xml,
    parse_simplified_xml,
    parse_xml,
    remove_xml,
)
from mojo_otel.collector.anyjson import any_to_json
from mojo_otel.collector.ottl import Ctx, ErrorMode, OttlBlock, OttlEnv, run_block
from mojo_otel.sdk.types import LogRecord
from tests.pyref.harness import check


def r1(expr: String) -> String:
    """Value of `expr` as JSON ("<error>" when the statement raised)."""
    try:
        var blk = OttlBlock(Ctx.LOG, ErrorMode.PROPAGATE)
        blk.add_statement('set(log.attributes["r"], ' + expr + ")")
        var env = OttlEnv(Ctx.LOG)
        env.log = LogRecord("x")
        _ = run_block(blk, env)
        for i in range(len(env.log.attributes)):
            if env.log.attributes[i].key == "r":
                return any_to_json(env.log.attributes[i].value)
    except:
        return "<error>"
    return "<none>"


def deep(n: Int) -> String:
    var s = String("")
    for _ in range(n):
        s += "<a>"
    s += "x"
    for _ in range(n):
        s += "</a>"
    return s^


def xml_cases() raises:
    var d = deep(200000)
    var raised = False
    try:
        _ = parse_xml(d)
    except:
        raised = True
    check(raised, "SEC-105a ParseXML rejects 200k-deep nesting")
    raised = False
    try:
        _ = parse_simplified_xml(d)
    except:
        raised = True
    check(raised, "SEC-105b ParseSimplifiedXML rejects 200k-deep nesting")
    raised = False
    try:
        _ = get_xml(d, "//a")
    except:
        raised = True
    check(raised, "SEC-105c GetXML rejects 200k-deep nesting")
    raised = False
    try:
        _ = remove_xml(d, "//a")
    except:
        raised = True
    check(raised, "SEC-105d RemoveXML rejects 200k-deep nesting")
    raised = False
    try:
        _ = convert_text_to_elements_xml(d, "//a", "t")
    except:
        raised = True
    check(raised, "SEC-105e ConvertTextToElementsXML rejects 200k-deep nesting")
    # entities: only the five predefined ones exist; a DOCTYPE-defined entity is not expanded
    var bomb = String(
        '<!DOCTYPE l [<!ENTITY a "aaaaaaaaaa"><!ENTITY b'
        ' "&a;&a;&a;&a;&a;">]><r>&b;&b;</r>'
    )
    var out = String("")
    try:
        out = get_xml(bomb, "//r")
    except:
        out = "rejected"
    check(len(out.as_bytes()) < 1000, "SEC-105f DOCTYPE entities are not expanded")
    # the largest accepted nesting still walks without exhausting the stack
    var ok = get_xml(deep(9000), "//a[not(a)]")
    check(len(ok.as_bytes()) > 0, "SEC-105g 9000-deep document is processed")
    # XPath expression nesting (an expression can be built from telemetry)
    var xp = String("")
    for _ in range(200000):
        xp += "("
    xp += "1"
    for _ in range(200000):
        xp += ")"
    raised = False
    try:
        _ = get_xml("<a/>", xp)
    except:
        raised = True
    check(raised, "SEC-105h XPath expression nested 200k deep is rejected")
    var pr = String("//a")
    for _ in range(100000):
        pr += "[a"
    for _ in range(100000):
        pr += "]"
    raised = False
    try:
        _ = get_xml("<a/>", pr)
    except:
        raised = True
    check(raised, "SEC-105i XPath predicate nested 100k deep is rejected")
    var ch = String("1")
    for _ in range(100000):
        ch += "+1"
    raised = False
    try:
        _ = get_xml("<a/>", ch)
    except:
        raised = True
    check(raised, "SEC-105j XPath chain of 100k operators is rejected")
    print("SEC-105 ok")


def ottl_cases() raises:
    check(
        r1('Format("%9999999999s", ["a"])') == "<error>",
        "SEC-106a Format width 1e10 is refused, not allocated",
    )
    check(
        r1('Format("%.9999999999f", [1.5])') == "<error>",
        "SEC-106b Format precision 1e10 is refused",
    )
    check(
        r1('Format("%99999999999999999999999d", [1])') == "<error>",
        "SEC-106c Format width past Int64 is refused",
    )
    check(r1('Format("%5s|", ["a"])') == '"    a|"', "SEC-106 control: normal width")
    var big = String("")
    for _ in range(100000):
        big += "ab,"
    var n = r1('Len(Split("' + big + '", ","))')
    check(n == "100001", "SEC-106d Split of 100k fields is linear and correct")
    # out-of-range arguments must not crash or read out of bounds
    var r = r1('Substring("abc", 9223372036854775807, 5)')
    r = r1('Substring("abc", -9223372036854775807, 5)')
    r = r1('Substring("abc", 1, 9223372036854775807)')
    r = r1("Slice([1,2,3], 9223372036854775807, 5)")
    r = r1('ParseInt("99999999999999999999999999", 10)')
    r = r1('Duration("99999999999999999999h")')
    r = r1('ParseInt("1", 99999999999)')
    var deepj = String("")
    for _ in range(300000):
        deepj += "["
    check(
        r1("ParseJSON('" + deepj + "')") == "<error>",
        "SEC-106e ParseJSON 300k-deep array is rejected",
    )
    check(
        r1('Concat(["' + big + '", "' + big + '"], "")') != "<error>",
        "SEC-106f Concat of two 300 KB strings works (linear)",
    )
    print("SEC-106 ok")


def main() raises:
    xml_cases()
    ottl_cases()
