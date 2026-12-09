"""Managed collector run: the `opamp` extension and SIGHUP reload around a
single-process collector (OPAMP-030..), and the shared remote-config logic
used by the multi-worker supervisor.

`ConfigState` holds the base config text (the file) and the remote config
(last good, persisted in the state dir) and composes the effective config:
the opampsupervisor merge, base + remote merged recursively (maps merge, other
values replace). The opamp extension itself always comes from the base file.

Applying a config (`Managed._switch`): parse and check, build for validation,
then stop the running collector (listeners closed, queues drained), start the
new one, and on any failure rebuild and restart the previous one (rollback).
Receivers hold their collector's address, so a started Collector never moves:
each lives behind an ArcPointer."""

from std.ffi import external_call
from std.memory import ArcPointer

from mojo_otel.collector.config import CollectorConfig, Kind, parse_config, split_id
from mojo_otel.collector.pipeline import Collector
from mojo_otel.collector.util import hex_of, mono_ms
from mojo_otel.collector.yaml import Node, parse_yaml
from mojo_otel.mem import Buf
from mojo_otel.opamp.agent import OpampAgent, OpampSettings, RemoteConfig
from mojo_otel.opamp.merge import emit_yaml, merge_nodes
from mojo_otel.opamp.proto import (
    AgentConfigFile,
    ComponentHealth,
    RCS_APPLIED,
    RCS_APPLYING,
    RCS_FAILED,
)
from mojo_otel.opamp.state import (
    mkdir_p,
    path_exists,
    read_file,
    remove_file,
    unix_nanos,
    write_atomic,
)
from mojo_otel.server.sock import PollFd, poll_fds, ready_events


def _unhex(s: String) -> List[UInt8]:
    var out = List[UInt8]()
    var b = s.as_bytes()
    var i = 0
    while i + 1 < len(b):
        var hi = Int(b[i]) - (48 if b[i] <= 57 else 87)
        var lo = Int(b[i + 1]) - (48 if b[i + 1] <= 57 else 87)
        if hi < 0 or hi > 15 or lo < 0 or lo > 15:
            return List[UInt8]()
        out.append(UInt8(hi * 16 + lo))
        i += 2
    return out^


def _set_key(mut n: Node, key: String, var v: Node):
    var i = n.find(key)
    if i >= 0:
        n.items[i] = ArcPointer(v^)
    else:
        n.put(key, v^)


def pin_opamp(var merged: Node, base: Node) -> Node:
    """Keep the opamp extension(s) of the base file whatever the remote config
    says (the supervisor injects its own opamp extension the same way)."""
    var base_ext = base.get("extensions")
    var ids = List[String]()
    for i in range(len(base_ext.keys)):
        if split_id(base_ext.keys[i])[0] == "opamp":
            ids.append(base_ext.keys[i])
    if len(ids) == 0:
        return merged^
    var ext = merged.get("extensions")
    if ext.kind != Node.MAP:
        ext = Node(Node.MAP)
    for i in range(len(ids)):
        _set_key(ext, ids[i], base_ext.get(ids[i]))
    _set_key(merged, "extensions", ext^)
    var service = merged.get("service")
    if service.kind != Node.MAP:
        service = Node(Node.MAP)
    var se = service.get("extensions")
    if se.kind != Node.SEQ:
        se = Node(Node.SEQ)
    for i in range(len(ids)):
        var present = False
        for k in range(se.size()):
            if se.at(k).text == ids[i]:
                present = True
        if not present:
            se.push(Node(Node.SCALAR, ids[i]))
    _set_key(service, "extensions", se^)
    _set_key(merged, "service", service^)
    return merged^


def remote_to_node(rc: RemoteConfig) raises -> Node:
    """Merge the files of an AgentConfigMap: the default ("") file first, then
    the others by name; each body is YAML (or JSON)."""
    var names = List[String]()
    for i in range(len(rc.files)):
        names.append(rc.files[i].name)
    # insertion sort: "" first, then ascending
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var t = names[j]
            names[j] = names[j - 1]
            names[j - 1] = t
            j -= 1
    var out = Node(Node.MAP)
    for k in range(len(names)):
        for i in range(len(rc.files)):
            if rc.files[i].name == names[k]:
                var text = String(unsafe_from_utf8=Span(rc.files[i].body))
                if text.strip() == "":
                    continue
                var n: Node
                try:
                    n = parse_yaml(text, False)
                except e:
                    raise Error("remote config file '" + names[k] + "': " + String(e))
                if n.kind != Node.MAP:
                    raise Error(
                        "remote config file '" + names[k] + "' must be a YAML map"
                    )
                out = merge_nodes(out, n)
    return out^


