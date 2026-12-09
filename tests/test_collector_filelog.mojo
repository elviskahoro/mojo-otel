"""COL-400..COL-439: the `filelog` receiver. Unit tests of the glob matcher
(COL-400/401), strptime / gotime timestamps and severity mapping (COL-420..423),
the operator chain (COL-424..429), and the receiver driven without a collector
process: tail, rotation, copy-truncate, multiline, encodings, offset file
(COL-410..419). The same scenarios against the REAL collector are compared by
tests/pyref/fl_diff.py (COL-440..449; run when MOJO_OTELCOL_BIN and
build/otelcol/otelcol-contrib exist)."""

from mojo_otel.collector.anyjson import any_to_json
from mojo_otel.collector.fileglob import expand_braces, expand_glob, glob_match
from mojo_otel.collector.filelog import FilelogReceiver, decode_text, parse_size
from mojo_otel.collector.receivers import Inbound
from mojo_otel.collector.stanza import (
    Entry,
    Operator,
    SeverityCfg,
    get_field,
    gotime_to_strptime,
    parse_field,
    parse_strptime,
    run_chain,
)
from mojo_otel.collector.yaml import parse_yaml
from mojo_otel.sdk.types import AnyValue, KeyValue
from tests.pyref.harness import check, sh, sleep_ms


def attr(e: Entry, k: String) -> String:
    for i in range(len(e.attrs)):
        if e.attrs[i].key == k:
            return any_to_json(e.attrs[i].value)
    return "<none>"


def chain(yaml: String) raises -> List[Operator]:
    var n = parse_yaml(yaml)
    var ops = List[Operator]()
    for i in range(n.size()):
        ops.append(Operator.from_node(n.at(i)))
    return ops^


def write(path: String, text: String, append: Bool = False) raises:
    with open(path, "a" if append else "w") as f:
        f.write(text)


struct Rx(Movable):
    var r: FilelogReceiver
    var now: Int
    var bodies: List[String]
    var names: List[String]

    def __init__(out self, cfg: String) raises:
        self.r = FilelogReceiver.from_config(parse_yaml(cfg))
        self.r.start()
        self.now = 1000
        self.bodies = List[String]()
        self.names = List[String]()

    def poll(mut self, ms: Int = 250) raises:
        """Advance the clock by `ms` and tick; deliver and collect records."""
        self.now += ms
        var inbox = List[Inbound]()
        self.r.tick(self.now, inbox)
        for i in range(len(inbox)):
            for g in range(len(inbox[i].batch.logs)):
                for k in range(len(inbox[i].batch.logs[g].records)):
                    ref rec = inbox[i].batch.logs[g].records[k]
                    self.bodies.append(
                        rec.body if not rec.has_body_value else any_to_json(
                            rec.body_value
                        )
                    )
                    var nm = String("")
                    for a in range(len(rec.attributes)):
                        if rec.attributes[a].key == "log.file.name":
                            nm = rec.attributes[a].value.s
                    self.names.append(nm)
            self.r.complete(inbox[i].token, True, "")

    def settle(mut self, n: Int = 8) raises:
        for _ in range(n):
            self.poll()

    def joined(self) -> String:
        var s = String("")
        for i in range(len(self.bodies)):
            if i > 0:
                s += "|"
            s += self.bodies[i]
        return s


