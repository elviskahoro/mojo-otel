"""OpAMP protobuf messages (opamp.proto, opamp-spec): AgentToServer and
ServerToAgent with the sub-messages an agent needs (OPAMP-001..009).

Encoders follow proto3 rules and match Python protobuf byte for byte (fields in
field-number order; zero scalars omitted; sub-messages written when present;
map entries always carry key and value). Decoders skip unknown fields and
messages this agent ignores (PackagesAvailable, ConnectionSettingsOffers
contents, PackageStatuses, CustomMessage, AvailableComponents) without
failing."""

from std.memory import ArcPointer, bitcast

from mojo_otel.proto.wire import (
    Reader,
    WT_I64,
    WT_LEN,
    WT_VARINT,
    bytes_to_string,
    put_bytes_field,
    put_message_field,
    put_string_field,
    put_tag,
    put_varint,
)

# AgentCapabilities
comptime CAP_REPORTS_STATUS = 0x1
comptime CAP_ACCEPTS_REMOTE_CONFIG = 0x2
comptime CAP_REPORTS_EFFECTIVE_CONFIG = 0x4
comptime CAP_ACCEPTS_PACKAGES = 0x8
comptime CAP_REPORTS_PACKAGE_STATUSES = 0x10
comptime CAP_REPORTS_OWN_TRACES = 0x20
comptime CAP_REPORTS_OWN_METRICS = 0x40
comptime CAP_REPORTS_OWN_LOGS = 0x80
comptime CAP_ACCEPTS_OPAMP_CONNECTION_SETTINGS = 0x100
comptime CAP_ACCEPTS_OTHER_CONNECTION_SETTINGS = 0x200
comptime CAP_ACCEPTS_RESTART_COMMAND = 0x400
comptime CAP_REPORTS_HEALTH = 0x800
comptime CAP_REPORTS_REMOTE_CONFIG = 0x1000
comptime CAP_REPORTS_HEARTBEAT = 0x2000
comptime CAP_REPORTS_AVAILABLE_COMPONENTS = 0x4000
comptime CAP_REPORTS_CONNECTION_SETTINGS_STATUS = 0x8000

# ServerCapabilities
comptime SRV_ACCEPTS_STATUS = 0x1
comptime SRV_OFFERS_REMOTE_CONFIG = 0x2
comptime SRV_ACCEPTS_EFFECTIVE_CONFIG = 0x4

# ServerToAgentFlags / AgentToServerFlags
comptime S2A_REPORT_FULL_STATE = 0x1
comptime S2A_REPORT_AVAILABLE_COMPONENTS = 0x2
comptime A2S_REQUEST_INSTANCE_UID = 0x1

# RemoteConfigStatuses
comptime RCS_UNSET = 0
comptime RCS_APPLIED = 1
comptime RCS_APPLYING = 2
comptime RCS_FAILED = 3

# ServerErrorResponseType
comptime ERR_UNKNOWN = 0
comptime ERR_BAD_REQUEST = 1
comptime ERR_UNAVAILABLE = 2

# CommandType
comptime CMD_RESTART = 0


def put_u64(mut buf: List[UInt8], field: Int, v: UInt64):
    """uint64 / bool / enum field: omitted when zero."""
    if v == 0:
        return
    put_tag(buf, field, WT_VARINT)
    put_varint(buf, v)


def put_fixed64_field(mut buf: List[UInt8], field: Int, v: UInt64):
    if v == 0:
        return
    put_tag(buf, field, WT_I64)
    for i in range(8):
        buf.append(UInt8((v >> UInt64(8 * i)) & 0xFF))


def _read_fixed64(mut r: Reader) raises -> UInt64:
    if r.pos + 8 > len(r.data):
        raise Error("proto: truncated fixed64")
    var v = UInt64(0)
    for i in range(8):
        v |= UInt64(r.data[r.pos + i]) << UInt64(8 * i)
    r.pos += 8
    return v


