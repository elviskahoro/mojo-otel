"""Typed collector configuration and validation (COL-020..COL-029).

Mirrors the real collector's shape: `receivers`, `processors`, `exporters`,
`extensions` (component id `type` or `type/name`) and
`service: {pipelines: {<signal>[/name]: {receivers, processors, exporters}},
extensions, telemetry}`. `service.telemetry` is accepted and ignored.

`parse_config` parses YAML and checks structure; `check_config` additionally
validates component types, references and signals and returns errors and
warnings (unused components are warnings, as in the real collector).
"""

from mojo_otel.collector.util import find_at, sub
from mojo_otel.collector.yaml import Node, parse_yaml


struct Signal:
    comptime LOGS = 0
    comptime TRACES = 1
    comptime METRICS = 2

    @staticmethod
    def name(s: Int) -> String:
        if s == Self.LOGS:
            return "logs"
        if s == Self.TRACES:
            return "traces"
        return "metrics"


struct Kind:
    comptime RECEIVER = 0
    comptime PROCESSOR = 1
    comptime EXPORTER = 2
    comptime EXTENSION = 3

    @staticmethod
    def name(k: Int) -> String:
        if k == Self.RECEIVER:
            return "receiver"
        if k == Self.PROCESSOR:
            return "processor"
        if k == Self.EXPORTER:
            return "exporter"
        return "extension"

    @staticmethod
    def section(k: Int) -> String:
        return Self.name(k) + "s"


def known_types(kind: Int) -> List[String]:
    """Component types this binary knows (some are pending integration stubs:
    see docs/collector.md)."""
    var t = List[String]()
    if kind == Kind.RECEIVER:
        t.append("otlp")
        t.append("otelarrow")
        t.append("testdata")
        t.append("filelog")
        t.append("prometheus")
    elif kind == Kind.PROCESSOR:
        t.append("batch")
        t.append("memory_limiter")
        t.append("resource")
        t.append("attributes")
        t.append("filter")
        t.append("transform")
        t.append("resourcedetection")
    elif kind == Kind.EXPORTER:
        t.append("debug")
        t.append("file")
        t.append("otlphttp")
        t.append("otelarrow")
        t.append("clickhouse")
        t.append("nop")
    else:
        t.append("health_check")
        t.append("file_storage")
        t.append("basicauth")
        t.append("bearertokenauth")
        t.append("headers_setter")
        t.append("zpages")
        t.append("http_forwarder")
        t.append("opamp")
    return t^


def split_id(id: String) -> List[String]:
    """`otlp/2` -> [`otlp`, `2`]; `otlp` -> [`otlp`, ``]."""
    var i = find_at(id, "/")
    var out = List[String]()
    if i < 0:
        out.append(id)
        out.append("")
    else:
        out.append(sub(id, 0, i))
        out.append(sub(id, i + 1, id.byte_length()))
    return out^


struct ComponentDef(Copyable, Movable):
    var id: String
    var type_name: String
    var name: String
    var settings: Node  # MAP or NULL

    def __init__(
        out self, id: String, type_name: String, name: String, var settings: Node
    ):
        self.id = id
        self.type_name = type_name
        self.name = name
        self.settings = settings^


struct PipelineDef(Copyable, Movable):
    var id: String
    var signal: Int
    var receivers: List[String]
    var processors: List[String]
    var exporters: List[String]

    def __init__(out self, id: String, signal: Int):
        self.id = id
        self.signal = signal
        self.receivers = List[String]()
        self.processors = List[String]()
        self.exporters = List[String]()


struct CollectorConfig(Copyable, Movable):
    var receivers: List[ComponentDef]
    var processors: List[ComponentDef]
    var exporters: List[ComponentDef]
    var extensions: List[ComponentDef]
    var pipelines: List[PipelineDef]
    var service_extensions: List[String]
    var workers: Int  # service.workers: 1 (default), N, or 0 = auto (one per CPU)
    # service.telemetry (COL-1100..): metrics level 0 none (default) / 1 basic / 2 normal / 3 detailed
    var tel_metrics_level: Int
    var tel_metrics_host: String
    var tel_metrics_port: Int
    var tel_logs: Bool
    var tel_log_level: String
    var tel_log_encoding: String
    var tel_log_outputs: List[String]
    var errors: List[String]
    var warnings: List[String]

    def __init__(out self):
        self.receivers = List[ComponentDef]()
        self.processors = List[ComponentDef]()
        self.exporters = List[ComponentDef]()
        self.extensions = List[ComponentDef]()
        self.pipelines = List[PipelineDef]()
        self.service_extensions = List[String]()
        self.workers = 1
        self.tel_metrics_level = 0
        self.tel_metrics_host = "127.0.0.1"
        self.tel_metrics_port = 8888
        self.tel_logs = False
        self.tel_log_level = "info"
        self.tel_log_encoding = "console"
        self.tel_log_outputs = List[String]()
        self.errors = List[String]()
        self.warnings = List[String]()

    def defs(self, kind: Int) -> List[ComponentDef]:
        if kind == Kind.RECEIVER:
            return self.receivers.copy()
        if kind == Kind.PROCESSOR:
            return self.processors.copy()
        if kind == Kind.EXPORTER:
            return self.exporters.copy()
        return self.extensions.copy()

    def find(self, kind: Int, id: String) -> Int:
        var d = self.defs(kind)
        for i in range(len(d)):
            if d[i].id == id:
                return i
        return -1

    def error_text(self) -> String:
        var s = String("")
        for i in range(len(self.errors)):
            if i > 0:
                s += "\n"
            s += self.errors[i]
        return s^


