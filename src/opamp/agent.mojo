"""OpAMP agent: the `opamp` extension (OPAMP-010..).

Connects to an OpAMP server over WebSocket (`ws://`, `wss://`) or plain HTTP
polling (`http://`, `https://`), chosen by the endpoint scheme, and reports
AgentDescription, capabilities, health, effective config and remote config
status. A received AgentRemoteConfig is queued for the caller (`pop_remote`),
which merges, validates and applies it and then calls `report_remote_status`.

Everything runs on the collector's poll loop: `fds` / `service` / `tick`.
Connecting, handshakes and HTTP exchanges block for at most the connection
timeout (5 s); reads on an established WebSocket are poll-driven. A lost
connection is retried with exponential backoff (1 s doubling to 60 s, with
jitter, both configurable)."""

from std.ffi import external_call
from std.sys import CompilationTarget

from mojo_otel.mem import Buf
from mojo_otel.collector.yaml import Node
from mojo_otel.http.client import HttpClient
from mojo_otel.opamp.proto import (
    AgentConfigFile,
    AgentDescription,
    AgentToServer,
    AnyValue,
    CAP_ACCEPTS_REMOTE_CONFIG,
    CAP_REPORTS_EFFECTIVE_CONFIG,
    CAP_REPORTS_HEALTH,
    CAP_REPORTS_HEARTBEAT,
    CAP_REPORTS_REMOTE_CONFIG,
    CAP_REPORTS_STATUS,
    ComponentHealth,
    ERR_UNAVAILABLE,
    KeyValue,
    RCS_APPLIED,
    RCS_FAILED,
    RemoteConfigStatus,
    S2A_REPORT_FULL_STATE,
    ServerToAgent,
)
from mojo_otel.opamp.state import (
    load_or_create_uid,
    parse_uuid,
    random_bytes,
    save_uid,
    unix_nanos,
    uuid_string,
)
from mojo_otel.opamp.ws import Endpoint, WsClient
from mojo_otel.server.sock import PollFd, ready_events

comptime SERVICE_NAME = "mojo-otelcol"
comptime SERVICE_VERSION = "0.1.0"