def _map_entry(key: String, value: List[UInt8]) -> List[UInt8]:
    """A map<string, message> entry: key and value are always written."""
    var e = List[UInt8]()
    put_tag(e, 1, WT_LEN)
    put_varint(e, UInt64(key.byte_length()))
    for b in key.as_bytes():
        e.append(b)
    put_message_field(e, 2, value)
    return e^


# ---------------------------------------------------------------- AnyValue


struct AnyValue(Copyable, Movable):
    comptime NONE = 0
    comptime STRING = 1
    comptime BOOL = 2
    comptime INT = 3
    comptime DOUBLE = 4
    comptime BYTES = 7
    var kind: Int
    var s: String
    var i: Int64
    var d: Float64
    var b: List[UInt8]

    def __init__(out self):
        self.kind = 0
        self.s = String("")
        self.i = 0
        self.d = 0.0
        self.b = List[UInt8]()

    @staticmethod
    def of_string(s: String) -> AnyValue:
        var v = AnyValue()
        v.kind = Self.STRING
        v.s = s
        return v^

    @staticmethod
    def of_bool(x: Bool) -> AnyValue:
        var v = AnyValue()
        v.kind = Self.BOOL
        v.i = 1 if x else 0
        return v^

    @staticmethod
    def of_int(x: Int64) -> AnyValue:
        var v = AnyValue()
        v.kind = Self.INT
        v.i = x
        return v^

    @staticmethod
    def of_double(x: Float64) -> AnyValue:
        var v = AnyValue()
        v.kind = Self.DOUBLE
        v.d = x
        return v^

    def encode(self) -> List[UInt8]:
        """oneof: the selected member is always written, even when zero."""
        var o = List[UInt8]()
        if self.kind == Self.STRING:
            put_tag(o, 1, WT_LEN)
            put_varint(o, UInt64(self.s.byte_length()))
            for c in self.s.as_bytes():
                o.append(c)
        elif self.kind == Self.BOOL:
            put_tag(o, 2, WT_VARINT)
            put_varint(o, UInt64(self.i))
        elif self.kind == Self.INT:
            put_tag(o, 3, WT_VARINT)
            put_varint(o, self.i.cast[DType.uint64]())
        elif self.kind == Self.DOUBLE:
            put_tag(o, 4, WT_I64)
            var bits = bitcast[DType.uint64](self.d)
            for k in range(8):
                o.append(UInt8((bits >> UInt64(8 * k)) & 0xFF))
        elif self.kind == Self.BYTES:
            put_tag(o, 7, WT_LEN)
            put_varint(o, UInt64(len(self.b)))
            for c in self.b:
                o.append(c)
        return o^

    @staticmethod
    def decode(data: Span[UInt8, _]) raises -> AnyValue:
        var r = Reader(data)
        var v = AnyValue()
        var f = 0
        var w = 0
        while not r.at_end():
            r.read_tag(f, w)
            if f == 1 and w == WT_LEN:
                v.kind = Self.STRING
                v.s = bytes_to_string(r.read_len_bytes())
            elif f == 2 and w == WT_VARINT:
                v.kind = Self.BOOL
                v.i = 1 if r.read_varint() != 0 else 0
            elif f == 3 and w == WT_VARINT:
                v.kind = Self.INT
                v.i = r.read_varint().cast[DType.int64]()
            elif f == 4 and w == WT_I64:
                v.kind = Self.DOUBLE
                v.d = bitcast[DType.float64](_read_fixed64(r))
            elif f == 7 and w == WT_LEN:
                v.kind = Self.BYTES
                v.b = r.read_len_bytes()
            else:
                r.skip(w)  # array / kvlist values: not used by this agent
        return v^


