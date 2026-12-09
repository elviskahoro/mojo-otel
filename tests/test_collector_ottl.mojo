"""COL-200..COL-209: OTTL functions beyond the basic subset (ParseJSON,
merge_maps, flatten, string/map editors, named arguments, error modes), and
the ClickStack `transform` blocks run by the REAL collector and mojo-otelcol
on the same logs (file exporter output compared by tests/pyref/cs_diff.py)."""

from mojo_otel.collector.anyjson import any_as_string, any_to_json, parse_any_json
from mojo_otel.collector.ottl import Ctx, ErrorMode, OttlBlock, OttlEnv, run_block
from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord
from tests.pyref.colproc import collector_alive, collector_cmd, signal_collector
from tests.pyref.harness import check, sh, sleep_ms


def run(
    stmts: List[String], var rec: LogRecord, mode: Int = ErrorMode.PROPAGATE
) raises -> LogRecord:
    var blk = OttlBlock(Ctx.LOG, mode)
    for s in stmts:
        blk.add_statement(s)
    var env = OttlEnv(Ctx.LOG)
    env.log = rec^
    _ = run_block(blk, env)
    return env.log.copy()


def one(stmt: String, var rec: LogRecord) raises -> LogRecord:
    var l = List[String]()
    l.append(stmt)
    return run(l, rec^)


def attr(r: LogRecord, k: String) -> String:
    for i in range(len(r.attributes)):
        if r.attributes[i].key == k:
            return any_to_json(r.attributes[i].value)
    return "<none>"


def fails(stmt: String, var rec: LogRecord) -> Bool:
    try:
        _ = one(stmt, rec^)
    except:
        return True
    return False


def parse_fails(stmt: String) -> Bool:
    var blk = OttlBlock(Ctx.LOG, ErrorMode.PROPAGATE)
    try:
        blk.add_statement(stmt)
    except:
        return True
    return False


def real_vs_mojo(
    cfg: String, cases: String, rport: Int, mport: Int, tag: String
) raises:
    var rout = "/tmp/col_ottl_" + tag + "_real.jsonl"
    var mout = "/tmp/col_ottl_" + tag + "_mojo.jsonl"
    _ = sh("rm -f " + rout + " " + mout)
    var env = "CS_CASES=" + cases + " "
    check(
        sh(
            "CS_PORT="
            + String(rport)
            + " CS_OUT="
            + rout
            + " build/otelcol/otelcol-contrib --config "
            + cfg
            + " > /tmp/col_ottl_"
            + tag
            + "_real.log 2>&1 & echo $! > /tmp/col_ottl_"
            + tag
            + "_real.pid"
        )
        == 0,
        "start real",
    )
    var mcfg = cfg
    check(
        sh(
            "CS_PORT="
            + String(mport)
            + " CS_OUT="
            + mout
            + " "
            + collector_cmd(
                mcfg,
                "/tmp/col_ottl_" + tag + "_mojo.log",
                "/tmp/col_ottl_" + tag + "_mojo.pid",
            )
        )
        == 0,
        "start mojo",
    )
    var err = String("")
    var rc = 1
    try:
        for p in range(2):
            var port = rport if p == 0 else mport
            var up = False
            for _i in range(600):
                if (
                    sh(
                        "curl -s -o /dev/null --noproxy '*' -X POST -d '{}' -H"
                        " 'content-type: application/json' http://127.0.0.1:"
                        + String(port)
                        + "/v1/logs"
                    )
                    == 0
                ):
                    up = True
                    break
                sleep_ms(200)
            check(up, "collector on " + String(port) + " did not start")
        check(
            sh(
                env
                + "python3 -I tests/pyref/cs_diff.py send "
                + String(rport)
                + " "
                + rout
                + " /tmp/col_ottl_"
                + tag
                + "_r.json"
            )
            == 0,
            "send real",
        )
        check(
            sh(
                env
                + "python3 -I tests/pyref/cs_diff.py send "
                + String(mport)
                + " "
                + mout
                + " /tmp/col_ottl_"
                + tag
                + "_m.json"
            )
            == 0,
            "send mojo",
        )
        rc = sh(
            "python3 -I tests/pyref/cs_diff.py cmp /tmp/col_ottl_"
            + tag
            + "_r.json /tmp/col_ottl_"
            + tag
            + "_m.json"
        )
    except e:
        err = String(e)
    _ = sh("kill $(cat /tmp/col_ottl_" + tag + "_real.pid) 2>/dev/null")
    _ = signal_collector(mcfg, "/tmp/col_ottl_" + tag + "_mojo.pid", "TERM")
    check(err == "", err)
    check(
        rc == 0,
        "COL-2xx "
        + tag
        + ": real collector and mojo-otelcol outputs differ (see above)",
    )


