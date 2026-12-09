"""OPAMP-001..OPAMP-006: OpAMP protobuf messages, byte for byte against the
Python protobuf runtime generated from the real opamp.proto (tests/pyref/gen)."""

from mojo_otel.opamp.proto import (
    AgentConfigFile,
    AgentDescription,
    AgentToServer,
    AnyValue,
    CAP_ACCEPTS_REMOTE_CONFIG,
    CAP_REPORTS_EFFECTIVE_CONFIG,
    CAP_REPORTS_HEALTH,
    CAP_REPORTS_REMOTE_CONFIG,
    CAP_REPORTS_STATUS,
    ComponentHealth,
    ERR_UNAVAILABLE,
    KeyValue,
    RCS_APPLYING,
    RCS_FAILED,
    ServerToAgent,
)
from tests.pyref.harness import check, read_text, sh


def hexs(b: List[UInt8]) -> String:
    if len(b) == 0:
        return "-"
    var d = String("0123456789abcdef").as_bytes()
    var o = List[UInt8]()
    for i in range(len(b)):
        o.append(d[Int(b[i]) >> 4])
        o.append(d[Int(b[i]) & 15])
    return String(unsafe_from_utf8=Span(o))


def lookup(refs: String, name: String) raises -> String:
    for line in refs.split("\n"):
        var parts = line.split(" ")
        if len(parts) == 2 and String(parts[0]) == name:
            return String(parts[1])
    raise Error("no reference for " + name)


def unhex(s: String) -> List[UInt8]:
    var o = List[UInt8]()
    if s == "-":
        return o^
    var b = s.as_bytes()
    var i = 0
    while i + 1 < len(b):
        var hi = Int(b[i]) - (48 if b[i] <= 57 else 87)
        var lo = Int(b[i + 1]) - (48 if b[i + 1] <= 57 else 87)
        o.append(UInt8(hi * 16 + lo))
        i += 2
    return o^


def uid() -> List[UInt8]:
    var u = List[UInt8]()
    for i in range(16):
        u.append(UInt8(i + 1))
    return u^


def body(s: String) -> List[UInt8]:
    return List[UInt8](s.as_bytes())


def desc() -> AgentDescription:
    var d = AgentDescription()
    d.identifying.append(KeyValue.str("service.name", "mojo-otelcol"))
    d.identifying.append(KeyValue.str("service.version", "0.1.0"))
    d.non_identifying.append(KeyValue.str("os.type", "linux"))
    d.non_identifying.append(KeyValue("n", AnyValue.of_int(-5)))
    d.non_identifying.append(KeyValue("b", AnyValue.of_bool(True)))
    d.non_identifying.append(KeyValue("f", AnyValue.of_double(1.5)))
    var by = AnyValue()
    by.kind = AnyValue.BYTES
    by.b = [UInt8(0), UInt8(1)]
    d.non_identifying.append(KeyValue("y", by^))
    d.non_identifying.append(KeyValue.str("e", ""))
    return d^


def test_001_agent_to_server(refs: String) raises:
    """OPAMP-001: AgentToServer encodes like protobuf (uid, sequence, flags, caps)."""
    var m = AgentToServer()
    m.instance_uid = uid()
    m.sequence_num = 1
    check(hexs(m.encode()) == lookup(refs, "a2s_min"), "a2s_min")
    m.sequence_num = 300000
    check(hexs(m.encode()) == lookup(refs, "a2s_seq_big"), "a2s_seq_big")
    var st = AgentToServer()
    st.instance_uid = uid()
    st.sequence_num = 2
    st.capabilities = UInt64(
        CAP_REPORTS_STATUS | CAP_REPORTS_HEALTH | CAP_REPORTS_REMOTE_CONFIG
    )
    st.has_remote_config_status = True
    st.remote_config_status.last_hash = body("h")
    st.remote_config_status.status = RCS_APPLYING
    check(
        hexs(st.encode()) == lookup(refs, "a2s_status_applying"), "a2s_status_applying"
    )
    var dc = AgentToServer()
    dc.instance_uid = uid()
    dc.sequence_num = 9
    dc.has_disconnect = True
    check(hexs(dc.encode()) == lookup(refs, "a2s_disconnect"), "a2s_disconnect")
    var em = AgentToServer()
    em.has_description = True
    em.has_health = True
    em.has_effective_config = True
    em.has_remote_config_status = True
    check(
        hexs(em.encode()) == lookup(refs, "a2s_empty_msgs"),
        "present-but-empty sub-messages are written",
    )