struct KeyValue(Copyable, Movable):
    var key: String
    var value: AnyValue

    def __init__(out self, key: String, var value: AnyValue):
        self.key = key
        self.value = value^

    @staticmethod
    def str(key: String, value: String) -> KeyValue:
        return KeyValue(key, AnyValue.of_string(value))

    def encode(self) -> List[UInt8]:
        var o = List[UInt8]()
        put_string_field(o, 1, self.key)
        put_message_field(o, 2, self.value.encode())
        return o^

    @staticmethod
    def decode(data: Span[UInt8, _]) raises -> KeyValue:
        var r = Reader(data)
        var key = String("")
        var val = AnyValue()
        var f = 0
        var w = 0
        while not r.at_end():
            r.read_tag(f, w)
            if f == 1 and w == WT_LEN:
                key = bytes_to_string(r.read_len_bytes())
            elif f == 2 and w == WT_LEN:
                val = AnyValue.decode(r.read_len_bytes())
            else:
                r.skip(w)
        return KeyValue(key, val^)


def _put_kvs(mut o: List[UInt8], field: Int, kvs: List[KeyValue]):
    for i in range(len(kvs)):
        put_message_field(o, field, kvs[i].encode())


# ------------------------------------------------------------ descriptions


struct AgentDescription(Copyable, Movable):
    var identifying: List[KeyValue]
    var non_identifying: List[KeyValue]

    def __init__(out self):
        self.identifying = List[KeyValue]()
        self.non_identifying = List[KeyValue]()

    def encode(self) -> List[UInt8]:
        var o = List[UInt8]()
        _put_kvs(o, 1, self.identifying)
        _put_kvs(o, 2, self.non_identifying)
        return o^

    @staticmethod
    def decode(data: Span[UInt8, _]) raises -> AgentDescription:
        var r = Reader(data)
        var d = AgentDescription()
        var f = 0
        var w = 0
        while not r.at_end():
            r.read_tag(f, w)
            if f == 1 and w == WT_LEN:
                d.identifying.append(KeyValue.decode(r.read_len_bytes()))
            elif f == 2 and w == WT_LEN:
                d.non_identifying.append(KeyValue.decode(r.read_len_bytes()))
            else:
                r.skip(w)
        return d^

    def find(self, key: String) -> String:
        """String value of an attribute (identifying first), or ""."""
        for i in range(len(self.identifying)):
            if self.identifying[i].key == key:
                return self.identifying[i].value.s
        for i in range(len(self.non_identifying)):
            if self.non_identifying[i].key == key:
                return self.non_identifying[i].value.s
        return String("")


struct ComponentHealth(Copyable, Movable):
    var healthy: Bool
    var start_time_unix_nano: UInt64
    var last_error: String
    var status: String
    var status_time_unix_nano: UInt64
    var child_keys: List[String]
    var children: List[ArcPointer[ComponentHealth]]
    var attributes: List[KeyValue]

    def __init__(out self):
        self.healthy = False
        self.start_time_unix_nano = 0
        self.last_error = String("")
        self.status = String("")
        self.status_time_unix_nano = 0
        self.child_keys = List[String]()
        self.children = List[ArcPointer[ComponentHealth]]()
        self.attributes = List[KeyValue]()

    def add_child(mut self, key: String, var child: ComponentHealth):
        self.child_keys.append(key)
        self.children.append(ArcPointer(child^))

    def encode(self) -> List[UInt8]:
        var o = List[UInt8]()
        put_u64(o, 1, UInt64(1) if self.healthy else UInt64(0))
        put_fixed64_field(o, 2, self.start_time_unix_nano)
        put_string_field(o, 3, self.last_error)
        put_string_field(o, 4, self.status)
        put_fixed64_field(o, 5, self.status_time_unix_nano)
        for i in range(len(self.child_keys)):
            put_message_field(
                o, 6, _map_entry(self.child_keys[i], self.children[i][].encode())
            )
        _put_kvs(o, 7, self.attributes)
        return o^

    @staticmethod
    def decode(data: Span[UInt8, _]) raises -> ComponentHealth:
        var r = Reader(data)
        var h = ComponentHealth()
        var f = 0
        var w = 0
        while not r.at_end():
            r.read_tag(f, w)
            if f == 1 and w == WT_VARINT:
                h.healthy = r.read_varint() != 0
            elif f == 2 and w == WT_I64:
                h.start_time_unix_nano = _read_fixed64(r)
            elif f == 3 and w == WT_LEN:
                h.last_error = bytes_to_string(r.read_len_bytes())
            elif f == 4 and w == WT_LEN:
                h.status = bytes_to_string(r.read_len_bytes())
            elif f == 5 and w == WT_I64:
                h.status_time_unix_nano = _read_fixed64(r)
            elif f == 6 and w == WT_LEN:
                var er = Reader(r.read_len_bytes())
                var key = String("")
                var child = ComponentHealth()
                var ef = 0
                var ew = 0
                while not er.at_end():
                    er.read_tag(ef, ew)
                    if ef == 1 and ew == WT_LEN:
                        key = bytes_to_string(er.read_len_bytes())
                    elif ef == 2 and ew == WT_LEN:
                        child = ComponentHealth.decode(er.read_len_bytes())
                    else:
                        er.skip(ew)
                h.add_child(key, child^)
            elif f == 7 and w == WT_LEN:
                h.attributes.append(KeyValue.decode(r.read_len_bytes()))
            else:
                r.skip(w)
        return h^


