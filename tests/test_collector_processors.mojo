"""COL-040..COL-079: processors and the OTTL subset."""

from mojo_otel.collector.batch import Batch
from mojo_otel.collector.config import parse_config
from mojo_otel.collector.ottl import Ctx, ErrorMode, OttlBlock, OttlEnv, run_block
from mojo_otel.collector.processors import (
    BatchProcessor,
    MemoryLimiter,
    build_processor,
    proc_deadline,
    proc_drain,
    proc_process,
    proc_tick,
    ProcessorVariant,
)
from mojo_otel.collector.sha256 import sha256_hex
from mojo_otel.collector.util import find_at
from mojo_otel.sdk.metrics import Metric, MetricGroup, MetricKind, NumberDataPoint
from mojo_otel.sdk.trace import Span, SpanGroup
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from tests.pyref.harness import check


def mk(settings: String, ptype: String) raises -> ProcessorVariant:
    var cfg = parse_config(
        "receivers:\n  testdata:\nexporters:\n  nop:\nprocessors:\n  "
        + ptype
        + ":\n"
        + settings
        + "service:\n  pipelines:\n    logs:\n      receivers: [testdata]\n     "
        " processors: ["
        + ptype
        + "]\n      exporters: [nop]\n"
    )
    check(len(cfg.errors) == 0, "config: " + cfg.error_text())
    return build_processor(cfg.processors[0])


def logs(bodies: List[String]) -> Batch:
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("svc")))
    var g = LogGroup(res, Scope("s", "1"))
    for b in bodies:
        g.records.append(LogRecord(b))
    var out = Batch()
    out.logs.append(g^)
    return out^


def one(mut p: ProcessorVariant, var b: Batch) raises -> Batch:
    var out = List[Batch]()
    proc_process(p, b^, 0, out)
    if len(out) == 0:
        return Batch()
    return out[0].copy()


def attr(l: List[KeyValue], k: String) -> String:
    for i in range(len(l)):
        if l[i].key == k:
            return l[i].value.s if l[i].value.kind == AnyValue.STR else String(
                l[i].value.i
            )
    return "<none>"


def ottl_log(stmt: String, var rec: LogRecord) raises -> LogRecord:
    var blk = OttlBlock(Ctx.LOG, ErrorMode.PROPAGATE)
    blk.add_statement(stmt)
    var env = OttlEnv(Ctx.LOG)
    env.log = rec^
    _ = run_block(blk, env)
    return env.log.copy()