def test_002_description_health_config(refs: String) raises:
    """OPAMP-002: AgentDescription (all AnyValue kinds), ComponentHealth (nested map), EffectiveConfig.
    """
    var d = desc()
    var m = AgentToServer()
    m.has_description = True
    m.description = d.copy()
    var got = hexs(m.encode())
    var want = lookup(refs, "desc")
    # `desc` is the bare AgentDescription: it is field 3 of the message
    var bare = hexs(d.encode())
    check(bare == want, "AgentDescription bytes")
    check(got.byte_length() > bare.byte_length(), "wrapped")

    var h = ComponentHealth()
    h.healthy = True
    h.start_time_unix_nano = 5
    h.status = "StatusOK"
    h.status_time_unix_nano = 6
    var c = ComponentHealth()
    c.healthy = True
    c.status = "StatusOK"
    h.add_child("pipeline:logs", c^)
    check(hexs(h.encode()) == lookup(refs, "health1"), "health with child")

    var cfg = AgentToServer()
    cfg.instance_uid = uid()
    cfg.sequence_num = 3
    cfg.has_effective_config = True
    cfg.effective_config.append(
        AgentConfigFile("", body("receivers:\n  otlp:\n"), "text/yaml")
    )
    check(
        hexs(cfg.encode()) == lookup(refs, "a2s_cfg1"),
        "effective config with the empty key",
    )
    var e2 = AgentToServer()
    e2.has_effective_config = True
    e2.effective_config.append(AgentConfigFile("empty", List[UInt8]()))
    check(
        hexs(e2.encode()) == lookup(refs, "a2s_cfg_empty_obj"),
        "empty AgentConfigObject entry",
    )


def test_003_server_to_agent(refs: String) raises:
    """OPAMP-003: ServerToAgent encodes like protobuf (remote config, error, identification, command).
    """
    var a = ServerToAgent()
    a.instance_uid = uid()
    check(hexs(a.encode()) == lookup(refs, "s2a_min"), "s2a_min")
    var r = ServerToAgent()
    r.instance_uid = uid()
    r.has_remote_config = True
    for i in range(32):
        r.remote_hash.append(UInt8(i))
    r.remote_files.append(AgentConfigFile("", body("a: 1\n")))
    check(hexs(r.encode()) == lookup(refs, "s2a_remote1"), "s2a_remote1")
    var rb = ServerToAgent()
    rb.instance_uid = uid()
    rb.has_remote_config = True
    rb.remote_files.append(AgentConfigFile("", List[UInt8]()))
    check(hexs(rb.encode()) == lookup(refs, "s2a_remote_emptybody"), "empty body entry")
    var e = ServerToAgent()
    e.instance_uid = uid()
    e.has_error = True
    e.error_type = ERR_UNAVAILABLE
    e.error_message = "busy"
    e.has_retry_info = True
    e.retry_after_ns = 5000000000
    check(hexs(e.encode()) == lookup(refs, "s2a_error"), "s2a_error")
    var eb = ServerToAgent()
    eb.has_error = True
    eb.error_type = 1
    eb.error_message = "nope"
    check(hexs(eb.encode()) == lookup(refs, "s2a_error_bad"), "s2a_error_bad")
    var i = ServerToAgent()
    i.instance_uid = uid()
    i.has_agent_identification = True
    for k in range(16):
        i.new_instance_uid.append(UInt8(16 - k))
    check(hexs(i.encode()) == lookup(refs, "s2a_ident"), "s2a_ident")
    var c = ServerToAgent()
    c.instance_uid = uid()
    c.has_command = True
    check(hexs(c.encode()) == lookup(refs, "s2a_cmd"), "s2a_cmd")
    var f = ServerToAgent()
    f.instance_uid = uid()
    f.flags = 3
    f.capabilities = 0x7F
    f.custom_capabilities.append("c1")
    check(hexs(f.encode()) == lookup(refs, "s2a_flags"), "s2a_flags")


