"""Collector self logs (COL-1100..COL-1119): `service.telemetry.logs`.

    logs: {level: debug|info|warn|error, encoding: console|json, output_paths: [stderr, stdout, <file>]}

Off unless a `logs:` section exists (the binary's own stderr lines are
unchanged). JSON lines have the real collector's shape:
`{"level":"info","ts":"2026-12-04T17:12:11.169Z","msg":"...","resource":{...},<fields>}`
(`caller` is omitted). Console: `<ts>\\t<level>\\t<msg>\\t{<fields>}`."""

from std.ffi import external_call

from mojo_otel.mem import Buf
from mojo_otel.otlp.json import json_string

comptime COLLECTOR_NAME = "mojo-otelcol"
comptime COLLECTOR_VERSION = "0.1.0"

comptime DEBUG = 0
comptime INFO = 1
comptime WARN = 2
comptime ERROR = 3


def kv_s(k: String, v: String) -> String:
    return json_string(k) + ":" + json_string(v)


def kv_i(k: String, v: Int) -> String:
    return json_string(k) + ":" + String(v)


def _pad(v: Int, w: Int) -> String:
    var s = String(v)
    while s.byte_length() < w:
        s = "0" + String(s)
    return s


def iso_ts(wall_ns: UInt64) -> String:
    """`2026-12-04T17:12:11.169Z` (UTC, milliseconds) from epoch nanoseconds."""
    var secs = Int(wall_ns // 1_000_000_000)
    var ms = Int((wall_ns // 1_000_000) % 1000)
    var days = secs // 86400
    var rem = secs % 86400
    # civil-from-days (Howard Hinnant)
    var z = days + 719468
    var era = z // 146097
    var doe = z - era * 146097
    var yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    var y = yoe + era * 400
    var doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    var mp = (5 * doy + 2) // 153
    var d = doy - (153 * mp + 2) // 5 + 1
    var m = mp + 3 if mp < 10 else mp - 9
    if m <= 2:
        y += 1
    return (
        _pad(y, 4)
        + "-"
        + _pad(m, 2)
        + "-"
        + _pad(d, 2)
        + "T"
        + _pad(rem // 3600, 2)
        + ":"
        + _pad((rem % 3600) // 60, 2)
        + ":"
        + _pad(rem % 60, 2)
        + "."
        + _pad(ms, 3)
        + "Z"
    )


def wall_ns_now() -> UInt64:
    var b = Buf(16)
    _ = external_call["gettimeofday", Int32](b.addr(), 0)
    return UInt64(b.get_int(0)) * 1_000_000_000 + UInt64(b.get_int(8)) * 1000


def _write_path(path: String, text: String):
    try:
        with open(path, "a") as f:
            f.write(text)
    except:
        pass


struct TelLogger(Copyable, Movable):
    var enabled: Bool
    var level: Int
    var json: Bool
    var outputs: List[String]
    var instance_id: String

    def __init__(out self):
        self.enabled = False
        self.level = INFO
        self.json = False
        self.outputs = List[String]()
        var pid = Int(external_call["getpid", Int32]())
        self.instance_id = (
            "mojo-" + String(pid) + "-" + String(Int(wall_ns_now() // 1_000_000_000))
        )

    def configure(
        mut self, level: String, encoding: String, outputs: List[String]
    ) raises:
        if level == "debug":
            self.level = DEBUG
        elif level == "info" or level == "":
            self.level = INFO
        elif level == "warn":
            self.level = WARN
        elif level == "error":
            self.level = ERROR
        else:
            raise Error(
                "service.telemetry.logs.level must be debug, info, warn or error, got '"
                + level
                + "'"
            )
        if encoding != "console" and encoding != "json" and encoding != "":
            raise Error(
                "service.telemetry.logs.encoding must be console or json, got '"
                + encoding
                + "'"
            )
        self.json = encoding == "json"
        if len(outputs) == 0:
            self.outputs.append("stderr")
        for i in range(len(outputs)):
            self.outputs.append(outputs[i])
        self.enabled = True

    def log(self, level: Int, msg: String, fields: List[String]):
        """`fields`: pre-rendered `"key":value` pairs (`kv_s` / `kv_i`)."""
        if not self.enabled or level < self.level:
            return
        var name = String("info")
        if level == DEBUG:
            name = "debug"
        elif level == WARN:
            name = "warn"
        elif level == ERROR:
            name = "error"
        var ts = iso_ts(wall_ns_now())
        var line = String("")
        if self.json:
            line = '{"level":"' + name + '","ts":"' + ts + '","msg":' + json_string(msg)
            line += ',"resource":{"service.instance.id":' + json_string(
                self.instance_id
            )
            line += (
                ',"service.name":"'
                + COLLECTOR_NAME
                + '","service.version":"'
                + COLLECTOR_VERSION
                + '"}'
            )
            for i in range(len(fields)):
                line += "," + fields[i]
            line += "}\n"
        else:
            line = ts + "\t" + name + "\t" + msg
            if len(fields) > 0:
                line += "\t{"
                for i in range(len(fields)):
                    line += ("," if i > 0 else "") + fields[i]
                line += "}"
            line += "\n"
        for i in range(len(self.outputs)):
            var o = self.outputs[i]
            if o == "stderr":
                o = "/dev/stderr"
            elif o == "stdout":
                o = "/dev/stdout"
            _write_path(o, line)

    def info(self, msg: String, fields: List[String] = List[String]()):
        self.log(INFO, msg, fields)

    def warn(self, msg: String, fields: List[String] = List[String]()):
        self.log(WARN, msg, fields)

    def error(self, msg: String, fields: List[String] = List[String]()):
        self.log(ERROR, msg, fields)

    def debug(self, msg: String, fields: List[String] = List[String]()):
        self.log(DEBUG, msg, fields)
