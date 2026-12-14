"""COL-1300..COL-1306: the OTTL functions and contexts added for transform
processor parity (hashes, base64, durations and time parts, case conversion,
Format, Sort/Index/Keys/Values/Coalesce, ParseKeyValue, math, map literals,
bytes literals, resource/scope/spanevent contexts, metric editors). Their
behaviour against the real collector is measured by the corpus tests
(COL-1390, tests/pyref/ottl_corpus/); these are the fast unit checks."""

from mojo_otel.collector.anyjson import any_to_json
from mojo_otel.collector.ottl import Ctx, ErrorMode, OttlBlock, OttlEnv, run_block
from mojo_otel.sdk.metrics import (
    Metric,
    MetricKind,
    NumberDataPoint,
    SummaryDataPoint,
    Temporality,
)
from mojo_otel.sdk.trace import Span, SpanEvent
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord
from tests.pyref.harness import check


def run(stmts: List[String], var rec: LogRecord) raises -> LogRecord:
    var blk = OttlBlock(Ctx.LOG, ErrorMode.PROPAGATE)
    for s in stmts:
        blk.add_statement(s)
    var env = OttlEnv(Ctx.LOG)
    env.log = rec^
    _ = run_block(blk, env)
    return env.log.copy()


def r1(expr: String) raises -> String:
    """Value of `expr` as JSON, via set(log.attributes["r"], expr)."""
    var l = List[String]()
    l.append('set(log.attributes["r"], ' + expr + ")")
    try:
        var o = run(l, LogRecord("x"))
        for i in range(len(o.attributes)):
            if o.attributes[i].key == "r":
                return any_to_json(o.attributes[i].value)
    except:
        return "<error>"
    return "<none>"


def parse_fails(ctx: Int, stmt: String) -> Bool:
    var blk = OttlBlock(ctx, ErrorMode.PROPAGATE)
    try:
        blk.add_statement(stmt)
    except:
        return True
    return False