def main() raises:
    # ---- COL-400 glob matcher ----
    check(glob_match("/a/*.log", "/a/x.log"), "COL-400 * in a segment")
    check(not glob_match("/a/*.log", "/a/b/x.log"), "COL-400 * does not cross /")
    check(glob_match("/a/**/x.log", "/a/b/c/x.log"), "COL-400 ** crosses directories")
    check(glob_match("/a/**/x.log", "/a/x.log"), "COL-400 ** matches zero directories")
    check(glob_match("/a/**", "/a/b/c.txt"), "COL-400 trailing **")
    check(not glob_match("/a/**", "/a"), "COL-400 trailing ** needs a segment")
    check(
        glob_match("/a/?.log", "/a/x.log") and not glob_match("/a/?.log", "/a/xy.log"),
        "COL-400 ?",
    )
    check(
        glob_match("/a/[a-c]x", "/a/bx") and not glob_match("/a/[!a-c]x", "/a/bx"),
        "COL-400 classes",
    )
    check(
        glob_match("/a/*.{log,txt}", "/a/f.txt")
        and not glob_match("/a/*.{log,txt}", "/a/f.csv"),
        "COL-400 braces",
    )
    check(glob_match("/a/*x*", "/a/.hidden_x_file"), "COL-400 * matches dotfiles")
    check(len(expand_braces("a{b,c{d,e}}f")) == 3, "COL-400 nested braces")
    print("COL-400 ok")
    var dir = String("/tmp/mojo_otel_fl_unit")
    _ = sh("rm -rf " + dir + " && mkdir -p " + dir + "/a/b " + dir + "/c")
    write(dir + "/a/x.log", "x\n")
    write(dir + "/a/b/y.log", "y\n")
    write(dir + "/c/z.log", "z\n")
    write(dir + "/t.txt", "t\n")
    check(len(expand_glob(dir + "/**/*.log")) == 3, "COL-401 ** expansion")
    check(len(expand_glob(dir + "/*/*.log")) == 2, "COL-401 */ expansion")
    check(
        len(expand_glob(dir + "/t.txt")) == 1
        and len(expand_glob(dir + "/nope.txt")) == 0,
        "COL-401 literal paths",
    )
    check(len(expand_glob(dir + "/**")) == 4, "COL-401 trailing ** lists files only")
    print("COL-401 ok")

    # ---- COL-420 timestamps ----
    var t = parse_strptime("%Y-%m-%d %H:%M:%S,%L", "2024-03-05 10:11:12,345")
    check(Int(t.value()) == 1709633472345000000, "COL-420 strptime with %L")
    t = parse_strptime("%d/%b/%Y:%H:%M:%S %z", "05/Mar/2024:10:11:13 +0100")
    check(
        Int(t.value()) == 1709629873000000000,
        "COL-420 %b and %z: " + String(Int(t.value())),
    )
    check(not parse_strptime("%Y-%m-%d", "2024-13-01"), "COL-420 invalid month fails")
    check(
        not parse_strptime("%Y-%m-%d", "2024-03-05 junk"), "COL-420 trailing text fails"
    )
    t = parse_strptime("%s", "1709633472")
    check(Int(t.value()) == 1709633472000000000, "COL-420 %s")
    t = parse_strptime("%I:%M %p", "12:30 AM")
    check(Int(t.value()) == 30 * 60 * 1000000000, "COL-420 %I %p midnight")
    var g = gotime_to_strptime("2006-01-02T15:04:05Z07:00")
    t = parse_strptime(g, "2024-03-05T10:11:12.5Z")
    check(
        Int(t.value()) == 1709633472500000000,
        "COL-421 gotime layout accepts fractional seconds: " + g,
    )
    t = parse_strptime(gotime_to_strptime("Jan _2 15:04:05.000"), "Mar  5 10:11:12.250")
    check(Int(t.value()) % 1000000000 == 250000000, "COL-421 gotime .000")
    print("COL-420 ok")

    # ---- COL-422 severity ----
    var sev = SeverityCfg.from_node(parse_yaml("parse_from: body"))
    var e = Entry("WARNING")
    sev.apply(e)
    check(
        e.sev_num == 13 and e.sev_text == "WARNING",
        "COL-422 default preset: warning -> 13",
    )
    e = Entry("Trace3")
    sev.apply(e)
    check(e.sev_num == 3, "COL-422 trace3 -> 3")
    e = Entry("17")
    sev.apply(e)
    check(e.sev_num == 17, "COL-422 numeric severities 1..24 map to themselves")
    e = Entry("notice")
    sev.apply(e)
    check(
        e.sev_num == 0 and e.sev_text == "notice",
        "COL-422 unknown names keep the text and number 0",
    )
    var sev2 = SeverityCfg.from_node(
        parse_yaml(
            "parse_from: body\nmapping:\n  error: [oops, 5xx]\n  warn: {min: 400, max:"
            " 404}\n  info: ok"
        )
    )
    e = Entry("503")
    sev2.apply(e)
    check(e.sev_num == 17, "COL-422 5xx pattern")
    e = Entry("402")
    sev2.apply(e)
    check(e.sev_num == 13, "COL-422 range")
    e = Entry("OOPS")
    sev2.apply(e)
    check(e.sev_num == 17, "COL-422 custom names are case-insensitive")
    e = Entry("error")
    sev2.apply(e)
    check(e.sev_num == 17, "COL-422 preset still applies under a custom mapping")
    print("COL-422 ok")

    # ---- COL-424 operators ----
    var ops = chain(
        """
- type: regex_parser
  regex: '^(?P<ip>\\S+) (?P<code>\\d+)( (?P<opt>x))?$'
  timestamp: {parse_from: attributes.code, layout_type: epoch, layout: s}
- type: add
  field: attributes.env
  value: prod
- type: add
  field: resource["service.name"]
  value: svc
- type: move
  from: attributes.ip
  to: attributes.addr.v4
- type: copy
  from: attributes.code
  to: body
- type: remove
  field: attributes.opt
"""
    )
    e = Entry("1.2.3.4 200")
    check(run_chain(ops, e), "COL-424 chain runs")
    check(
        attr(e, "code") == '"200"' and attr(e, "env") == '"prod"',
        "COL-424 regex_parser named groups and add: " + attr(e, "code"),
    )
    check(
        attr(e, "addr") == '{"v4":"1.2.3.4"}' and attr(e, "ip") == "<none>",
        "COL-424 move into a nested map",
    )
    check(attr(e, "opt") == "<none>", "COL-424 remove")
    check(
        e.body.s == "200" and e.has_ts and Int(e.ts) == 200000000000,
        "COL-424 copy to body, epoch timestamp",
    )
    check(len(e.res) == 1 and e.res[0].key == "service.name", "COL-424 resource field")
    e = Entry("no match here")
    check(
        run_chain(ops, e) and e.body.s == "no match here",
        "COL-425 on_error send keeps the entry (later operators still run)",
    )
    check(attr(e, "env") == '"prod"', "COL-425 later operators run after an error")
    var ops2 = chain(
        """
- type: json_parser
  on_error: drop
"""
    )
    e = Entry("not json")
    check(not run_chain(ops2, e), "COL-425 on_error drop")
    e = Entry('{"a":{"b":[1,"x"]},"n":5,"z":null,"t":true}')
    ops2 = chain("- type: json_parser\n  parse_to: attributes.j")
    check(
        run_chain(ops2, e)
        and attr(e, "j") == '{"a":{"b":[1,"x"]},"n":5,"t":true,"z":null}',
        "COL-426 json_parser parse_to: " + attr(e, "j"),
    )
    var f = parse_field('attributes["a.b"].c')
    check(
        f.root == 1 and len(f.path) == 2 and f.path[0] == "a.b",
        "COL-427 bracketed field keys",
    )
    var bad = False
    try:
        _ = chain("- type: recombine")
    except:
        bad = True
    check(bad, "COL-428 unsupported operators are a config error")
    print("COL-424 ok")

    # ---- COL-429 encodings and sizes ----
    var raw = List[UInt8]()
    for c in String("hé\U0001F600").as_bytes():
        raw.append(c)
    check(decode_text(raw, 0, len(raw), 0) == "hé\U0001F600", "COL-429 utf-8")
    var l1 = List[UInt8]()
    l1.append(0x63)
    l1.append(0xE9)
    check(decode_text(l1, 0, 2, 3) == "cé", "COL-429 latin1")
    var u16 = List[UInt8]()
    for b in [0x3D, 0xD8, 0x00, 0xDE, 0x61, 0x00]:
        u16.append(UInt8(b))
    check(decode_text(u16, 0, 6, 1) == "\U0001F600a", "COL-429 utf-16le surrogate pair")
    check(
        parse_size(parse_yaml("m: 1MiB"), "m", 0) == 1048576
        and parse_size(parse_yaml("m: 2kb"), "m", 0) == 2000,
        "COL-429 sizes",
    )
    print("COL-429 ok")

    # ---- COL-410 tail, partial lines, new files ----
    _ = sh("rm -rf " + dir + " && mkdir -p " + dir)
    var base = (
        "include: ['" + dir + "/*.log']\npoll_interval: 100ms\nstart_at: beginning\n"
    )
    var rx = Rx(base)
    write(dir + "/a.log", "one\ntwo\n")
    rx.settle(3)
    check(rx.joined() == "one|two", "COL-410 reads existing lines: " + rx.joined())
    write(dir + "/a.log", "thr", True)
    rx.settle(1)
    check(rx.joined() == "one|two", "COL-410 a partial line is held")
    write(dir + "/a.log", "ee\nfour", True)
    rx.settle(1)
    check(
        rx.joined() == "one|two|three",
        "COL-410 a completed line is emitted: " + rx.joined(),
    )
    rx.settle(4)
    check(
        rx.joined() == "one|two|three|four",
        "COL-410 force_flush_period emits the unterminated tail: " + rx.joined(),
    )
    write(dir + "/b.log", "late file\n")
    rx.settle(3)
    check(
        rx.joined() == "one|two|three|four|late file",
        "COL-411 a file that appears later is read from the start",
    )
    print("COL-410 ok")

    # ---- COL-412 start_at end ----
    _ = sh("rm -rf " + dir + " && mkdir -p " + dir)
    write(dir + "/a.log", "old\n")
    rx = Rx("include: ['" + dir + "/*.log']\npoll_interval: 100ms\nstart_at: end\n")
    rx.settle(2)
    write(dir + "/a.log", "new\n", True)
    write(dir + "/b.log", "created\n")
    rx.settle(3)
    check(
        rx.joined() == "new|created",
        "COL-412 start_at end skips existing content only: " + rx.joined(),
    )
    print("COL-412 ok")

    # ---- COL-413 rotation ----
    _ = sh("rm -rf " + dir + " && mkdir -p " + dir)
    var rcfg = (
        "include: ['" + dir + "/app.log*']\npoll_interval: 100ms\nstart_at: beginning\n"
    )
    rx = Rx(rcfg)
    write(dir + "/app.log", "l1\nl2\n")
    rx.settle(3)
    _ = sh("mv " + dir + "/app.log " + dir + "/app.log.1")
    write(dir + "/app.log", "n1\n")
    rx.settle(3)
    check(
        rx.joined() == "l1|l2|n1",
        "COL-413 rename+create: no re-read, new file read: " + rx.joined(),
    )
    _ = sh("cp " + dir + "/app.log " + dir + "/app.log.2 && : > " + dir + "/app.log")
    rx.settle(2)
    write(dir + "/app.log", "after truncate\n", True)
    rx.settle(3)
    check(
        rx.joined() == "l1|l2|n1|after truncate",
        "COL-413 copy-truncate: the copy is not re-read: " + rx.joined(),
    )
    write(
        dir + "/app.log", "x\n"
    )  # rewritten with different content, shorter than before
    rx.settle(3)
    check(
        rx.joined() == "l1|l2|n1|after truncate|x",
        "COL-413 in-place rewrite is read from 0: " + rx.joined(),
    )
    print("COL-413 ok")

    # ---- COL-414 multiline ----
    _ = sh("rm -rf " + dir + " && mkdir -p " + dir)
    rx = Rx(
        "include: ['"
        + dir
        + "/*.log']\npoll_interval: 100ms\nstart_at: beginning\nmultiline:\n "
        " line_start_pattern: '^\\d{4}-'\n"
    )
    write(dir + "/m.log", "2024-01-01 a\n  cont\n2024-01-02 b\n")
    rx.settle(2)
    check(
        rx.joined() == "2024-01-01 a\n  cont",
        "COL-414 the last entry waits for the next start line: " + rx.joined(),
    )
    write(dir + "/m.log", "2024-01-03 c\n", True)
    rx.settle(1)
    check(
        rx.joined() == "2024-01-01 a\n  cont|2024-01-02 b",
        "COL-414 next start flushes the previous entry",
    )
    rx.settle(4)
    check(rx.joined().endswith("2024-01-03 c"), "COL-414 force flush of the last entry")
    rx = Rx(
        "include: ['"
        + dir
        + "/*.log']\npoll_interval: 100ms\nstart_at: beginning\nmultiline:\n "
        " line_end_pattern: ';$'\n"
    )
    write(dir + "/m.log", "a\nb;\nc;\nd", False)
    rx.settle(2)
    check(rx.joined() == "a\nb;|c;", "COL-415 line_end_pattern: " + rx.joined())
    print("COL-414 ok")

    # ---- COL-416 offset file ----
    _ = sh("rm -rf " + dir + " && mkdir -p " + dir)
    var ocfg = (
        "include: ['"
        + dir
        + "/*.log']\npoll_interval: 100ms\nstart_at: beginning\noffset_file: "
        + dir
        + "/off.txt\n"
    )
    write(dir + "/a.log", "r1\nr2\n")
    rx = Rx(ocfg)
    rx.settle(12)
    rx.r.shutdown()
    check(rx.joined() == "r1|r2", "COL-416 first run")
    check(rx.r.errors == 0, "COL-416 persist errors " + String(rx.r.errors))
    write(dir + "/a.log", "r3\n", True)
    var rx2 = Rx(ocfg)
    rx2.settle(3)
    check(
        rx2.joined() == "r3",
        "COL-416 a restart resumes from the saved offset: " + rx2.joined(),
    )
    print("COL-416 ok")

    # ---- COL-417 refused batches are retried ----
    _ = sh("rm -rf " + dir + " && mkdir -p " + dir)
    write(dir + "/a.log", "q1\nq2\n")
    var r3 = FilelogReceiver.from_config(
        parse_yaml(
            "include: ['"
            + dir
            + "/*.log']\npoll_interval: 100ms\nstart_at: beginning\n"
        )
    )
    var inbox = List[Inbound]()
    r3.tick(1000, inbox)
    check(len(inbox) == 1, "COL-417 batch delivered")
    r3.complete(inbox[0].token, False, "busy")
    inbox = List[Inbound]()
    r3.tick(1050, inbox)
    check(len(inbox) == 0, "COL-417 backs off after a refusal")
    r3.tick(2500, inbox)
    check(
        len(inbox) == 1 and inbox[0].batch.logs[0].records[0].body == "q1",
        "COL-417 the refused records are read again",
    )
    print("COL-417 ok")

    # ---- COL-418 config validation ----
    var errs = 0
    for c in [
        "include: []",
        "include: [a]\nstart_at: middle",
        "include: [a]\nbogus: 1",
        "include: [a]\nencoding: ebcdic",
        "include: [a]\noperators:\n  - type: recombine",
        "include: [a]\nmultiline:\n  line_start_pattern: x\n  line_end_pattern: y",
    ]:
        try:
            _ = FilelogReceiver.from_config(parse_yaml(c))
        except:
            errs += 1
    check(errs == 6, "COL-418 invalid configs are rejected: " + String(errs))
    print("COL-418 ok")

    # ---- COL-440.. comparison against the real collector ----
    var have_real = (
        sh('test -x build/otelcol/otelcol-contrib -a -n "$MOJO_OTELCOL_BIN"') == 0
    )
    if not have_real:
        print(
            "COL-440..449 skipped (needs build/otelcol/otelcol-contrib and"
            " MOJO_OTELCOL_BIN)"
        )
        return
    var names = List[String]()
    for s in [
        "basic",
        "start_end",
        "rotation",
        "multiline",
        "parsers",
        "unicode",
        "utf16",
        "globs",
        "late_file",
        "big_lines",
    ]:
        names.append(String(s))
    for i in range(len(names)):
        check(
            sh("python3 -I tests/pyref/fl_diff.py " + names[i]) == 0,
            "COL-44x " + names[i] + ": real collector and mojo-otelcol differ",
        )
    print("COL-440..449 ok")