def same_bytes(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _check_keys(n: Node, allowed: String, context: String) raises:
    """Reject unknown keys (typos) in a settings map. `allowed` is space separated."""
    if n.kind != Node.MAP:
        return
    var ok = allowed.split(" ")
    for i in range(len(n.keys)):
        var found = False
        for k in range(len(ok)):
            if String(ok[k]) == n.keys[i]:
                found = True
        if not found:
            raise Error(
                context + ": unknown key '" + n.keys[i] + "' (allowed: " + allowed + ")"
            )


struct OpampSettings(Copyable, Movable):
    var endpoint: String
    var headers: List[String]  # "name: value"
    var insecure_skip_verify: Bool
    var ca_file: String
    var polling_ms: Int
    var heartbeat_ms: Int
    var instance_uid: String  # configured override; "" = persisted / generated
    var state_dir: String
    var reports_effective_config: Bool
    var reports_health: Bool
    var accepts_remote_config: Bool
    var reports_remote_config: Bool
    var reports_heartbeat: Bool
    var identifying: List[KeyValue]
    var non_identifying: List[KeyValue]
    var backoff_initial_ms: Int
    var backoff_max_ms: Int

    def __init__(out self):
        self.endpoint = String("")
        self.headers = List[String]()
        self.insecure_skip_verify = False
        self.ca_file = String("")
        self.polling_ms = 30000
        self.heartbeat_ms = 30000
        self.instance_uid = String("")
        self.state_dir = String("mojo-otelcol-state")
        self.reports_effective_config = True
        self.reports_health = True
        self.accepts_remote_config = False
        self.reports_remote_config = False
        self.reports_heartbeat = True
        self.identifying = List[KeyValue]()
        self.non_identifying = List[KeyValue]()
        self.backoff_initial_ms = 1000
        self.backoff_max_ms = 60000

    @staticmethod
    def from_config(n: Node) raises -> OpampSettings:
        var s = OpampSettings()
        _check_keys(
            n,
            (
                "server instance_uid capabilities agent_description state_dir"
                " heartbeat_interval backoff"
            ),
            "opamp",
        )
        var server = n.get("server")
        if server.kind != Node.MAP:
            raise Error(
                "opamp: 'server' is required (server: {ws|http: {endpoint: ...}})"
            )
        _check_keys(
            server, "ws http endpoint headers tls polling_interval", "opamp.server"
        )
        var t = server.copy()
        if server.has("ws") and server.has("http"):
            raise Error("opamp.server: set either 'ws' or 'http', not both")
        if server.has("ws"):
            t = server.get("ws")
        elif server.has("http"):
            t = server.get("http")
        if t.kind != Node.MAP:
            raise Error("opamp.server: 'ws' / 'http' must be a map with an 'endpoint'")
        _check_keys(t, "endpoint headers tls polling_interval", "opamp.server")
        s.endpoint = t.str_("endpoint")
        if s.endpoint == "":
            raise Error("opamp.server: 'endpoint' is required")
        _ = Endpoint(s.endpoint)  # scheme / host / port check
        var hd = t.get("headers")
        if hd.kind == Node.MAP:
            for i in range(len(hd.keys)):
                s.headers.append(hd.keys[i] + ": " + hd.at(i).text)
        elif hd.kind != Node.NULL:
            raise Error("opamp.server.headers must be a map of header names to values")
        var tls = t.get("tls")
        if tls.kind == Node.MAP:
            _check_keys(
                tls, "insecure insecure_skip_verify ca_file", "opamp.server.tls"
            )
            # SEC-060: `insecure` alone must NOT disable certificate checks (it
            # meant exactly that here before); only insecure_skip_verify does,
            # as in the real collector's configtls.
            s.insecure_skip_verify = tls.bool_("insecure_skip_verify", False)
            s.ca_file = tls.str_("ca_file")
        s.polling_ms = t.dur_ms("polling_interval", 30000)
        if s.polling_ms <= 0:
            raise Error("opamp.server.polling_interval must be positive")
        s.heartbeat_ms = n.dur_ms("heartbeat_interval", 30000)
        if s.heartbeat_ms <= 0:
            raise Error("opamp.heartbeat_interval must be positive")
        s.instance_uid = n.str_("instance_uid")
        if s.instance_uid != "":
            _ = parse_uuid(s.instance_uid)
        s.state_dir = n.str_("state_dir", s.state_dir)
        var caps = n.get("capabilities")
        if caps.kind == Node.MAP:
            _check_keys(
                caps,
                (
                    "reports_effective_config reports_health accepts_remote_config"
                    " reports_remote_config reports_heartbeat"
                ),
                "opamp.capabilities",
            )
        s.reports_effective_config = caps.bool_("reports_effective_config", True)
        s.reports_health = caps.bool_("reports_health", True)
        s.accepts_remote_config = caps.bool_("accepts_remote_config", False)
        s.reports_remote_config = caps.bool_("reports_remote_config", False)
        s.reports_heartbeat = caps.bool_("reports_heartbeat", True)
        var ad = n.get("agent_description")
        if ad.kind == Node.MAP:
            _check_keys(
                ad,
                "identifying_attributes non_identifying_attributes",
                "opamp.agent_description",
            )
            var ia = ad.get("identifying_attributes")
            for i in range(len(ia.keys)):
                s.identifying.append(KeyValue.str(ia.keys[i], ia.at(i).text))
            var na = ad.get("non_identifying_attributes")
            for i in range(len(na.keys)):
                s.non_identifying.append(KeyValue.str(na.keys[i], na.at(i).text))
        var bo = n.get("backoff")
        if bo.kind == Node.MAP:
            _check_keys(bo, "initial_interval max_interval", "opamp.backoff")
            s.backoff_initial_ms = bo.dur_ms("initial_interval", 1000)
            s.backoff_max_ms = bo.dur_ms("max_interval", 60000)
            if s.backoff_initial_ms <= 0 or s.backoff_max_ms < s.backoff_initial_ms:
                raise Error("opamp.backoff: need 0 < initial_interval <= max_interval")
        return s^

    def capabilities(self) -> UInt64:
        var c = CAP_REPORTS_STATUS
        if self.reports_effective_config:
            c |= CAP_REPORTS_EFFECTIVE_CONFIG
        if self.reports_health:
            c |= CAP_REPORTS_HEALTH
        if self.accepts_remote_config:
            c |= CAP_ACCEPTS_REMOTE_CONFIG
        if self.reports_remote_config:
            c |= CAP_REPORTS_REMOTE_CONFIG
        if self.reports_heartbeat:
            c |= CAP_REPORTS_HEARTBEAT
        return UInt64(c)


def _read_one_line(path: String) -> String:
    try:
        with open(path, "r") as f:
            return String(f.read().strip())
    except:
        return String("")


def os_description() -> String:
    """`PRETTY_NAME` of /etc/os-release (like the contrib collector's resource detection), or ''.
    """
    comptime if CompilationTarget.is_macos():
        var out = Buf(64)
        var ln = Buf(8)
        ln.set_int(0, 63)
        var key = String("kern.osproductversion")
        var rc = Int(
            external_call["sysctlbyname", Int32](
                Int(key.as_c_string_span().ptr()), out.addr(), ln.addr(), Int(0), Int(0)
            )
        )
        _ = ln.get(0)  # keepalive: C writes through these pointers
        _ = out.get(0)
        if rc == 0:
            var vb = List[UInt8]()
            for i in range(63):
                var c = out.get(i)
                if c == 0:
                    break
                vb.append(c)
            _ = key.byte_length()
            return "macOS " + String(from_utf8_lossy=Span(vb))
        return String("macOS")
    try:
        with open("/etc/os-release", "r") as f:
            for line in f.read().split("\n"):
                var l = String(line)
                if l.startswith("PRETTY_NAME="):
                    var v = String(l[byte=12:])
                    if v.startswith('"') and v.endswith('"') and v.byte_length() >= 2:
                        var inner = String(v[byte = 1 : v.byte_length() - 1])
                        v = inner
                    return v
    except:
        pass
    return String("")


def hostname() -> String:
    var h = _read_one_line("/proc/sys/kernel/hostname")
    if h != "":
        return h
    var hb = Buf(256)
    if external_call["gethostname", Int32](hb.addr(), Int(255)) == 0:
        var hs = List[UInt8]()
        for i in range(255):
            var c = hb.get(i)
            if c == 0:
                break
            hs.append(c)
        if len(hs) > 0:
            return String(from_utf8_lossy=Span(hs))
    return _read_one_line("/etc/hostname")


def build_description(s: OpampSettings, uid: List[UInt8]) -> AgentDescription:
    """Like the contrib opamp extension: service.name / service.version /
    service.instance.id identify the agent; os and host attributes describe it."""
    var d = AgentDescription()
    d.identifying.append(KeyValue.str("service.name", SERVICE_NAME))
    d.identifying.append(KeyValue.str("service.version", SERVICE_VERSION))
    d.identifying.append(KeyValue.str("service.instance.id", uuid_string(uid)))
    comptime ostype = "darwin" if CompilationTarget.is_macos() else "linux"
    d.non_identifying.append(KeyValue.str("os.type", ostype))
    var od = os_description()
    if od != "":
        d.non_identifying.append(KeyValue.str("os.description", od))
    var h = hostname()
    if h != "":
        d.non_identifying.append(KeyValue.str("host.name", h))
    d.non_identifying.append(
        KeyValue.str("host.arch", "amd64" if CompilationTarget.is_x86() else "arm64")
    )
    for i in range(len(s.identifying)):
        _set_attr(d.identifying, s.identifying[i])
    for i in range(len(s.non_identifying)):
        _set_attr(d.non_identifying, s.non_identifying[i])
    return d^


def _set_attr(mut attrs: List[KeyValue], kv: KeyValue):
    for i in range(len(attrs)):
        if attrs[i].key == kv.key:
            attrs[i] = kv.copy()
            return
    attrs.append(kv.copy())


struct RemoteConfig(Copyable, Movable):
    var hash: List[UInt8]
    var files: List[AgentConfigFile]

    def __init__(out self):
        self.hash = List[UInt8]()
        self.files = List[AgentConfigFile]()


struct OpampAgent(Movable):
    var s: OpampSettings
    var ep: Endpoint
    var uid: List[UInt8]
    var seq: UInt64
    var ws: List[WsClient]
    var http: List[HttpClient]
    var connected: Bool
    var need_full: Bool
    var next_attempt_ms: Int
    var backoff_ms: Int
    var next_poll_ms: Int
    var last_send_ms: Int
    var description: AgentDescription
    var has_health: Bool
    var health: ComponentHealth
    var health_dirty: Bool
    var eff_text: String
    var has_eff: Bool
    var eff_dirty: Bool
    var rcs: RemoteConfigStatus
    var rcs_dirty: Bool
    var inbox: List[RemoteConfig]
    var server_caps: UInt64
    var connects: Int  # successful connections (observable in tests)
    var sent: Int  # AgentToServer messages sent
    var received: Int  # ServerToAgent messages received
    var closing: Bool

    def __init__(out self, var settings: OpampSettings) raises:
        self.ep = Endpoint(settings.endpoint)
        if settings.instance_uid != "":
            self.uid = parse_uuid(settings.instance_uid)
        else:
            self.uid = load_or_create_uid(settings.state_dir)
        self.description = build_description(settings, self.uid)
        self.s = settings^
        self.seq = 0
        self.ws = List[WsClient]()
        self.http = List[HttpClient]()
        self.connected = False
        self.need_full = True
        self.next_attempt_ms = 0
        self.backoff_ms = self.s.backoff_initial_ms
        self.next_poll_ms = 0
        self.last_send_ms = 0
        self.has_health = False
        self.health = ComponentHealth()
        self.health_dirty = False
        self.eff_text = String("")
        self.has_eff = False
        self.eff_dirty = False
        self.rcs = RemoteConfigStatus()
        self.rcs_dirty = False
        self.inbox = List[RemoteConfig]()
        self.server_caps = 0
        self.connects = 0
        self.sent = 0
        self.received = 0
        self.closing = False

    # ---- state reported by the collector ----
    def set_health(mut self, var h: ComponentHealth):
        if not self.s.reports_health:
            return
        if self.has_health and same_bytes(self.health.encode(), h.encode()):
            return
        self.health = h^
        self.has_health = True
        self.health_dirty = True

    def set_effective_config(mut self, text: String):
        if not self.s.reports_effective_config:
            return
        if self.has_eff and self.eff_text == text:
            return
        self.eff_text = text
        self.has_eff = True
        self.eff_dirty = True

    def set_remote_status(mut self, hash: List[UInt8], status: Int, error: String):
        """Record the outcome (APPLYING / APPLIED / FAILED) of a remote config."""
        self.rcs.last_hash = hash.copy()
        self.rcs.status = status
        self.rcs.error_message = error
        self.rcs_dirty = True

    def last_remote_hash(self) -> List[UInt8]:
        return self.rcs.last_hash.copy()

    # ---- events for the collector ----
    def has_remote(self) -> Bool:
        return len(self.inbox) > 0

    def pop_remote(mut self) -> RemoteConfig:
        return self.inbox.pop(0)

    # ---- loop integration ----
    def fds(mut self, mut out: List[PollFd]):
        if len(self.ws) > 0 and self.connected:
            out.append(PollFd(self.ws[0].fd(), 1))

    def has_buffered(mut self) -> Bool:
        return len(self.ws) > 0 and self.connected and self.ws[0].has_buffered()

    def next_deadline(self) -> Int:
        """Earliest time this agent wants to run (monotonic ms), or -1."""
        if self.closing:
            return -1
        if not self.connected:
            return self.next_attempt_ms
        if self.ep.is_ws():
            return (
                self.last_send_ms
                + self.s.heartbeat_ms if self.s.reports_heartbeat else -1
            )
        return self.next_poll_ms

    def service(mut self, ready: List[PollFd], now: Int):
        if len(self.ws) > 0 and self.connected:
            if ready_events(ready, self.ws[0].fd()) != 0 or self.ws[0].has_buffered():
                var msgs = List[List[UInt8]]()
                try:
                    self.ws[0].read_messages(msgs)
                except e:
                    self._drop("read failed: " + String(e), now)
                for i in range(len(msgs)):
                    self._on_message(msgs[i], now)
                if len(self.ws) > 0 and self.ws[0].closed:
                    self._drop("server closed the connection", now)
                self.flush(now)

    def tick(mut self, now: Int):
        if self.closing:
            return
        if not self.connected:
            if now >= self.next_attempt_ms:
                self._connect(now)
            return
        if self.ep.is_ws():
            if (
                self.s.reports_heartbeat
                and now - self.last_send_ms >= self.s.heartbeat_ms
            ):
                self._send(now)
        elif now >= self.next_poll_ms:
            self._send(now)
        self.flush(now)

    def flush(mut self, now: Int):
        """Send pending changes (and a full report when asked) right away."""
        if not self.connected:
            return
        var rounds = 0
        while self.connected and rounds < 4 and self._pending():
            self._send(now)
            rounds += 1

    def _pending(self) -> Bool:
        return self.need_full or self.health_dirty or self.eff_dirty or self.rcs_dirty

    def shutdown(mut self):
        """AgentDisconnect (spec: sent before closing) and close."""
        if self.closing:
            return
        self.closing = True
        if self.connected:
            var m = AgentToServer()
            m.instance_uid = self.uid.copy()
            m.sequence_num = self.seq
            self.seq += 1
            m.capabilities = self.s.capabilities()
            m.has_disconnect = True
            if self.s.reports_health and self.has_health:
                m.has_health = True
                m.health = self.health.copy()
                m.health.healthy = False
                m.health.status = "StatusStopping"
                m.health.status_time_unix_nano = unix_nanos()
            if len(self.ws) > 0:
                try:
                    self.ws[0].send_message(Span(m.encode()))
                except:
                    pass
            elif len(self.http) > 0:
                try:
                    _ = self.http[0].post(
                        self.s.endpoint,
                        Span(m.encode()),
                        "application/x-protobuf",
                        self._http_headers(),
                    )
                except:
                    pass
        self._close_transport()

    # ---- internals ----
    def _log(self, msg: String):
        print("opamp: " + msg)

    def _http_headers(self) -> List[String]:
        var h = self.s.headers.copy()
        h.append("Opamp-Instance-Uid: " + uuid_string(self.uid))
        return h^

    def _close_transport(mut self):
        if len(self.ws) > 0:
            self.ws[0].close()
            self.ws.clear()
        if len(self.http) > 0:
            self.http[0].close()
            self.http.clear()
        self.connected = False

    def _jittered(self, ms: Int) -> Int:
        var j = Int(random_bytes(1)[0])
        return ms + (ms * j) // 1024  # up to +25%

    def _drop(mut self, why: String, now: Int, retry_ms: Int = -1):
        self._log(
            "connection lost ("
            + why
            + "); retrying in "
            + String(self.backoff_ms)
            + " ms"
        )
        self._close_transport()
        self.need_full = True
        var wait = retry_ms if retry_ms > 0 else self._jittered(self.backoff_ms)
        self.next_attempt_ms = now + wait
        self.backoff_ms = min(self.backoff_ms * 2, self.s.backoff_max_ms)

    def _connect(mut self, now: Int):
        try:
            if self.ep.is_ws():
                self.ws.append(
                    WsClient(
                        self.ep,
                        self.s.headers,
                        not self.s.insecure_skip_verify,
                        self.s.ca_file,
                        5,
                    )
                )
            else:
                self.http.append(
                    HttpClient(
                        not self.s.insecure_skip_verify,
                        self.s.ca_file,
                        5,
                        True,
                        "",
                        False,
                    )
                )
        except e:
            self.next_attempt_ms = now + self._jittered(self.backoff_ms)
            self._log(
                "cannot connect to "
                + self.s.endpoint
                + ": "
                + String(e)
                + "; retrying in "
                + String(self.backoff_ms)
                + " ms"
            )
            self.backoff_ms = min(self.backoff_ms * 2, self.s.backoff_max_ms)
            return
        self.connected = True
        self.connects += 1
        self.backoff_ms = self.s.backoff_initial_ms
        self.need_full = True
        self.next_poll_ms = now
        self._log("connected to " + self.s.endpoint)
        self._send(now)
        self.flush(now)

    def _build(mut self) -> AgentToServer:
        var m = AgentToServer()
        m.instance_uid = self.uid.copy()
        m.sequence_num = self.seq  # starts at 0 (omitted on the wire), like opamp-go
        self.seq += 1
        m.capabilities = self.s.capabilities()
        var full = self.need_full
        if full:
            m.has_description = True
            m.description = self.description.copy()
        if (full or self.health_dirty) and self.has_health:
            m.has_health = True
            m.health = self.health.copy()
        if (full or self.eff_dirty) and self.has_eff:
            m.has_effective_config = True
            m.effective_config.append(
                AgentConfigFile("", List[UInt8](self.eff_text.as_bytes()), "text/yaml")
            )
        if full or (self.rcs_dirty and self.rcs.status != 0):
            # a full report always carries the (possibly empty) status, as opamp-go does
            m.has_remote_config_status = True
            m.remote_config_status = self.rcs.copy()
        self.need_full = False
        self.health_dirty = False
        self.eff_dirty = False
        self.rcs_dirty = False
        return m^

    def _send(mut self, now: Int):
        if not self.connected:
            return
        var m = self._build()
        var body = m.encode()
        self.last_send_ms = now
        self.sent += 1
        if self.ep.is_ws():
            try:
                self.ws[0].send_message(Span(body))
            except e:
                self._drop("send failed: " + String(e), now)
            return
        self.next_poll_ms = now + self.s.polling_ms
        try:
            var r = self.http[0].post(
                self.s.endpoint,
                Span(body),
                "application/x-protobuf",
                self._http_headers(),
            )
            if r.status != 200:
                var wait = -1
                var ra = r.header("retry-after")
                if ra != "":
                    try:
                        wait = Int(atol(ra)) * 1000
                    except:
                        wait = -1
                self.need_full = True
                self._drop("HTTP " + String(r.status), now, wait)
                return
            self._on_message(r.body, now)
        except e:
            self._drop("request failed: " + String(e), now)

    def _on_message(mut self, data: List[UInt8], now: Int):
        var s: ServerToAgent
        try:
            s = ServerToAgent.decode(Span(data))
        except e:
            self._log("ignoring undecodable ServerToAgent: " + String(e))
            return
        self.received += 1
        if s.capabilities != 0:
            self.server_caps = s.capabilities
        if s.has_error:
            self._log("server error " + String(s.error_type) + ": " + s.error_message)
            if s.error_type == ERR_UNAVAILABLE:
                var wait = Int(s.retry_after_ns // 1000000) if s.has_retry_info else -1
                self.need_full = True
                self._drop("server unavailable", now, wait if wait > 0 else -1)
                return
        if s.has_agent_identification and len(s.new_instance_uid) == 16:
            self.uid = s.new_instance_uid.copy()
            self.description = build_description(self.s, self.uid)
            try:
                save_uid(self.s.state_dir, self.uid)
            except e:
                self._log("cannot persist the new instance uid: " + String(e))
            self.need_full = True
        if (s.flags & UInt64(S2A_REPORT_FULL_STATE)) != 0:
            self.need_full = True
        if s.has_remote_config:
            if not self.s.accepts_remote_config:
                self._log("ignoring remote config (accepts_remote_config is off)")
            elif (
                len(s.remote_hash) > 0
                and same_bytes(s.remote_hash, self.rcs.last_hash)
                and (self.rcs.status == RCS_APPLIED or self.rcs.status == RCS_FAILED)
            ):
                pass  # already processed this exact config
            else:
                var dup = False
                for i in range(len(self.inbox)):
                    if same_bytes(self.inbox[i].hash, s.remote_hash):
                        dup = True
                if not dup:
                    var rc = RemoteConfig()
                    rc.hash = s.remote_hash.copy()
                    rc.files = s.remote_files.copy()
                    self.inbox.append(rc^)