struct ConfigState(Movable):
    """Base config + remote config -> effective config text."""

    var base_path: String
    var base_text: String
    var remote: Node
    var state_dir: String
    var have_remote: Bool

    def __init__(out self, base_path: String, base_text: String, state_dir: String):
        self.base_path = base_path
        self.base_text = base_text
        self.remote = Node(Node.MAP)
        self.state_dir = state_dir
        self.have_remote = False

    def load_persisted(mut self) -> List[UInt8]:
        """Restore the last good remote config; returns its hash (empty if none)."""
        if self.state_dir == "":
            return List[UInt8]()
        var t = read_file(self.state_dir + "/remote_config.yaml")
        var h = _unhex(
            String(read_file(self.state_dir + "/remote_config.hash").strip())
        )
        if t.strip() == "" or len(h) == 0:
            return List[UInt8]()
        try:
            self.remote = parse_yaml(t, False)
            self.have_remote = True
            return h^
        except:
            return List[UInt8]()

    def compose_with(self, base_text: String, remote: Node) raises -> String:
        var base = parse_yaml(base_text, False)
        if base.kind != Node.MAP:
            raise Error("configuration must be a map, got a " + base.kind_name())
        if len(remote.keys) == 0:
            return base_text
        return emit_yaml(pin_opamp(merge_nodes(base, remote), base))

    def effective(self) raises -> String:
        return self.compose_with(self.base_text, self.remote)

    def persist(self, hash: List[UInt8]) raises:
        if self.state_dir == "":
            return
        mkdir_p(self.state_dir)
        write_atomic(self.state_dir + "/remote_config.yaml", emit_yaml(self.remote))
        write_atomic(self.state_dir + "/remote_config.hash", hex_of(hash) + "\n")


def validate_text(text: String) -> String:
    """ "" when `text` parses, checks and builds (for validation only), else the error.
    """
    try:
        var cfg = parse_config(text)
        if len(cfg.errors) > 0:
            return cfg.error_text()
        _ = Collector.build(cfg, 0, 1, False)
    except e:
        return String(e)
    return String("")


def health_for(cfg: CollectorConfig, start_ns: UInt64) -> ComponentHealth:
    """Collector health with one child per pipeline (and per component in it),
    keyed like the contrib extension: `pipeline:<id>`, `receiver:<id>`, ..."""
    var now = unix_nanos()
    var h = ComponentHealth()
    h.healthy = True
    h.start_time_unix_nano = start_ns
    h.status = "StatusOK"
    h.status_time_unix_nano = now
    if len(cfg.service_extensions) > 0:
        var eh = ComponentHealth()
        eh.healthy = True
        eh.start_time_unix_nano = start_ns
        eh.status = "StatusOK"
        eh.status_time_unix_nano = now
        for i in range(len(cfg.service_extensions)):
            var c = ComponentHealth()
            c.healthy = True
            c.start_time_unix_nano = start_ns
            c.status = "StatusOK"
            c.status_time_unix_nano = now
            eh.add_child("extension:" + cfg.service_extensions[i], c^)
        h.add_child("extensions", eh^)
    for p in range(len(cfg.pipelines)):
        ref pd = cfg.pipelines[p]
        var ph = ComponentHealth()
        ph.healthy = True
        ph.start_time_unix_nano = start_ns
        ph.status = "StatusOK"
        ph.status_time_unix_nano = now
        for i in range(len(pd.receivers)):
            var c = ComponentHealth()
            c.healthy = True
            c.start_time_unix_nano = start_ns
            c.status = "StatusOK"
            c.status_time_unix_nano = now
            ph.add_child("receiver:" + pd.receivers[i], c^)
        for i in range(len(pd.processors)):
            var c = ComponentHealth()
            c.healthy = True
            c.start_time_unix_nano = start_ns
            c.status = "StatusOK"
            c.status_time_unix_nano = now
            ph.add_child("processor:" + pd.processors[i], c^)
        for i in range(len(pd.exporters)):
            var c = ComponentHealth()
            c.healthy = True
            c.start_time_unix_nano = start_ns
            c.status = "StatusOK"
            c.status_time_unix_nano = now
            ph.add_child("exporter:" + pd.exporters[i], c^)
        h.add_child("pipeline:" + pd.id, ph^)
    return h^


