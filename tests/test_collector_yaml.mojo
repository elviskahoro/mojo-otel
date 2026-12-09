"""COL-010..COL-019: YAML subset parser, env expansion, durations.
COL-020..COL-029: config validation."""

from mojo_otel.collector.config import parse_config
from mojo_otel.collector.util import find_at, setenv
from mojo_otel.collector.yaml import Node, expand_env, parse_duration_ms, parse_yaml
from tests.pyref.harness import check


def fails(text: String, needle: String) raises -> Bool:
    try:
        _ = parse_yaml(text)
    except e:
        return find_at(String(e), needle) >= 0
    return False


def main() raises:
    # an escaped quote inside a double-quoted scalar must not end the quote (a following ` #` is not a comment)
    var esc = parse_yaml('k: "say \\"hi\\"  #tag"  # real comment\n')
    check(
        esc.get("k").text == 'say "hi"  #tag',
        "COL-022 escaped quote before ` #`: " + esc.get("k").text,
    )
    var n = parse_yaml(
        """
# comment
a: 1
b:
  - x
  - y: 2
    z: "q\\n#x"  # trailing
  - [1, 'it''s', {k: v}, ~]
c:
- p
- set(a["b"], c) where
    d == 1
e: |
  l1
  l2
f: >-
  fold
  ed
g: :13133
"quoted key": v
empty:
"""
    )
    check(n.int_("a") == 1, "COL-010 int")
    check(n.get("b").size() == 3, "COL-010 seq")
    check(n.get("b").at(1).str_("z") == "q\n#x", "COL-011 escapes and # in quotes")
    check(
        n.get("b").at(2).at(1).text == "it's" and n.get("b").at(2).at(1).quoted,
        "COL-011 single quotes",
    )
    check(n.get("b").at(2).at(2).str_("k") == "v", "COL-012 flow map")
    check(n.get("b").at(2).at(3).is_null(), "COL-012 null")
    check(
        n.get("c").at(1).text == 'set(a["b"], c) where d == 1',
        "COL-013 folded plain scalar",
    )
    check(
        n.str_("e") == "l1\nl2\n" and n.str_("f") == "fold ed", "COL-014 block scalars"
    )
    check(n.str_("g") == ":13133" and n.str_("quoted key") == "v", "COL-010 scalars")
    check(n.get("empty").is_null() and n.int_("missing", 7) == 7, "COL-010 defaults")
    print("COL-010 ok")

    check(fails("a: 1\na: 2\n", "duplicate key"), "COL-015 dup key")
    check(fails("a:\n\t- x\n", "tab"), "COL-015 tab")
    check(fails("a: &x 1\n", "anchors"), "COL-015 anchor")
    check(fails("a: [1, 2\n", "unterminated"), "COL-015 unterminated flow")
    check(fails('a: "abc\n', "unterminated"), "COL-015 unterminated quote")
    check(fails("a: 1\n---\nb: 2\n", "multiple documents"), "COL-015 multidoc")
    check(fails("a:\n  b: 1\n c: 2\n", "line 3"), "COL-015 bad indent has line number")
    check(fails("- a\nb: 1\n", "line 2"), "COL-015 mixed")
    var t = parse_yaml("a: x\n").copy()
    var raised = False
    try:
        _ = t.int_("a")
    except e:
        raised = find_at(String(e), "expects an integer") >= 0
    check(raised, "COL-015 typed access error")
    print("COL-015 ok")

    setenv("COL_T_A", "alpha")
    setenv("COL_T_N", "42")
    check(
        expand_env("x-${env:COL_T_A}-${COL_T_A}-$${COL_T_A}")
        == "x-alpha-alpha-${COL_T_A}",
        "COL-016 expand",
    )
    check(
        expand_env("${env:COL_T_UNSET:-5s}|${COL_T_UNSET:-a:b}|${COL_T_UNSET}")
        == "5s|a:b|",
        "COL-016 defaults",
    )
    var e2 = parse_yaml(
        'x: ${env:COL_T_N}\ny: ${env:COL_T_UNSET:-10000}\nz: "${COL_T_A}"\n'
    )
    check(
        e2.int_("x") == 42 and e2.int_("y") == 10000 and e2.str_("z") == "alpha",
        "COL-016 in yaml",
    )
    check(fails("a: ${oops\n", "unterminated"), "COL-016 unterminated")
    check(
        parse_duration_ms("200ms", "d") == 200 and parse_duration_ms("5s", "d") == 5000,
        "COL-017 dur",
    )
    check(
        parse_duration_ms("1m30s", "d") == 90000
        and parse_duration_ms("0", "d") == 0
        and parse_duration_ms("1.5s", "d") == 1500,
        "COL-017 dur2",
    )
    raised = False
    try:
        _ = parse_duration_ms("5", "timeout")
    except:
        raised = True
    check(raised, "COL-017 bare number is an error")
    print("COL-016 ok")

    var good = """
receivers:
  otlp:
    protocols:
      grpc:
  otlp/2:
  testdata:
processors:
  batch:
  memory_limiter:
    limit_mib: 100
exporters:
  debug:
  file/x:
    path: /tmp/x
extensions:
  health_check:
    endpoint: :13133
service:
  telemetry:
    logs:
      level: info
  extensions: [health_check]
  pipelines:
    logs:
      receivers: [otlp]
      processors: [memory_limiter, batch]
      exporters: [debug]
    logs/out-default:
      receivers: [otlp, testdata]
      exporters: [debug, file/x]
    traces:
      receivers: [testdata]
      exporters: [debug]
"""
    var c = parse_config(good)
    check(len(c.errors) == 0, "COL-020 valid config: " + c.error_text())
    check(
        len(c.pipelines) == 3
        and c.pipelines[1].id == "logs/out-default"
        and len(c.pipelines[1].receivers) == 2,
        "COL-020 pipelines",
    )
    check(
        c.exporters[1].type_name == "file" and c.exporters[1].name == "x",
        "COL-021 component ids",
    )
    check(
        len(c.warnings) == 1 and find_at(c.warnings[0], "otlp/2") >= 0,
        "COL-024 unused warning",
    )

    var cases = List[List[String]]()
    def_case(
        cases,
        (
            "receivers:\n  bogus:\nservice:\n  pipelines:\n    logs:\n      receivers:"
            " [bogus]\n      exporters: [x]\n"
        ),
        "unknown receiver type 'bogus'",
    )
    def_case(
        cases,
        (
            "receivers:\n  testdata:\nexporters:\n  debug:\nservice:\n  pipelines:\n   "
            " logs:\n      receivers: [nope]\n      exporters: [debug]\n"
        ),
        "receiver 'nope' is not defined",
    )
    def_case(
        cases,
        (
            "receivers:\n  testdata:\nexporters:\n  debug:\nservice:\n  pipelines:\n   "
            " logs:\n      receivers: [testdata]\n      exporters: [debug]\n     "
            " processors: [batch]\n"
        ),
        "processor 'batch' is not defined",
    )
    def_case(
        cases,
        (
            "receivers:\n  testdata:\nexporters:\n  debug:\nservice:\n  pipelines:\n   "
            " foo:\n      receivers: [testdata]\n      exporters: [debug]\n"
        ),
        "unknown pipeline signal 'foo'",
    )
    def_case(
        cases,
        "receivers: 5\nservice:\n  pipelines:\n    logs: {}\n",
        "'receivers' must be a map",
    )
    def_case(
        cases,
        "receivers:\n  testdata: 3\nservice:\n  pipelines:\n    logs: {}\n",
        "settings of receiver 'testdata' must be a map",
    )
    def_case(
        cases,
        (
            "receivers:\n  testdata:\nexporters:\n  debug:\nservice:\n  pipelines:\n   "
            " logs:\n      receivers: testdata\n      exporters: [debug]\n"
        ),
        "must be a list",
    )
    def_case(
        cases,
        (
            "receivers:\n  testdata:\nexporters:\n  debug:\nservice:\n  pipelines:\n   "
            " logs:\n      receivers: [testdata, testdata]\n      exporters: [debug]\n"
        ),
        "listed twice",
    )
    def_case(
        cases,
        (
            "receivers:\n  testdata:\nservice:\n  pipelines:\n    logs:\n     "
            " receivers: [testdata]\n"
        ),
        "must list at least one exporter",
    )
    def_case(
        cases, "foo: 1\nservice:\n  pipelines: {}\n", "unknown top-level key 'foo'"
    )
    def_case(
        cases,
        "receivers:\n  testdata/:\nservice:\n  pipelines:\n    logs: {}\n",
        "bad receiver id",
    )
    def_case(
        cases,
        "service:\n  pipelines:\n    logs: {}\n  bad: 1\n",
        "unknown key 'service.bad'",
    )
    def_case(cases, "receivers:\n  testdata:\n", "missing 'service'")
    for i in range(len(cases)):
        var cc = parse_config(cases[i][0])
        check(
            find_at(cc.error_text(), cases[i][1]) >= 0,
            "COL-022 expected '" + cases[i][1] + "' in: " + cc.error_text(),
        )
    print("COL-022 ok")


def def_case(mut cases: List[List[String]], text: String, needle: String):
    var l = List[String]()
    l.append(text)
    l.append(needle)
    cases.append(l^)