struct AgentConfigFile(Copyable, Movable):
    """One AgentConfigMap entry: name -> AgentConfigObject{body, content_type, role}."""

    var name: String
    var body: List[UInt8]
    var content_type: String
    var role: String

    def __init__(
        out self,
        name: String,
        body: List[UInt8],
        content_type: String = "",
        role: String = "",
    ):
        self.name = name
        self.body = body.copy()
        self.content_type = content_type
        self.role = role

    def encode_object(self) -> List[UInt8]:
        var o = List[UInt8]()
        put_bytes_field(o, 1, self.body)
        put_string_field(o, 2, self.content_type)
        put_string_field(o, 3, self.role)
        return o^


def encode_config_map(files: List[AgentConfigFile]) -> List[UInt8]:
    var o = List[UInt8]()
    for i in range(len(files)):
        put_message_field(o, 1, _map_entry(files[i].name, files[i].encode_object()))
    return o^


def decode_config_map(data: Span[UInt8, _]) raises -> List[AgentConfigFile]:
    var out = List[AgentConfigFile]()
    var r = Reader(data)
    var f = 0
    var w = 0
    while not r.at_end():
        r.read_tag(f, w)
        if f == 1 and w == WT_LEN:
            var er = Reader(r.read_len_bytes())
            var file = AgentConfigFile("", List[UInt8]())
            var ef = 0
            var ew = 0
            while not er.at_end():
                er.read_tag(ef, ew)
                if ef == 1 and ew == WT_LEN:
                    file.name = bytes_to_string(er.read_len_bytes())
                elif ef == 2 and ew == WT_LEN:
                    var orr = Reader(er.read_len_bytes())
                    var of = 0
                    var ow = 0
                    while not orr.at_end():
                        orr.read_tag(of, ow)
                        if of == 1 and ow == WT_LEN:
                            file.body = orr.read_len_bytes()
                        elif of == 2 and ow == WT_LEN:
                            file.content_type = bytes_to_string(orr.read_len_bytes())
                        elif of == 3 and ow == WT_LEN:
                            file.role = bytes_to_string(orr.read_len_bytes())
                        else:
                            orr.skip(ow)
                else:
                    er.skip(ew)
            out.append(file^)
        else:
            r.skip(w)
    return out^


struct RemoteConfigStatus(Copyable, Movable):
    var last_hash: List[UInt8]
    var status: Int
    var error_message: String

    def __init__(out self):
        self.last_hash = List[UInt8]()
        self.status = 0
        self.error_message = String("")

    def encode(self) -> List[UInt8]:
        var o = List[UInt8]()
        put_bytes_field(o, 1, self.last_hash)
        put_u64(o, 2, UInt64(self.status))
        put_string_field(o, 3, self.error_message)
        return o^

    @staticmethod
    def decode(data: Span[UInt8, _]) raises -> RemoteConfigStatus:
        var r = Reader(data)
        var s = RemoteConfigStatus()
        var f = 0
        var w = 0
        while not r.at_end():
            r.read_tag(f, w)
            if f == 1 and w == WT_LEN:
                s.last_hash = r.read_len_bytes()
            elif f == 2 and w == WT_VARINT:
                s.status = Int(r.read_varint())
            elif f == 3 and w == WT_LEN:
                s.error_message = bytes_to_string(r.read_len_bytes())
            else:
                r.skip(w)
        return s^