def test_004_decode_python_bytes(refs: String) raises:
    """OPAMP-004: decoding Python-produced bytes recovers every field and re-encodes identically.
    """
    var raw = unhex(lookup(refs, "a2s_full"))
    var m = AgentToServer.decode(Span(raw))
    check(hexs(m.instance_uid) == "0102030405060708090a0b0c0d0e0f10", "uid")
    check(m.sequence_num == 7 and m.flags == 1, "seq/flags")
    check(
        m.capabilities
        == UInt64(
            CAP_REPORTS_STATUS
            | CAP_ACCEPTS_REMOTE_CONFIG
            | CAP_REPORTS_EFFECTIVE_CONFIG
            | CAP_REPORTS_HEALTH
            | CAP_REPORTS_REMOTE_CONFIG
        ),
        "caps",
    )
    check(m.description.find("service.name") == "mojo-otelcol", "description")
    check(len(m.description.non_identifying) == 6, "non-identifying count")
    check(m.description.non_identifying[1].value.i == -5, "negative int")
    check(m.description.non_identifying[3].value.d == 1.5, "double")
    check(m.health.healthy and m.health.status == "StatusOK", "health")
    check(m.health.start_time_unix_nano == 1700000000123456789, "fixed64 start time")
    check(len(m.health.children) == 2, "health children")
    check(len(m.effective_config) == 3, "effective config files")
    check(
        m.remote_config_status.status == RCS_FAILED
        and m.remote_config_status.error_message == "bad: config",
        "rcs",
    )
    check(len(m.remote_config_status.last_hash) == 32, "rcs hash")
    check(
        len(m.custom_capabilities) == 2 and m.custom_capabilities[1] == "b",
        "custom capabilities",
    )
    check(
        hexs(m.encode()) == lookup(refs, "a2s_full"), "a2s_full re-encodes identically"
    )

    var h = ComponentHealth.decode(Span(unhex(lookup(refs, "health"))))
    check(
        h.child_keys[0] == "pipeline:logs" or h.child_keys[1] == "pipeline:logs",
        "map keys",
    )
    check(hexs(h.encode()) == lookup(refs, "health"), "health re-encodes identically")

    var s = ServerToAgent.decode(Span(unhex(lookup(refs, "s2a_remote"))))
    check(s.has_remote_config and len(s.remote_files) == 2, "remote files")
    check(len(s.remote_hash) == 32 and s.remote_hash[31] == 31, "remote hash")
    check(s.flags == 1 and s.capabilities == 7, "flags/caps")
    var found = False
    for i in range(len(s.remote_files)):
        if s.remote_files[i].name == "":
            found = True
            check(s.remote_files[i].content_type == "text/yaml", "content type")
            check(
                String(unsafe_from_utf8=Span(s.remote_files[i].body)).startswith(
                    "receivers:"
                ),
                "body",
            )
    check(found, "default (empty-name) file")
    check(
        hexs(s.encode()) == lookup(refs, "s2a_remote"),
        "s2a_remote re-encodes identically",
    )

    var e = ServerToAgent.decode(Span(unhex(lookup(refs, "s2a_error"))))
    check(
        e.has_error and e.error_type == ERR_UNAVAILABLE and e.error_message == "busy",
        "error",
    )
    check(e.has_retry_info and e.retry_after_ns == 5000000000, "retry")
    var id = ServerToAgent.decode(Span(unhex(lookup(refs, "s2a_ident"))))
    check(
        id.has_agent_identification and id.new_instance_uid[0] == 16,
        "agent identification",
    )
    var cm = ServerToAgent.decode(Span(unhex(lookup(refs, "s2a_cmd"))))
    check(cm.has_command and cm.command == 0, "command")


def test_005_ignored_messages(refs: String) raises:
    """OPAMP-005: connection settings offers, packages, custom messages are parsed and ignored safely.
    """
    var s = ServerToAgent.decode(Span(unhex(lookup(refs, "s2a_ignored"))))
    check(s.has_connection_settings and s.has_packages_available, "presence noted")
    check(
        hexs(s.instance_uid) == "0102030405060708090a0b0c0d0e0f10",
        "known fields survive",
    )
    check(not s.has_remote_config and not s.has_error, "no spurious fields")


def test_006_robustness() raises:
    """OPAMP-006: truncated and garbage input raises; unknown fields of every wire type are skipped.
    """
    var raw = unhex(lookup(String("a2s_min 0a100102"), "a2s_min"))  # truncated uid
    var raised = False
    try:
        _ = AgentToServer.decode(Span(raw))
    except:
        raised = True
    check(raised, "truncated length-delimited field raises")
    raised = False
    var bad = unhex("0a")
    try:
        _ = ServerToAgent.decode(Span(bad))
    except:
        raised = True
    check(raised, "dangling length raises")
    var s = ServerToAgent()
    s.instance_uid = uid()
    s.flags = 1
    var ok = s.encode()
    var extra = unhex(
        "7801" + "75" + "01020304" + "69" + "0102030405060708" + "620201ff"
    )
    for i in range(len(extra)):
        ok.append(extra[i])
    var d = ServerToAgent.decode(Span(ok))
    check(
        d.flags == 1 and len(d.instance_uid) == 16, "known fields survive unknown ones"
    )


def main() raises:
    check(
        sh("python3 tests/pyref/opamp_ref.py > /tmp/mojo_otel_opamp_ref.txt") == 0,
        "run opamp_ref.py",
    )
    var refs = read_text("/tmp/mojo_otel_opamp_ref.txt")
    test_001_agent_to_server(refs)
    test_002_description_health_config(refs)
    test_003_server_to_agent(refs)
    test_004_decode_python_bytes(refs)
    test_005_ignored_messages(refs)
    test_006_robustness()
    print("test_opamp_proto: all passed")