def _where(n: Node) -> String:
    return "line " + String(n.line) + ": " if n.line > 0 else ""


def _load_section(mut cfg: CollectorConfig, root: Node, kind: Int):
    var sec = Kind.section(kind)
    if not root.has(sec):
        return
    var n = root.get(sec)
    if n.kind == Node.NULL:
        return
    if n.kind != Node.MAP:
        cfg.errors.append(
            _where(n)
            + "'"
            + sec
            + "' must be a map of component ids, got a "
            + n.kind_name()
        )
        return
    var known = known_types(kind)
    for i in range(len(n.keys)):
        var id = n.keys[i]
        var parts = split_id(id)
        var ty = parts[0]
        var settings = n.at(i)
        if ty.byte_length() == 0 or (
            find_at(id, "/") >= 0 and parts[1].byte_length() == 0
        ):
            cfg.errors.append(
                _where(settings)
                + "bad "
                + Kind.name(kind)
                + " id '"
                + id
                + "' (want 'type' or 'type/name')"
            )
            continue
        var ok = False
        for k in range(len(known)):
            if known[k] == ty:
                ok = True
        if not ok:
            var sup = String("")
            for k in range(len(known)):
                sup += (", " if k > 0 else "") + known[k]
            cfg.errors.append(
                _where(settings)
                + "unknown "
                + Kind.name(kind)
                + " type '"
                + ty
                + "' (id '"
                + id
                + "'); supported: "
                + sup
            )
            continue
        if settings.kind != Node.NULL and settings.kind != Node.MAP:
            cfg.errors.append(
                _where(settings)
                + "settings of "
                + Kind.name(kind)
                + " '"
                + id
                + "' must be a map, got a "
                + settings.kind_name()
            )
            continue
        var d = ComponentDef(id, ty, parts[1], settings^)
        if kind == Kind.RECEIVER:
            cfg.receivers.append(d^)
        elif kind == Kind.PROCESSOR:
            cfg.processors.append(d^)
        elif kind == Kind.EXPORTER:
            cfg.exporters.append(d^)
        else:
            cfg.extensions.append(d^)


def _ref_list(
    cfg: CollectorConfig,
    mut errors: List[String],
    p: Node,
    key: String,
    pid: String,
    kind: Int,
    required: Bool,
) -> List[String]:
    var out = List[String]()
    var n = p.get(key)
    if n.kind == Node.NULL:
        if required:
            errors.append(
                _where(p)
                + "pipeline '"
                + pid
                + "': '"
                + key
                + "' must list at least one "
                + Kind.name(kind)
            )
        return out^
    if n.kind != Node.SEQ:
        errors.append(
            _where(n)
            + "pipeline '"
            + pid
            + "': '"
            + key
            + "' must be a list, got a "
            + n.kind_name()
        )
        return out^
    if required and n.size() == 0:
        errors.append(
            _where(n)
            + "pipeline '"
            + pid
            + "': '"
            + key
            + "' must list at least one "
            + Kind.name(kind)
        )
    for i in range(n.size()):
        var c = n.at(i)
        if c.kind != Node.SCALAR:
            errors.append(
                _where(c)
                + "pipeline '"
                + pid
                + "': '"
                + key
                + "' entries must be component ids"
            )
            continue
        var dup = False
        for k in range(len(out)):
            if out[k] == c.text:
                dup = True
        if dup:
            errors.append(
                _where(c)
                + "pipeline '"
                + pid
                + "': "
                + Kind.name(kind)
                + " '"
                + c.text
                + "' listed twice"
            )
            continue
        if cfg.find(kind, c.text) < 0:
            errors.append(
                _where(c)
                + "pipeline '"
                + pid
                + "': "
                + Kind.name(kind)
                + " '"
                + c.text
                + "' is not defined in '"
                + Kind.section(kind)
                + "'"
            )
        out.append(c.text)
    return out^