def opamp_settings_of(cfg: CollectorConfig) raises -> List[OpampSettings]:
    """The settings of the opamp extension listed in service.extensions (0 or 1)."""
    var out = List[OpampSettings]()
    for i in range(len(cfg.service_extensions)):
        var d = cfg.extensions[
            cfg.find(Kind.EXTENSION, cfg.service_extensions[i])
        ].copy()
        if d.type_name == "opamp":
            if len(out) > 0:
                raise Error("only one opamp extension is supported")
            out.append(OpampSettings.from_config(d.settings))
    return out^


def _log(msg: String):
    print("opamp: " + msg)


struct Managed(Movable):
    var cs: ConfigState
    var cfg: CollectorConfig
    var col: ArcPointer[Collector]
    var agents: List[OpampAgent]
    var start_ns: UInt64
    var reloads: Int

    def __init__(
        out self,
        var cs: ConfigState,
        var cfg: CollectorConfig,
        var col: ArcPointer[Collector],
    ):
        self.cs = cs^
        self.cfg = cfg^
        self.col = col^
        self.agents = List[OpampAgent]()
        self.start_ns = unix_nanos()
        self.reloads = 0

    def _report(mut self):
        """Push current health and effective config to the agent."""
        if len(self.agents) == 0:
            return
        self.agents[0].set_health(health_for(self.cfg, self.start_ns))
        try:
            self.agents[0].set_effective_config(self.cs.effective())
        except:
            pass

    def _switch(mut self, text: String) -> String:
        """Replace the running collector with one built from `text`. Returns ""
        on success, else the error (the previous collector is running again)."""
        var bad = validate_text(text)
        if bad != "":
            return bad
        var new_cfg: CollectorConfig
        try:
            new_cfg = parse_config(text)
        except e:
            return String(e)
        var old_cfg = self.cfg.copy()
        try:
            self.col[].shutdown()
        except e:
            _log("error while draining the previous pipelines: " + String(e))
        var err = String("")
        try:
            var fresh = ArcPointer(Collector.build(new_cfg))
            try:
                fresh[].start(mono_ms())
                fresh[].ran = True
            except e:
                try:
                    fresh[].shutdown()
                except:
                    pass
                raise e^
            self.col = fresh^
            self.cfg = new_cfg^
            self.reloads += 1
            return String("")
        except e:
            err = String(e)
        # rollback: bring the previous configuration back
        try:
            var back = ArcPointer(Collector.build(old_cfg))
            back[].start(mono_ms())
            back[].ran = True
            self.col = back^
        except e2:
            err += (
                " (and the previous configuration could not be restarted: "
                + String(e2)
                + ")"
            )
        return err

    def apply_remote(mut self, rc: RemoteConfig):
        self.agents[0].set_remote_status(rc.hash, RCS_APPLYING, "")
        self.agents[0].flush(mono_ms())
        var text = String("")
        var remote = Node(Node.MAP)
        var err = String("")
        try:
            remote = remote_to_node(rc)
            text = self.cs.compose_with(self.cs.base_text, remote)
        except e:
            err = String(e)
        if err == "":
            err = self._switch(text)
        if err == "":
            self.cs.remote = remote^
            self.cs.have_remote = True
            try:
                self.cs.persist(rc.hash)
            except e:
                _log("cannot persist the remote config: " + String(e))
            _log("remote config " + hex_of(rc.hash) + " applied")
            self._report()
            self.agents[0].set_remote_status(rc.hash, RCS_APPLIED, "")
        else:
            _log("remote config " + hex_of(rc.hash) + " rejected: " + err)
            self.agents[0].set_remote_status(rc.hash, RCS_FAILED, err)
        self.agents[0].flush(mono_ms())

    def reload_file(mut self):
        """SIGHUP: re-read the base config file and apply base + remote."""
        var text = read_file(self.cs.base_path)
        if text.strip() == "":
            _log(
                "SIGHUP: cannot read "
                + self.cs.base_path
                + "; keeping the running configuration"
            )
            return
        var eff = String("")
        try:
            eff = self.cs.compose_with(text, self.cs.remote)
        except e:
            print(
                "error: reload of "
                + self.cs.base_path
                + " failed: "
                + String(e)
                + "; keeping the running configuration"
            )
            return
        var err = self._switch(eff)
        if err != "":
            print(
                "error: reload of "
                + self.cs.base_path
                + " failed: "
                + err
                + "; keeping the running configuration"
            )
            return
        self.cs.base_text = text
        print("reloaded " + self.cs.base_path)
        self._report()
        if len(self.agents) > 0:
            self.agents[0].flush(mono_ms())