# ------------------------------------------------------------ AgentToServer


struct AgentToServer(Copyable, Movable):
    var instance_uid: List[UInt8]
    var sequence_num: UInt64
    var has_description: Bool
    var description: AgentDescription
    var capabilities: UInt64
    var has_health: Bool
    var health: ComponentHealth
    var has_effective_config: Bool
    var effective_config: List[AgentConfigFile]
    var has_remote_config_status: Bool
    var remote_config_status: RemoteConfigStatus
    var has_package_statuses: Bool  # encoded as an empty PackageStatuses (not used)
    var has_disconnect: Bool
    var flags: UInt64
    var custom_capabilities: List[String]
    var has_custom_capabilities: Bool

    def __init__(out self):
        self.instance_uid = List[UInt8]()
        self.sequence_num = 0
        self.has_description = False
        self.description = AgentDescription()
        self.capabilities = 0
        self.has_health = False
        self.health = ComponentHealth()
        self.has_effective_config = False
        self.effective_config = List[AgentConfigFile]()
        self.has_remote_config_status = False
        self.remote_config_status = RemoteConfigStatus()
        self.has_package_statuses = False
        self.has_disconnect = False
        self.flags = 0
        self.custom_capabilities = List[String]()
        self.has_custom_capabilities = False

    def encode(self) -> List[UInt8]:
        var o = List[UInt8]()
        put_bytes_field(o, 1, self.instance_uid)
        put_u64(o, 2, self.sequence_num)
        if self.has_description:
            put_message_field(o, 3, self.description.encode())
        put_u64(o, 4, self.capabilities)
        if self.has_health:
            put_message_field(o, 5, self.health.encode())
        if self.has_effective_config:
            if len(self.effective_config) == 0:
                put_message_field(o, 6, List[UInt8]())
            else:
                put_message_field(
                    o, 6, _wrap_msg(1, encode_config_map(self.effective_config))
                )
        if self.has_remote_config_status:
            put_message_field(o, 7, self.remote_config_status.encode())
        if self.has_package_statuses:
            put_message_field(o, 8, List[UInt8]())
        if self.has_disconnect:
            put_message_field(o, 9, List[UInt8]())
        put_u64(o, 10, self.flags)
        if self.has_custom_capabilities:
            var cc = List[UInt8]()
            for i in range(len(self.custom_capabilities)):
                put_tag(cc, 1, WT_LEN)
                put_varint(cc, UInt64(self.custom_capabilities[i].byte_length()))
                for c in self.custom_capabilities[i].as_bytes():
                    cc.append(c)
            put_message_field(o, 12, cc)
        return o^

    @staticmethod
    def decode(data: Span[UInt8, _]) raises -> AgentToServer:
        var r = Reader(data)
        var m = AgentToServer()
        var f = 0
        var w = 0
        while not r.at_end():
            r.read_tag(f, w)
            if f == 1 and w == WT_LEN:
                m.instance_uid = r.read_len_bytes()
            elif f == 2 and w == WT_VARINT:
                m.sequence_num = r.read_varint()
            elif f == 3 and w == WT_LEN:
                m.has_description = True
                m.description = AgentDescription.decode(r.read_len_bytes())
            elif f == 4 and w == WT_VARINT:
                m.capabilities = r.read_varint()
            elif f == 5 and w == WT_LEN:
                m.has_health = True
                m.health = ComponentHealth.decode(r.read_len_bytes())
            elif f == 6 and w == WT_LEN:
                m.has_effective_config = True
                var er = Reader(r.read_len_bytes())
                var ef = 0
                var ew = 0
                while not er.at_end():
                    er.read_tag(ef, ew)
                    if ef == 1 and ew == WT_LEN:
                        m.effective_config = decode_config_map(er.read_len_bytes())
                    else:
                        er.skip(ew)
            elif f == 7 and w == WT_LEN:
                m.has_remote_config_status = True
                m.remote_config_status = RemoteConfigStatus.decode(r.read_len_bytes())
            elif f == 8 and w == WT_LEN:
                m.has_package_statuses = True
                _ = r.read_len_bytes()
            elif f == 9 and w == WT_LEN:
                m.has_disconnect = True
                _ = r.read_len_bytes()
            elif f == 10 and w == WT_VARINT:
                m.flags = r.read_varint()
            elif f == 12 and w == WT_LEN:
                m.has_custom_capabilities = True
                var cr = Reader(r.read_len_bytes())
                var cf = 0
                var cw = 0
                while not cr.at_end():
                    cr.read_tag(cf, cw)
                    if cf == 1 and cw == WT_LEN:
                        m.custom_capabilities.append(
                            bytes_to_string(cr.read_len_bytes())
                        )
                    else:
                        cr.skip(cw)
            else:
                r.skip(w)
        return m^