def parse_workers(text: String) raises -> Int:
    """`auto` -> 0 (one worker per CPU), else an integer 1..256."""
    var t = text.strip()
    if t == "auto":
        return 0
    var n = 0
    var b = t.as_bytes()
    if len(b) == 0 or len(b) > 4:
        raise Error("expects a positive integer 1..256 or 'auto', got '" + t + "'")
    for c in b:
        if c < 48 or c > 57:
            raise Error("expects a positive integer 1..256 or 'auto', got '" + t + "'")
        n = n * 10 + Int(c) - 48
    if n < 1 or n > 256:
        raise Error("must be between 1 and 256, got " + String(n))
    return n


def _parse_hostport(addr: String, mut host: String, mut port: Int) -> Bool:
    var c = find_at(addr, ":")
    if c < 0:
        return False
    var ps = sub(addr, c + 1, addr.byte_length())
    if ps.byte_length() == 0:
        return False
    for b in ps.as_bytes():
        if b < 48 or b > 57:
            return False
    try:
        port = Int(atol(ps))
    except:
        return False
    var h = sub(addr, 0, c)
    host = "127.0.0.1" if h == "" or h == "localhost" else h
    return True


def _parse_telemetry(mut cfg: CollectorConfig, t: Node) raises:
    if t.kind == Node.NULL:
        return
    if t.kind != Node.MAP:
        cfg.errors.append(_where(t) + "'service.telemetry' must be a map")
        return
    var m = t.get("metrics")
    if m.kind == Node.MAP:
        var lv = m.str_("level", "normal")
        if lv == "none":
            cfg.tel_metrics_level = 0
        elif lv == "basic":
            cfg.tel_metrics_level = 1
        elif lv == "normal":
            cfg.tel_metrics_level = 2
        elif lv == "detailed":
            cfg.tel_metrics_level = 3
        else:
            cfg.errors.append(
                _where(m)
                + "service.telemetry.metrics.level must be none, basic, normal or"
                " detailed, got '"
                + lv
                + "'"
            )
        if m.has("address"):
            if not _parse_hostport(
                m.str_("address"), cfg.tel_metrics_host, cfg.tel_metrics_port
            ):
                cfg.errors.append(
                    _where(m)
                    + "service.telemetry.metrics.address must be host:port, got '"
                    + m.str_("address")
                    + "'"
                )
        var rd = m.get("readers")
        if rd.kind == Node.SEQ:
            for i in range(rd.size()):
                var pr = rd.at(i).get("pull").get("exporter").get("prometheus")
                if pr.kind == Node.MAP:
                    cfg.tel_metrics_host = pr.str_("host", "127.0.0.1")
                    cfg.tel_metrics_port = pr.int_("port", 8888)
    elif m.kind != Node.NULL:
        cfg.errors.append(_where(m) + "'service.telemetry.metrics' must be a map")
    var l = t.get("logs")
    if l.kind == Node.MAP:
        cfg.tel_logs = True
        cfg.tel_log_level = l.str_("level", "info")
        cfg.tel_log_encoding = l.str_("encoding", "console")
        cfg.tel_log_outputs = l.str_list("output_paths")
        if not (
            cfg.tel_log_level == "debug"
            or cfg.tel_log_level == "info"
            or cfg.tel_log_level == "warn"
            or cfg.tel_log_level == "error"
        ):
            cfg.errors.append(
                _where(l)
                + "service.telemetry.logs.level must be debug, info, warn or error,"
                " got '"
                + cfg.tel_log_level
                + "'"
            )
        if cfg.tel_log_encoding != "console" and cfg.tel_log_encoding != "json":
            cfg.errors.append(
                _where(l)
                + "service.telemetry.logs.encoding must be console or json, got '"
                + cfg.tel_log_encoding
                + "'"
            )
    elif l.kind != Node.NULL:
        cfg.errors.append(_where(l) + "'service.telemetry.logs' must be a map")