def main() raises:
    # ---- COL-070..COL-075 OTTL subset ----
    var r = LogRecord("hello world 42")
    r.attributes.append(KeyValue("k", AnyValue("v")))
    r.attributes.append(KeyValue("n", AnyValue(5)))
    var o = ottl_log(
        'set(log.attributes["x"], "y") where log.attributes["k"] == "v"', r.copy()
    )
    check(attr(o.attributes, "x") == "y", "COL-070 set where ==")
    o = ottl_log(
        'set(log.attributes["x"], "y") where log.attributes["k"] != "v"', r.copy()
    )
    check(attr(o.attributes, "x") == "<none>", "COL-070 where !=")
    o = ottl_log(
        (
            "set(log.severity_number, SEVERITY_NUMBER_ERROR) where not IsMap(log.body)"
            ' and (log.attributes["n"] > 3 or false)'
        ),
        r.copy(),
    )
    check(o.severity_number == 17, "COL-071 and/or/not, IsMap, enum")
    o = ottl_log('set(log.severity_text, "long") where Len(log.body) == 14', r.copy())
    check(o.severity_text == "long", "COL-071 Len")
    o = ottl_log(
        (
            'set(log.attributes["m"], "yes") where IsMatch(log.body,'
            ' "^hello\\\\s+(?i)WORLD \\\\d+$")'
        ),
        r.copy(),
    )
    check(attr(o.attributes, "m") == "yes", "COL-072 IsMatch")
    o = ottl_log(
        'set(log.cache, ExtractPatterns(log.body, "(?P<w>[a-z]+) (?P<n>\\\\d+)"))',
        r.copy(),
    )
    o = ottl_log(
        'set(log.attributes["w"], ConvertCase(Substring(log.body, 0, 5), "upper"))',
        r.copy(),
    )
    check(attr(o.attributes, "w") == "HELLO", "COL-073 ConvertCase/Substring")
    o = ottl_log('delete_key(log.attributes, "k")', r.copy())
    check(
        attr(o.attributes, "k") == "<none>" and attr(o.attributes, "n") == "5",
        "COL-074 delete_key",
    )
    o = ottl_log(
        'set(log.attributes["z"], nil) where log.attributes["missing"] == nil', r.copy()
    )
    check(
        len(o.attributes) == 3
        and o.attributes[2].key == "z"
        and o.attributes[2].value.kind == AnyValue.EMPTY,
        (
            "COL-074 nil compare / set(attr, nil) stores the empty value (as the real"
            " OTTL)"
        ),
    )
    o = ottl_log(
        'set(log.attributes["c"], Concat(["a", "b", String(7)], "-"))', r.copy()
    )
    check(attr(o.attributes, "c") == "a-b-7", "COL-073 Concat")
    o = ottl_log('set(log.body, "new")', r.copy())
    check(o.body == "new", "COL-070 body")
    # parse errors are descriptive
    var blk = OttlBlock(Ctx.LOG, ErrorMode.PROPAGATE)
    var bad = List[String]()
    bad.append('set(log.attributes["a"], )')
    bad.append("explode(log.body)")
    bad.append("set(log.body, Nope(1))")
    bad.append('set(span.name, "x")')
    bad.append('set(log.attributes["a"], "x") where')
    bad.append("set(log.bogus, 1)")
    bad.append('set(log.body, "unterminated)')
    for s in bad:
        var raised = False
        try:
            blk.add_statement(s)
        except:
            raised = True
        check(raised, "COL-075 expected parse error: " + s)
    # error modes
    var pe = OttlBlock(Ctx.LOG, ErrorMode.PROPAGATE)
    pe.add_statement('set(log.severity_number, "x")')
    var env = OttlEnv(Ctx.LOG)
    var raised = False
    try:
        _ = run_block(pe, env)
    except:
        raised = True
    check(raised, "COL-076 propagate")
    var ig = OttlBlock(Ctx.LOG, ErrorMode.IGNORE)
    ig.add_statement('set(log.severity_number, "x")')
    ig.add_statement('set(log.severity_text, "after")')
    _ = run_block(ig, env)
    check(
        env.log.severity_text == "after" and ig.errors_ignored == 1,
        "COL-076 ignore continues",
    )
    print("COL-070 ok")

    # ---- transform via config (ClickStack-style blocks) ----
    var t = mk(
        """    log_statements:
      - context: log
        error_mode: ignore
        conditions:
          - severity_number == 0 and severity_text == ""
        statements:
          - set(log.cache, ExtractPatterns(log.body, "(?i)(?P<0>\\\\b(alert|crit|emerg|fatal|error|err|warn|notice|debug|dbug|trace))"))
          - set(log.severity_number, SEVERITY_NUMBER_ERROR) where
            IsMatch(log.cache["0"], "(?i)(error|err)")
          - set(log.severity_text, "error") where log.severity_number ==
            SEVERITY_NUMBER_ERROR
          - set(log.severity_text, "info") where log.severity_number == 0
      - context: log
        statements:
          - set(log.severity_text, ConvertCase(log.severity_text, "lower"))
""",
        "transform",
    )
    var tin = logs(["Something ERROR happened", "all fine"])
    tin.logs[0].records[0].severity_number = 0
    tin.logs[0].records[1].severity_number = 0
    var tb = one(t, tin^)
    check(
        tb.logs[0].records[0].severity_text == "error"
        and tb.logs[0].records[0].severity_number == 17,
        "COL-077 inferred error",
    )
    check(tb.logs[0].records[1].severity_text == "info", "COL-077 fallthrough")
    var tsp = mk(
        """    trace_statements:
      - context: span
        statements:
          - set(span.attributes["session.id"], resource.attributes["rum.sessionId"]) where span.attributes["session.id"] == nil and IsString(resource.attributes["rum.sessionId"])
          - set(span.name, Concat([span.name, "!"], ""))
    metric_statements:
      - context: datapoint
        statements:
          - set(datapoint.attributes["dp"], "1") where datapoint.value_int > 5
      - context: metric
        statements:
          - set(metric.name, "renamed")
""",
        "transform",
    )
    var sb = Batch()
    var res = Resource()
    res.attributes.append(KeyValue("rum.sessionId", AnyValue("sess1")))
    var sg = SpanGroup(res, Scope())
    sg.spans.append(
        Span("op", List[UInt8](length=16, fill=1), List[UInt8](length=8, fill=2))
    )
    sb.spans.append(sg^)
    var mg = MetricGroup(res, Scope())
    var m = Metric("m1", MetricKind.GAUGE)
    m.number_points.append(NumberDataPoint(3))
    m.number_points.append(NumberDataPoint(9))
    mg.metrics.append(m^)
    sb.metrics.append(mg^)
    var ob = one(tsp, sb^)
    check(
        attr(ob.spans[0].spans[0].attributes, "session.id") == "sess1"
        and ob.spans[0].spans[0].name == "op!",
        "COL-078 span ctx + resource path",
    )
    check(
        ob.metrics[0].metrics[0].name == "renamed"
        and len(ob.metrics[0].metrics[0].number_points[0].attributes) == 0
        and attr(ob.metrics[0].metrics[0].number_points[1].attributes, "dp") == "1",
        "COL-078 metric/datapoint ctx",
    )
    print("COL-078 ok")

    # ---- resource / attributes ----
    var rp = mk(
        """    attributes:
      - key: env
        value: prod
        action: insert
      - key: service.name
        value: ignored
        action: insert
      - key: service.name
        action: hash
      - key: tier
        value: 3
        action: upsert
      - key: gone
        action: delete
""",
        "resource",
    )
    var rb = logs(["a"])
    rb.logs[0].resource.attributes.append(KeyValue("gone", AnyValue("x")))
    var ro = one(rp, rb^)
    var ra = ro.logs[0].resource.attributes.copy()
    check(
        attr(ra, "env") == "prod"
        and attr(ra, "tier") == "3"
        and attr(ra, "gone") == "<none>",
        "COL-050 resource actions",
    )
    check(attr(ra, "service.name") == sha256_hex("svc"), "COL-050 hash is sha256")
    check(
        sha256_hex("abc")
        == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        "COL-050 sha256 vector",
    )
    var ap = mk(
        """    actions:
      - key: a
        value: 1
        action: update
      - key: b
        from_attribute: src
        action: upsert
""",
        "attributes",
    )
    var ab = logs(["a"])
    ab.logs[0].records[0].attributes.append(KeyValue("a", AnyValue("old")))
    ab.logs[0].records[0].attributes.append(KeyValue("src", AnyValue("val")))
    var ao = one(ap, ab^)
    check(
        attr(ao.logs[0].records[0].attributes, "a") == "1"
        and attr(ao.logs[0].records[0].attributes, "b") == "val",
        "COL-051 attributes update/from_attribute",
    )
    var raised2 = False
    try:
        _ = mk(
            "    actions:\n      - key: a\n        action: frobnicate\n", "attributes"
        )
    except e:
        raised2 = find_at(String(e), "unknown action") >= 0
    check(raised2, "COL-051 bad action")
    print("COL-050 ok")

    # ---- filter ----
    var fp = mk(
        """    logs:
      exclude:
        match_type: regexp
        bodies: ["^drop"]
      include:
        severity_number:
          min: 9
""",
        "filter",
    )
    var fb = logs(["keep", "drop me", "low"])
    fb.logs[0].records[0].severity_number = 9
    fb.logs[0].records[1].severity_number = 17
    fb.logs[0].records[2].severity_number = 5
    var fo = one(fp, fb^)
    check(
        fo.log_count() == 1 and fo.logs[0].records[0].body == "keep",
        "COL-055 include/exclude",
    )
    var fo2 = mk(
        """    logs:
      log_record:
        - IsMatch(body, "^x")
        - severity_number == 1
""",
        "filter",
    )
    var fb2 = logs(["xa", "b", "c"])
    fb2.logs[0].records[2].severity_number = 1
    var fr = one(fo2, fb2^)
    check(
        fr.log_count() == 1 and fr.logs[0].records[0].body == "b",
        "COL-055 OTTL conditions drop",
    )
    var all_dropped = one(fo2, logs(["xa"]))
    check(all_dropped.is_empty(), "COL-055 empty batch not forwarded")
    print("COL-055 ok")

    # ---- batch ----
    var bp = mk(
        "    send_batch_size: 5\n    send_batch_max_size: 5\n    timeout: 100ms\n",
        "batch",
    )
    var outs = List[Batch]()
    proc_process(bp, logs(["1", "2", "3"]), 1000, outs)
    check(
        len(outs) == 0 and proc_deadline(bp) == 1100, "COL-040 buffers and arms timer"
    )
    proc_tick(bp, 1050, outs)
    check(len(outs) == 0, "COL-040 not yet")
    proc_process(bp, logs(["4", "5", "6"]), 1060, outs)
    check(
        len(outs) == 2 and outs[0].log_count() == 5 and outs[1].log_count() == 1,
        "COL-041 size trigger and max split",
    )
    outs = List[Batch]()
    proc_process(bp, logs(["7"]), 2000, outs)
    proc_tick(bp, 2100, outs)
    check(
        len(outs) == 1 and outs[0].log_count() == 1 and proc_deadline(bp) == -1,
        "COL-042 timeout flush",
    )
    proc_process(bp, logs(["8", "9"]), 3000, outs)
    proc_drain(bp, outs)
    check(len(outs) == 2 and outs[1].log_count() == 2, "COL-043 drain at shutdown")
    print("COL-040 ok")

    # ---- memory_limiter ----
    var ml = MemoryLimiter(100, 20, 1000)
    ml.forced_usage = 50 * 1048576
    var l1 = List[Batch]()
    ml.process(logs(["a"]), 0, l1)
    check(len(l1) == 1, "COL-045 under limit passes")
    ml.forced_usage = 85 * 1048576
    var refused = False
    try:
        ml.process(logs(["a"]), 1, l1)
    except e:
        refused = find_at(String(e), "data refused") >= 0
    check(refused and ml.refused_batches == 1, "COL-045 over soft limit refuses")
    var real = MemoryLimiter(100000, 1000, 10)
    var l2 = List[Batch]()
    real.process(logs(["a"]), 0, l2)
    check(len(l2) == 1, "COL-045 real RSS well below a 100GB limit")
    var tiny = MemoryLimiter(2, 1, 10)
    refused = False
    try:
        tiny.process(logs(["a"]), 0, l2)
    except:
        refused = True
    check(refused, "COL-046 real RSS above a 1MiB soft limit refuses")
    print("COL-045 ok")