def _wrap_msg(field: Int, inner: List[UInt8]) -> List[UInt8]:
    """A message whose only field is the sub-message `inner` (always written)."""
    var o = List[UInt8]()
    put_message_field(o, field, inner)
    return o^


# ------------------------------------------------------------ ServerToAgent


struct ServerToAgent(Copyable, Movable):
    var instance_uid: List[UInt8]
    var has_error: Bool
    var error_type: Int
    var error_message: String
    var has_retry_info: Bool
    var retry_after_ns: UInt64
    var has_remote_config: Bool
    var remote_files: List[AgentConfigFile]
    var remote_hash: List[UInt8]
    var has_connection_settings: Bool  # offers are parsed and ignored
    var has_packages_available: Bool  # parsed and ignored
    var flags: UInt64
    var capabilities: UInt64
    var has_agent_identification: Bool
    var new_instance_uid: List[UInt8]
    var has_command: Bool
    var command: Int
    var custom_capabilities: List[String]

    def __init__(out self):
        self.instance_uid = List[UInt8]()
        self.has_error = False
        self.error_type = 0
        self.error_message = String("")
        self.has_retry_info = False
        self.retry_after_ns = 0
        self.has_remote_config = False
        self.remote_files = List[AgentConfigFile]()
        self.remote_hash = List[UInt8]()
        self.has_connection_settings = False
        self.has_packages_available = False
        self.flags = 0
        self.capabilities = 0
        self.has_agent_identification = False
        self.new_instance_uid = List[UInt8]()
        self.has_command = False
        self.command = 0
        self.custom_capabilities = List[String]()

    def encode(self) -> List[UInt8]:
        var o = List[UInt8]()
        put_bytes_field(o, 1, self.instance_uid)
        if self.has_error:
            var e = List[UInt8]()
            put_u64(e, 1, UInt64(self.error_type))
            put_string_field(e, 2, self.error_message)
            if self.has_retry_info:
                var ri = List[UInt8]()
                put_u64(ri, 1, self.retry_after_ns)
                put_message_field(e, 3, ri)
            put_message_field(o, 2, e)
        if self.has_remote_config:
            var rc = List[UInt8]()
            put_message_field(rc, 1, encode_config_map(self.remote_files))
            put_bytes_field(rc, 2, self.remote_hash)
            put_message_field(o, 3, rc)
        if self.has_connection_settings:
            put_message_field(o, 4, List[UInt8]())
        if self.has_packages_available:
            put_message_field(o, 5, List[UInt8]())
        put_u64(o, 6, self.flags)
        put_u64(o, 7, self.capabilities)
        if self.has_agent_identification:
            var ai = List[UInt8]()
            put_bytes_field(ai, 1, self.new_instance_uid)
            put_message_field(o, 8, ai)
        if self.has_command:
            var c = List[UInt8]()
            put_u64(c, 1, UInt64(self.command))
            put_message_field(o, 9, c)
        if len(self.custom_capabilities) > 0:
            var cc = List[UInt8]()
            for i in range(len(self.custom_capabilities)):
                put_string_field(cc, 1, self.custom_capabilities[i])
            put_message_field(o, 10, cc)
        return o^

    @staticmethod
    def decode(data: Span[UInt8, _]) raises -> ServerToAgent:
        var r = Reader(data)
        var m = ServerToAgent()
        var f = 0
        var w = 0
        while not r.at_end():
            r.read_tag(f, w)
            if f == 1 and w == WT_LEN:
                m.instance_uid = r.read_len_bytes()
            elif f == 2 and w == WT_LEN:
                m.has_error = True
                var er = Reader(r.read_len_bytes())
                var ef = 0
                var ew = 0
                while not er.at_end():
                    er.read_tag(ef, ew)
                    if ef == 1 and ew == WT_VARINT:
                        m.error_type = Int(er.read_varint())
                    elif ef == 2 and ew == WT_LEN:
                        m.error_message = bytes_to_string(er.read_len_bytes())
                    elif ef == 3 and ew == WT_LEN:
                        m.has_retry_info = True
                        var rr = Reader(er.read_len_bytes())
                        var rf = 0
                        var rw = 0
                        while not rr.at_end():
                            rr.read_tag(rf, rw)
                            if rf == 1 and rw == WT_VARINT:
                                m.retry_after_ns = rr.read_varint()
                            else:
                                rr.skip(rw)
                    else:
                        er.skip(ew)
            elif f == 3 and w == WT_LEN:
                m.has_remote_config = True
                var rr = Reader(r.read_len_bytes())
                var rf = 0
                var rw = 0
                while not rr.at_end():
                    rr.read_tag(rf, rw)
                    if rf == 1 and rw == WT_LEN:
                        m.remote_files = decode_config_map(rr.read_len_bytes())
                    elif rf == 2 and rw == WT_LEN:
                        m.remote_hash = rr.read_len_bytes()
                    else:
                        rr.skip(rw)
            elif f == 4 and w == WT_LEN:
                m.has_connection_settings = True
                _ = r.read_len_bytes()
            elif f == 5 and w == WT_LEN:
                m.has_packages_available = True
                _ = r.read_len_bytes()
            elif f == 6 and w == WT_VARINT:
                m.flags = r.read_varint()
            elif f == 7 and w == WT_VARINT:
                m.capabilities = r.read_varint()
            elif f == 8 and w == WT_LEN:
                m.has_agent_identification = True
                var ar = Reader(r.read_len_bytes())
                var af = 0
                var aw = 0
                while not ar.at_end():
                    ar.read_tag(af, aw)
                    if af == 1 and aw == WT_LEN:
                        m.new_instance_uid = ar.read_len_bytes()
                    else:
                        ar.skip(aw)
            elif f == 9 and w == WT_LEN:
                m.has_command = True
                var cr = Reader(r.read_len_bytes())
                var cf = 0
                var cw = 0
                while not cr.at_end():
                    cr.read_tag(cf, cw)
                    if cf == 1 and cw == WT_VARINT:
                        m.command = Int(cr.read_varint())
                    else:
                        cr.skip(cw)
            elif f == 10 and w == WT_LEN:
                var cr = Reader(r.read_len_bytes())
                var cf = 0
                var cw = 0
                while not cr.at_end():
                    cr.read_tag(cf, cw)
                    if cf == 1 and cw == WT_LEN:
                        m.custom_capabilities.append(
                            bytes_to_string(cr.read_len_bytes())
                        )
                    else:
                        cr.skip(cw)
            else:
                r.skip(w)  # custom_message (11) and unknown fields
        return m^