def parse_config(text: String, expand: Bool = True) raises -> CollectorConfig:
    """Parse YAML and build the typed config. Validation problems are collected
    in `errors` / `warnings` (see `check_config`); a YAML syntax error raises."""
    var root = parse_yaml(text, expand)
    var cfg = CollectorConfig()
    if root.kind == Node.NULL:
        cfg.errors.append("empty configuration")
        return cfg^
    if root.kind != Node.MAP:
        cfg.errors.append("configuration must be a map, got a " + root.kind_name())
        return cfg^
    for i in range(len(root.keys)):
        var k = root.keys[i]
        if not (
            k == "receivers"
            or k == "processors"
            or k == "exporters"
            or k == "extensions"
            or k == "service"
        ):
            var msg = "unknown top-level key '" + k + "'"
            if k == "connectors":
                msg = "connectors are not supported"
            cfg.errors.append(_where(root.at(i)) + msg)
    for kind in range(4):
        _load_section(cfg, root, kind)
    var svc = root.get("service")
    if svc.kind == Node.NULL:
        cfg.errors.append("missing 'service' section")
        return cfg^
    if svc.kind != Node.MAP:
        cfg.errors.append(
            _where(svc) + "'service' must be a map, got a " + svc.kind_name()
        )
        return cfg^
    for i in range(len(svc.keys)):
        var k = svc.keys[i]
        if not (
            k == "pipelines" or k == "extensions" or k == "telemetry" or k == "workers"
        ):
            cfg.errors.append(_where(svc.at(i)) + "unknown key 'service." + k + "'")
    if svc.has("workers"):
        try:
            cfg.workers = parse_workers(svc.get("workers").text)
        except e:
            cfg.errors.append(
                _where(svc.get("workers")) + "service.workers: " + String(e)
            )
    _parse_telemetry(cfg, svc.get("telemetry"))
    var errs = List[String]()
    cfg.service_extensions = _ref_list(
        cfg, errs, svc, "extensions", "service", Kind.EXTENSION, False
    )
    for e in errs:
        cfg.errors.append(e)
    var pl = svc.get("pipelines")
    if pl.kind != Node.MAP or len(pl.keys) == 0:
        cfg.errors.append("service.pipelines must define at least one pipeline")
        return cfg^
    for i in range(len(pl.keys)):
        var pid = pl.keys[i]
        var sig = split_id(pid)[0]
        var s = -1
        if sig == "logs":
            s = Signal.LOGS
        elif sig == "traces":
            s = Signal.TRACES
        elif sig == "metrics":
            s = Signal.METRICS
        var pn = pl.at(i)
        if s < 0:
            cfg.errors.append(
                _where(pn)
                + "unknown pipeline signal '"
                + sig
                + "' in '"
                + pid
                + "' (use logs, traces or metrics)"
            )
            continue
        if pn.kind != Node.MAP:
            cfg.errors.append(
                _where(pn)
                + "pipeline '"
                + pid
                + "' must be a map, got a "
                + pn.kind_name()
            )
            continue
        for k in range(len(pn.keys)):
            var kk = pn.keys[k]
            if not (kk == "receivers" or kk == "processors" or kk == "exporters"):
                cfg.errors.append(
                    _where(pn.at(k))
                    + "pipeline '"
                    + pid
                    + "': unknown key '"
                    + kk
                    + "'"
                )
        var pd = PipelineDef(pid, s)
        var perrs = List[String]()
        pd.receivers = _ref_list(cfg, perrs, pn, "receivers", pid, Kind.RECEIVER, True)
        pd.processors = _ref_list(
            cfg, perrs, pn, "processors", pid, Kind.PROCESSOR, False
        )
        pd.exporters = _ref_list(cfg, perrs, pn, "exporters", pid, Kind.EXPORTER, True)
        for e in perrs:
            cfg.errors.append(e)
        cfg.pipelines.append(pd^)
    # unused components (warnings)
    for kind in range(4):
        var d = cfg.defs(kind)
        for i in range(len(d)):
            var used = False
            if kind == Kind.EXTENSION:
                for k in range(len(cfg.service_extensions)):
                    if cfg.service_extensions[k] == d[i].id:
                        used = True
            for p in range(len(cfg.pipelines)):
                var lst = cfg.pipelines[p].receivers.copy()
                if kind == Kind.PROCESSOR:
                    lst = cfg.pipelines[p].processors.copy()
                elif kind == Kind.EXPORTER:
                    lst = cfg.pipelines[p].exporters.copy()
                elif kind == Kind.EXTENSION:
                    lst = List[String]()
                for k in range(len(lst)):
                    if lst[k] == d[i].id:
                        used = True
            if not used:
                cfg.warnings.append(
                    "unused "
                    + Kind.name(kind)
                    + " '"
                    + d[i].id
                    + "' is defined but not used in any pipeline"
                )
    return cfg^


def check_config(text: String) raises -> CollectorConfig:
    """Parse and validate; raises one Error listing every problem found."""
    var cfg = parse_config(text)
    if len(cfg.errors) > 0:
        raise Error(cfg.error_text())
    return cfg^