def main() raises:
    # ---- COL-1300 hashes and base64 (standard test vectors) ----
    check(
        r1('SHA1("abc")') == '"a9993e364706816aba3e25717850c26c9cd0d89d"',
        "COL-1300 SHA1",
    )
    check(r1('MD5("abc")') == '"900150983cd24fb0d6963f7d28e17f72"', "COL-1300 MD5")
    check(
        r1('MD5("")') == '"d41d8cd98f00b204e9800998ecf8427e"',
        "COL-1300 MD5 of empty input",
    )
    check(
        r1('SHA256("abc")')
        == '"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"',
        "COL-1300 SHA256",
    )
    check(
        r1('FNV("")') == "-3750763034362895579",
        "COL-1300 FNV-1a 64 of empty input is the offset basis",
    )
    check(
        r1('Base64Encode("test string")') == '"dGVzdCBzdHJpbmc="',
        "COL-1300 Base64Encode",
    )
    check(r1('Base64Encode("a", "base64-raw")') == '"YQ"', "COL-1300 Base64Encode raw")
    check(
        r1('Base64Encode("hi?>", "base64-url")') == '"aGk_Pg=="',
        "COL-1300 Base64Encode url",
    )
    check(
        r1('Decode("aGVsbG8gd29ybGQ=", "base64")') == '"hello world"',
        "COL-1300 Decode base64",
    )
    print("COL-1300 ok")
    # ---- COL-1301 durations and time parts ----
    check(r1('Duration("1h30m")') == "5400000000000", "COL-1301 Duration")
    check(
        r1('Duration("-1.5s")') == "-1500000000", "COL-1301 Duration fraction and sign"
    )
    check(r1('Hours(Duration("90m"))') == "1.5", "COL-1301 Hours")
    check(r1('Milliseconds(Duration("2s"))') == "2000", "COL-1301 Milliseconds")
    # 1700000000123456789 ns = 2023-11-14T22:13:20.123456789Z, a Tuesday
    var t = "1700000000123456789"
    check(
        r1("Year(" + t + ")") == "2023"
        and r1("Month(" + t + ")") == "11"
        and r1("Day(" + t + ")") == "14",
        "COL-1301 Year/Month/Day",
    )
    check(
        r1("Hour(" + t + ")") == "22"
        and r1("Minute(" + t + ")") == "13"
        and r1("Second(" + t + ")") == "20",
        "COL-1301 Hour/Minute/Second",
    )
    check(
        r1("Nanosecond(" + t + ")") == "123456789" and r1("Weekday(" + t + ")") == "2",
        "COL-1301 Nanosecond/Weekday",
    )
    check(
        r1("UnixMilli(" + t + ")") == "1700000000123"
        and r1("Unix(" + t + ")") == "1700000000",
        "COL-1301 Unix, UnixMilli",
    )
    check(
        r1("Year(-1)") == "1969" and r1("Day(-1)") == "31",
        "COL-1301 times before the epoch",
    )
    print("COL-1301 ok")
    # ---- COL-1302 strings, lists, maps ----
    check(
        r1('ToSnakeCase("myMetricName")') == '"my_metric_name"'
        and r1('ToSnakeCase("HTTPServerError")') == '"http_server_error"',
        "COL-1302 ToSnakeCase",
    )
    check(
        r1('ToCamelCase("my_metric-name")') == '"MyMetricName"', "COL-1302 ToCamelCase"
    )
    check(
        r1('ConvertCase("my_metric", "camel")') == '"MyMetric"',
        "COL-1302 ConvertCase camel",
    )
    check(
        r1('Format("%04d-%02d|%5s|%-5s|%.2f", [7, 3, "a", "b", 2.5])')
        == '"0007-03|    a|b    |2.50"',
        "COL-1302 Format flags and width",
    )
    check(
        r1('Format("%d", ["x"])') == '"%!d(string=x)"'
        and r1('Format("%s")') == "<error>",
        "COL-1302 Format bad verbs follow Go",
    )
    check(
        r1('Format("%99999999999999d", [1])') == '"%!(BADWIDTH)%!(EXTRA int64=1)"'
        and r1('Format("%.2000000f", [1.5])') == '"%!(BADPREC)%!(EXTRA float64=1.5)"'
        and r1('Format("%1000000d", [1])') != "<error>",
        "SEC-103 Format width/precision above 1e6 is refused like Go",
    )
    check(
        r1('Sort(["b", "c", "a"], "desc")') == '["c","b","a"]'
        and r1("Sort([3, 1.5, 2])") == "[1.5,2,3]",
        "COL-1302 Sort",
    )
    check(
        r1('Index("hello world", "world")') == "6"
        and r1('Index(["a", "b"], "b")') == "1"
        and r1('Index(["a"], "z")') == "-1",
        "COL-1302 Index",
    )
    check(
        r1('Keys({"k1": 1, "k2": 2})') == '["k1","k2"]'
        and r1('Values({"k1": "v"})') == '["v"]',
        "COL-1302 Keys/Values",
    )
    check(r1('Coalesce([nil, nil, "x", "y"])') == '"x"', "COL-1302 Coalesce")
    check(
        r1('HasPrefix("ingest_service", "ingest_")') == "true"
        and r1('HasSuffix("ingest_service", "_nope")') == "false",
        "COL-1302 HasPrefix/HasSuffix",
    )
    check(r1("ContainsValue([1, 2, 3], 3)") == "true", "COL-1302 ContainsValue")
    check(
        r1('IsEmpty("")') == "true"
        and r1("IsEmpty([1])") == "false"
        and r1("IsEmpty(nil)") == "true",
        "COL-1302 IsEmpty",
    )
    check(
        r1('ParseInt("0xAA", 0)') == "170"
        and r1('ParseInt("-20", 8)') == "-16"
        and r1('ParseInt("0b1111_0000", 0)') == "240",
        "COL-1302 ParseInt",
    )
    check(r1('Bool("T")') == "true" and r1("Bool(0)") == "false", "COL-1302 Bool")
    check(
        r1('ParseKeyValue("k1=v1 k2=\\"two words\\" k3=v3")')
        == '{"k1":"v1","k2":"two words","k3":"v3"}',
        "COL-1302 ParseKeyValue quotes",
    )
    check(
        r1('ParseKeyValue("k1!v1_k2!v2", "!", "_")') == '{"k1":"v1","k2":"v2"}',
        "COL-1302 ParseKeyValue delimiters",
    )
    check(
        r1('ToKeyValueString({"b": "2", "a": "x y"}, "=", " ", true)')
        == '"a=\\"x y\\" b=2"',
        "COL-1302 ToKeyValueString",
    )
    check(
        r1('IsMatch({"x": 1}, "x")') == "true",
        "COL-1302 IsMatch matches the JSON text of a map",
    )
    print("COL-1302 ok")
    # ---- COL-1303 math, literals ----
    check(
        r1("7 - 2 * 3") == "1"
        and r1("(1 + 2) * 3") == "9"
        and r1("10 / 4") == "2"
        and r1("10.0 / 4") == "2.5",
        "COL-1303 math",
    )
    check(
        r1("-7 / 2") == "-3" and r1("-(3)") == "-3" and r1("1.5 + 1") == "2.5",
        "COL-1303 truncating division, unary minus, mixed operands",
    )
    check(
        r1('{"a": 1, "b": [true, nil]}') == '{"a":1,"b":[true,null]}',
        "COL-1303 map literal",
    )
    check(r1("0x0102ff") == '"AQL/"', "COL-1303 bytes literal (JSON shows base64)")
    check(
        parse_fails(Ctx.LOG, 'set(log.attributes["r"], 1 / 0 + "x")')
        and parse_fails(Ctx.LOG, 'set(log.attributes["r"], "a" + "b")'),
        "COL-1303 math operands must be numbers",
    )
    check(
        parse_fails(Ctx.LOG, 'set(log.attributes["x"], 1) where log.attributes["b"]'),
        "COL-1303 a bare path is not a condition",
    )
    check(
        parse_fails(Ctx.LOG, "limit(log.attributes, -1, [])")
        and parse_fails(Ctx.LOG, 'flatten(log.attributes, "p", 0)'),
        "COL-1303 literal range checks at parse time",
    )
    check(
        parse_fails(Ctx.LOG, 'append(log.attributes["t"])')
        and parse_fails(
            Ctx.LOG, 'replace_all_patterns(log.attributes, "bogus", "a", "b")'
        ),
        "COL-1303 append/replace_all_patterns argument checks",
    )
    print("COL-1303 ok")
    # ---- COL-1304 editors: append, clear, delete_index, keep_matching_keys, stringify_all ----
    var rec = LogRecord("x")
    rec.attributes.append(KeyValue("tags", AnyValue.array()))
    var l = List[String]()
    l.append('append(log.attributes["tags"], "a")')
    l.append('append(log.attributes["tags"], values = ["b", "c"])')
    l.append('delete_index(log.attributes["tags"], 1)')
    var o = run(l, rec.copy())
    check(
        any_to_json(o.attributes[0].value) == '["a","c"]',
        "COL-1304 append, values=, delete_index: " + any_to_json(o.attributes[0].value),
    )
    l = List[String]()
    l.append('keep_matching_keys(log.attributes, "^ta")')
    l.append("stringify_all(log.attributes)")
    o = run(l, rec.copy())
    check(
        len(o.attributes) == 1 and o.attributes[0].value.kind == AnyValue.STR,
        "COL-1304 keep_matching_keys, stringify_all",
    )
    l = List[String]()
    l.append("clear(log.attributes)")
    o = run(l, rec.copy())
    check(len(o.attributes) == 0, "COL-1304 clear on a map")
    print("COL-1304 ok")
    # ---- COL-1305 contexts: resource, scope, spanevent ----
    var rb = OttlBlock(Ctx.RESOURCE, ErrorMode.PROPAGATE)
    rb.add_statement('set(resource.attributes["k"], "v")')
    rb.add_statement('set(attributes["legacy"], "w")')
    var renv = OttlEnv(Ctx.RESOURCE)
    _ = run_block(rb, renv)
    check(
        len(renv.resource.attributes) == 2,
        "COL-1305 resource context (also unprefixed attributes)",
    )
    var sb = OttlBlock(Ctx.SCOPE, ErrorMode.PROPAGATE)
    sb.add_statement('set(scope.name, Concat([scope.name, "!"], ""))')
    sb.add_statement(
        'set(scope.attributes["r"], resource.attributes["missing"]) where false'
    )
    var senv = OttlEnv(Ctx.SCOPE)
    senv.scope.name = "lib"
    _ = run_block(sb, senv)
    check(senv.scope.name == "lib!", "COL-1305 scope context")
    var eb = OttlBlock(Ctx.SPANEVENT, ErrorMode.PROPAGATE)
    eb.add_statement(
        'set(spanevent.name, Concat([span.name, ":", spanevent.name], ""))'
    )
    eb.add_statement('set(spanevent.attributes["i"], spanevent.event_index)')
    var eenv = OttlEnv(Ctx.SPANEVENT)
    eenv.span = Span("op", List[UInt8](), List[UInt8]())
    eenv.ev = SpanEvent("ev")
    eenv.ev_idx = 3
    _ = run_block(eb, eenv)
    check(
        eenv.ev.name == "op:ev" and any_to_json(eenv.ev.attributes[0].value) == "3",
        "COL-1305 spanevent context reads span.* and event_index",
    )
    check(
        parse_fails(Ctx.RESOURCE, 'set(log.attributes["x"], 1)')
        and parse_fails(Ctx.SPANEVENT, "set(spanevent.bogus, 1)"),
        "COL-1305 paths are validated per context",
    )
    check(
        parse_fails(Ctx.LOG, 'set(log.attributes["x"], SPAN_KIND_SERVER)')
        and not parse_fails(Ctx.SPAN, "set(span.kind, SPAN_KIND_SERVER)"),
        "COL-1305 enums are per context",
    )
    print("COL-1305 ok")
    # ---- COL-1306 metric editors ----
    var m = Metric("g", MetricKind.GAUGE)
    m.number_points.append(NumberDataPoint(1.5, UInt64(10)))
    var mb = OttlBlock(Ctx.METRIC, ErrorMode.PROPAGATE)
    mb.add_statement('convert_gauge_to_sum("delta", true)')
    var menv = OttlEnv(Ctx.METRIC)
    menv.metric = m.copy()
    _ = run_block(mb, menv)
    check(
        menv.metric.kind == MetricKind.SUM
        and menv.metric.temporality == Temporality.DELTA
        and menv.metric.is_monotonic,
        "COL-1306 convert_gauge_to_sum",
    )
    mb = OttlBlock(Ctx.METRIC, ErrorMode.PROPAGATE)
    mb.add_statement('scale_metric(10.0, "By")')
    mb.add_statement('copy_metric(name="g2") where metric.name == "g"')
    menv = OttlEnv(Ctx.METRIC)
    menv.metric = m.copy()
    _ = run_block(mb, menv)
    check(
        menv.metric.number_points[0].double_value == 15.0
        and menv.metric.unit == "By"
        and len(menv.extra_metrics) == 1
        and menv.extra_metrics[0].name == "g2",
        "COL-1306 scale_metric, copy_metric",
    )
    var sm = Metric("s", MetricKind.SUMMARY)
    var sp = SummaryDataPoint(UInt64(5))
    sp.count = 4
    sp.sum = 9.5
    sm.summary_points.append(sp^)
    mb = OttlBlock(Ctx.METRIC, ErrorMode.PROPAGATE)
    mb.add_statement("extract_count_metric(true)")
    mb.add_statement('extract_sum_metric(false, "_total")')
    menv = OttlEnv(Ctx.METRIC)
    menv.metric = sm^
    _ = run_block(mb, menv)
    check(
        len(menv.extra_metrics) == 2
        and menv.extra_metrics[0].name == "s_count"
        and menv.extra_metrics[0].number_points[0].int_value == 4
        and menv.extra_metrics[1].name == "s_total",
        "COL-1306 extract_count_metric, extract_sum_metric",
    )
    check(
        parse_fails(Ctx.LOG, "convert_sum_to_gauge()")
        and parse_fails(Ctx.METRIC, 'convert_gauge_to_sum("bogus", true)'),
        "COL-1306 metric editors: metric context only, literal temporality checked",
    )
    print("COL-1306 ok")