def main() raises:
    var r = LogRecord(
        '{"level":"warn","a":{"b":[1,{"c":"x"}],"e":{}},"n":2.5,"z":null,"t":true}'
    )
    r.attributes.append(KeyValue("k", AnyValue("v")))
    # ---- COL-200 ParseJSON ----
    var o = one("set(log.cache, ParseJSON(log.body))", r.copy())
    o = one('set(log.attributes["p"], ParseJSON(log.body))', r.copy())
    check(
        attr(o, "p")
        == '{"a":{"b":[1,{"c":"x"}],"e":{}},"level":"warn","n":2.5,"t":true,"z":null}',
        "COL-200 ParseJSON object (numbers are doubles, null is empty): "
        + attr(o, "p"),
    )
    check(
        fails('set(log.attributes["p"], ParseJSON("{bad"))', r.copy()),
        "COL-200 ParseJSON error on invalid JSON",
    )
    check(
        fails('set(log.attributes["p"], ParseJSON("3"))', r.copy()),
        "COL-200 ParseJSON error on a scalar document",
    )
    o = one('set(log.attributes["p"], ParseJSON("[1,\\"a\\"]"))', r.copy())
    check(attr(o, "p") == '[1,"a"]', "COL-200 ParseJSON array")
    var j = parse_any_json(
        '{"s":"\\u00e9\\ud83d\\ude00\\n","d":1e2,"d2":-0.5,"x":{"x":1,"x":2}}'
    )
    check(
        any_as_string(j) == '{"d":100,"d2":-0.5,"s":"é\U0001F600\\n","x":{"x":2}}',
        "COL-200 escapes, surrogates, duplicate keys: " + any_as_string(j),
    )
    print("COL-200 ok")
    # ---- COL-201 merge_maps strategies ----
    var l = List[String]()
    l.append('set(log.cache, ParseJSON("{\\"k\\":\\"new\\",\\"n\\":1}"))')
    l.append('merge_maps(log.attributes, log.cache, "insert")')
    o = run(l, r.copy())
    check(
        attr(o, "k") == '"v"' and attr(o, "n") == "1",
        "COL-201 insert keeps existing keys, adds new",
    )
    l[1] = 'merge_maps(log.attributes, log.cache, "update")'
    o = run(l, r.copy())
    check(
        attr(o, "k") == '"new"' and attr(o, "n") == "<none>",
        "COL-201 update only existing keys",
    )
    l[1] = 'merge_maps(log.attributes, log.cache, "upsert")'
    o = run(l, r.copy())
    check(attr(o, "k") == '"new"' and attr(o, "n") == "1", "COL-201 upsert")
    check(
        parse_fails('merge_maps(log.attributes, log.cache, "bogus")'),
        "COL-201 bad strategy is a config error",
    )
    check(
        fails('merge_maps(log.attributes, log.body, "upsert")', r.copy()),
        "COL-201 non-map source is an error",
    )
    print("COL-201 ok")
    # ---- COL-202 flatten ----
    l = List[String]()
    l.append(
        'set(log.attributes["m"],'
        ' ParseJSON("{\\"a\\":{\\"b\\":[1,{\\"c\\":2}],\\"e\\":{}},\\"x\\":\\"y\\"}"))'
    )
    l.append("flatten(log.attributes)")
    o = run(l, r.copy())
    check(
        attr(o, "m.a.b.0") == "1"
        and attr(o, "m.a.b.1.c") == "2"
        and attr(o, "m.x") == '"y"'
        and attr(o, "m.a.e") == "<none>",
        "COL-202 flatten dots keys, indexes arrays, drops empty maps",
    )
    l[1] = 'flatten(log.attributes, "pre", depth=1)'
    o = run(l, r.copy())
    check(
        attr(o, "pre.m.a") == '{"b":[1,{"c":2}],"e":{}}'
        and attr(o, "pre.m.x") == '"y"'
        and attr(o, "pre.k") == '"v"',
        "COL-202 flatten prefix and depth (named)",
    )
    print("COL-202 ok")
    # ---- COL-203 string converters ----
    o = one(
        'set(log.attributes["a"], ToUpperCase("héllo")) where Len("héllo") == 6',
        LogRecord("x"),
    )
    check(
        attr(o, "a") == '"HÉLLO"',
        "COL-203 ToUpperCase is Unicode aware, Len counts bytes",
    )
    o = one('set(log.attributes["a"], Split("a,b,,c", ","))', LogRecord("x"))
    check(attr(o, "a") == '["a","b","","c"]', "COL-203 Split")
    o = one(
        (
            'set(log.attributes["a"], Concat([Trim("  x "), TrimPrefix("foobar",'
            ' "foo"), TrimSuffix("foobar", "bar"), 1, 2.5, true], "/"))'
        ),
        LogRecord("x"),
    )
    check(
        attr(o, "a") == '"x/bar/foo/1/2.5/true"',
        "COL-203 Trim/TrimPrefix/TrimSuffix/Concat: " + attr(o, "a"),
    )
    o = one('set(log.attributes["a"], Substring("héllo", 1, 3))', LogRecord("x"))
    check(attr(o, "a") == '"él"', "COL-203 Substring is byte based")
    check(
        fails('set(log.attributes["a"], Int("1.5"))', LogRecord("x")),
        "COL-203 Int of a non-integer string fails",
    )
    o = one('set(log.attributes["a"], Double("1e2"))', LogRecord("x"))
    check(attr(o, "a") == "100", "COL-203 Double")
    check(
        fails(
            (
                'set(log.attributes["a"], log.attributes["missing"]["x"]["y"]) where'
                ' log.body["a"] == nil'
            ),
            LogRecord("x"),
        ),
        "COL-203 indexing a string body is an error",
    )
    print("COL-203 ok")
    # ---- COL-204 map editors ----
    var big = LogRecord("x")
    big.attributes.append(KeyValue("tmp1", AnyValue("abcdef")))
    big.attributes.append(KeyValue("tmp2", AnyValue("v22")))
    big.attributes.append(KeyValue("keep", AnyValue("z")))
    o = one('delete_matching_keys(log.attributes, "^tmp")', big.copy())
    check(
        len(o.attributes) == 1 and o.attributes[0].key == "keep",
        "COL-204 delete_matching_keys",
    )
    o = one('keep_keys(log.attributes, ["keep", "tmp2"])', big.copy())
    check(len(o.attributes) == 2, "COL-204 keep_keys")
    o = one("truncate_all(log.attributes, 3)", big.copy())
    check(
        attr(o, "tmp1") == '"abc"' and attr(o, "keep") == '"z"', "COL-204 truncate_all"
    )
    o = one('limit(log.attributes, 2, ["keep"])', big.copy())
    check(
        len(o.attributes) == 2
        and attr(o, "keep") == '"z"'
        and attr(o, "tmp1") != "<none>"
        and attr(o, "tmp2") == "<none>",
        "COL-204 limit with priority_keys",
    )
    o = one(
        'replace_pattern(log.attributes["tmp1"], "(?P<a>b)(c)", "[$2${a}$$]")',
        big.copy(),
    )
    check(
        attr(o, "tmp1") == '"a[cb$]def"',
        "COL-204 replace_pattern groups: " + attr(o, "tmp1"),
    )
    o = one(
        'replace_all_patterns(log.attributes, "key", "^tmp(\\\\d)", "T$1")', big.copy()
    )
    check(
        attr(o, "T1") != "<none>" and attr(o, "keep") != "<none>",
        "COL-204 replace_all_patterns key",
    )
    o = one('replace_all_patterns(log.attributes, "value", "[a-c]", "_")', big.copy())
    check(attr(o, "tmp1") == '"___def"', "COL-204 replace_all_patterns value")
    o = one('replace_match(log.attributes["tmp1"], "ab*", "G")', big.copy())
    check(attr(o, "tmp1") == '"G"', "COL-204 replace_match glob")
    o = one('replace_all_matches(log.attributes, "v??", "G")', big.copy())
    check(
        attr(o, "tmp2") == '"G"' and attr(o, "tmp1") == '"abcdef"',
        "COL-204 replace_all_matches glob",
    )
    print("COL-204 ok")
    # ---- COL-205 error modes and nil semantics ----
    var bad = List[String]()
    bad.append('set(log.attributes["a"], ParseJSON("{bad"))')
    bad.append('set(log.attributes["b"], "after")')
    o = run(bad, LogRecord("x"), ErrorMode.SILENT)
    check(
        attr(o, "b") == '"after"' and attr(o, "a") == "<none>",
        "COL-205 silent continues",
    )
    o = run(bad, LogRecord("x"), ErrorMode.IGNORE)
    check(attr(o, "b") == '"after"', "COL-205 ignore continues")
    var raised = False
    try:
        _ = run(bad, LogRecord("x"), ErrorMode.PROPAGATE)
    except:
        raised = True
    check(raised, "COL-205 propagate raises")
    check(
        fails("set(log.severity_text, nil)", LogRecord("x")),
        "COL-205 set(field, nil) is an error",
    )
    check(
        parse_fails("flatten(log.attributes, nope=1)")
        and parse_fails("limit(log.attributes)")
        and parse_fails("Len(log.body, 1)"),
        "COL-205 argument checks",
    )
    print("COL-205 ok")
    # ---- COL-206/207: the ClickStack blocks and extra functions vs the real collector ----
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    real_vs_mojo("tests/pyref/cs_diff.yaml", "logs", 14610, 14611, "cs")
    print("COL-206 ok")
    real_vs_mojo("tests/pyref/ottl_funcs.yaml", "funcs", 14612, 14613, "funcs")
    print("COL-207 ok")