def run_managed(
    config_path: String, base_text: String, once: Bool, stop_fd: Int, hup_fd: Int
) raises -> ArcPointer[Collector]:
    """Run the collector built from `base_text` until `stop_fd` is readable
    (or, with `once`, every finite receiver is exhausted); SIGHUP (`hup_fd`)
    reloads the file; the opamp extension, when configured, reports and
    applies remote configuration. Returns the last collector (for --stats)."""
    var base_cfg = parse_config(base_text)
    var settings = opamp_settings_of(base_cfg)
    var state_dir = settings[0].state_dir if len(settings) > 0 else String("")
    var cs = ConfigState(config_path, base_text, state_dir)
    var restored = List[UInt8]()
    var text = base_text
    if len(settings) > 0 and settings[0].accepts_remote_config:
        restored = cs.load_persisted()
        if len(restored) > 0:
            try:
                var t = cs.effective()
                var bad = validate_text(t)
                if bad == "":
                    text = t
                else:
                    _log("persisted remote config ignored: " + bad)
                    cs.remote = Node(Node.MAP)
                    cs.have_remote = False
                    restored = List[UInt8]()
            except e:
                _log("persisted remote config ignored: " + String(e))
                cs.remote = Node(Node.MAP)
                restored = List[UInt8]()
    var cfg = parse_config(text)
    var col = ArcPointer(Collector.build(cfg))
    var m = Managed(cs^, cfg^, col^)
    if len(settings) > 0:
        m.agents.append(OpampAgent(settings[0].copy()))
        if len(restored) > 0:
            m.agents[0].set_remote_status(restored, RCS_APPLIED, "")
            m.agents[0].rcs_dirty = False
    m.col[].start(mono_ms())
    m.col[].ran = True
    m._report()
    try:
        while True:
            var now = mono_ms()
            var to = 100
            var d = m.col[].next_deadline()
            if len(m.agents) > 0:
                var ad = m.agents[0].next_deadline()
                if ad >= 0 and (d < 0 or ad < d):
                    d = ad
            if d >= 0 and d - now < to:
                to = d - now if d > now else 0
            var fds = List[PollFd]()
            if stop_fd >= 0:
                fds.append(PollFd(stop_fd, 1))
            if hup_fd >= 0:
                fds.append(PollFd(hup_fd, 1))
            m.col[].collect_fds(fds)
            if len(m.agents) > 0:
                m.agents[0].fds(fds)
            var buffered = len(m.agents) > 0 and m.agents[0].has_buffered()
            if len(fds) == 0:
                if to > 0:
                    _ = external_call["usleep", Int32](UInt32(to * 1000))
            else:
                _ = poll_fds(fds, 0 if buffered else to)
            if stop_fd >= 0 and ready_events(fds, stop_fd) != 0:
                break
            if hup_fd >= 0 and ready_events(fds, hup_fd) != 0:
                var drain = Buf(64)
                _ = external_call["recv", Int](
                    Int32(hup_fd), drain.addr(), 64, Int32(0)
                )
                _ = drain.get(
                    0
                )  # keepalive: `drain` would be freed before recv wrote into it
                m.reload_file()
                continue
            m.col[].service_ready(fds)
            if len(m.agents) > 0:
                m.agents[0].service(fds, mono_ms())
                m.agents[0].tick(mono_ms())
                while m.agents[0].has_remote():
                    m.apply_remote(m.agents[0].pop_remote())
            if once and m.col[].all_finished():
                m.col[].tick(mono_ms())
                break
    except e:
        try:
            m.col[].shutdown()
        except:
            pass
        if len(m.agents) > 0:
            m.agents[0].shutdown()
        raise e^
    if len(m.agents) > 0:
        m.agents[0].shutdown()
    m.col[].shutdown()
    return m.col.copy()
