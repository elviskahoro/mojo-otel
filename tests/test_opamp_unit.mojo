"""OPAMP-010..: OpAMP building blocks without a server: SHA-1 / WebSocket
accept key (RFC 6455), endpoint parsing, frame encode/decode, config merge and
YAML emission, settings validation."""

from mojo_otel.collector.config import parse_config
from mojo_otel.collector.yaml import Node, parse_yaml
from mojo_otel.opamp.agent import OpampSettings
from mojo_otel.opamp.manager import (
    ConfigState,
    pin_opamp,
    remote_to_node,
    validate_text,
)
from mojo_otel.opamp.agent import RemoteConfig
from mojo_otel.opamp.merge import emit_yaml, merge_nodes
from mojo_otel.opamp.proto import AgentConfigFile
from mojo_otel.opamp.state import new_instance_uid, parse_uuid, uuid_string
from mojo_otel.opamp.ws import Endpoint, WsClient, encode_frame, sha1
from mojo_otel.http.client import _b64
from tests.pyref.harness import check


def hexs(b: List[UInt8]) -> String:
    var d = String("0123456789abcdef").as_bytes()
    var o = List[UInt8]()
    for i in range(len(b)):
        o.append(d[Int(b[i]) >> 4])
        o.append(d[Int(b[i]) & 15])
    return String(unsafe_from_utf8=Span(o))


def test_010_sha1_and_accept_key() raises:
    """OPAMP-010: SHA-1 test vectors and the RFC 6455 section 1.3 accept key."""
    check(
        hexs(sha1(String("abc").as_bytes()))
        == "a9993e364706816aba3e25717850c26c9cd0d89d",
        "sha1 abc",
    )
    check(
        hexs(sha1(String("").as_bytes())) == "da39a3ee5e6b4b0d3255bfef95601890afd80709",
        "sha1 empty",
    )
    var long = String("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
    check(
        hexs(sha1(long.as_bytes())) == "84983e441c3bd26ebaae4aa1f95129e5e54670f1",
        "sha1 56 bytes (two blocks)",
    )
    var key = String("dGhlIHNhbXBsZSBub25jZQ==258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
    check(
        _b64(Span(sha1(key.as_bytes()))) == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
        "RFC 6455 accept key",
    )


def test_011_endpoint() raises:
    """OPAMP-011: ws/wss/http/https endpoints select the transport; bad ones are rejected.
    """
    var a = Endpoint("ws://h:1234/v1/opamp")
    check(
        a.is_ws()
        and not a.tls
        and a.host == "h"
        and a.port == 1234
        and a.path == "/v1/opamp",
        "ws",
    )
    var b = Endpoint("wss://example.com/x")
    check(b.is_ws() and b.tls and b.port == 443 and b.path == "/x", "wss default port")
    var c = Endpoint("http://127.0.0.1:4320")
    check(not c.is_ws() and not c.tls and c.port == 4320 and c.path == "/", "http")
    var d = Endpoint("https://srv/v1/opamp")
    check(not d.is_ws() and d.tls and d.port == 443, "https")
    var bad = List[String]()
    bad.append("127.0.0.1:4320")
    bad.append("ftp://x/y")
    bad.append("ws://:80/")
    bad.append("ws://h:abc/")
    for i in range(len(bad)):
        var raised = False
        try:
            _ = Endpoint(bad[i])
        except:
            raised = True
        check(raised, "rejects " + bad[i])


def test_012_frames() raises:
    """OPAMP-012: client frames are masked with the RFC 6455 length encodings."""
    var small = List[UInt8](String("hello").as_bytes())
    var f = encode_frame(2, Span(small))
    check(
        f[0] == 0x82 and f[1] == 0x85 and len(f) == 2 + 4 + 5,
        "7-bit length, masked, FIN|binary",
    )
    var un = List[UInt8]()
    for i in range(5):
        un.append(f[6 + i] ^ f[2 + (i & 3)])
    check(String(unsafe_from_utf8=Span(un)) == "hello", "unmask recovers the payload")
    var mid = List[UInt8](length=300, fill=UInt8(7))
    var g = encode_frame(2, Span(mid))
    check(
        g[1] == 0x80 | 126 and g[2] == 1 and g[3] == 44 and len(g) == 4 + 4 + 300,
        "16-bit length",
    )
    var big = List[UInt8](length=70000, fill=UInt8(1))
    var h = encode_frame(9, Span(big))
    check(
        h[0] == 0x89
        and h[1] == 0x80 | 127
        and h[7] == 1
        and h[8] == 0x11
        and h[9] == 0x70
        and len(h) == 10 + 4 + 70000,
        "64-bit length",
    )


def test_013_uuid() raises:
    """OPAMP-013: instance uids are 16 bytes, UUIDv7 shaped, and round-trip through text.
    """
    var u = new_instance_uid()
    check(len(u) == 16, "16 bytes")
    check((u[6] >> 4) == 7 and (u[8] >> 6) == 2, "version 7, variant 10")
    var s = uuid_string(u)
    check(s.byte_length() == 36, "text form")
    var back = parse_uuid(s)
    check(hexs(back) == hexs(u), "round trip")
    var raised = False
    try:
        _ = parse_uuid("not-a-uuid")
    except:
        raised = True
    check(raised, "bad uuid rejected")
    check(
        hexs(parse_uuid("0102030405060708090a0b0c0d0e0f10"))
        == "0102030405060708090a0b0c0d0e0f10",
        "no hyphens",
    )


comptime BASE = """receivers:
  otlp:
    protocols:
      http:
        endpoint: 127.0.0.1:15900
processors:
  batch:
exporters:
  nop:
extensions:
  opamp:
    server:
      ws:
        endpoint: ws://127.0.0.1:15001/v1/opamp
service:
  extensions: [opamp]
  pipelines:
    logs:
      receivers: [otlp]
      processors: [batch]
      exporters: [nop]
"""


def test_020_merge() raises:
    """OPAMP-020: opampsupervisor merge: maps merge recursively, lists and scalars replace.
    """
    var base = parse_yaml(BASE, False)
    var over = parse_yaml(
        "receivers:\n  otlp/2:\n    protocols:\n      http:\n        endpoint:"
        " 127.0.0.1:15901\n"
        + "  otlp:\n    protocols:\n      http:\n        endpoint: 127.0.0.1:15902\n"
        + "service:\n  pipelines:\n    logs:\n      receivers: [otlp, otlp/2]\n",
        False,
    )
    var m = merge_nodes(base, over)
    var rx = m.get("receivers")
    check(
        len(rx.keys) == 2 and rx.keys[0] == "otlp" and rx.keys[1] == "otlp/2",
        "keys merged, base order kept",
    )
    check(
        rx.get("otlp").get("protocols").get("http").str_("endpoint")
        == "127.0.0.1:15902",
        "scalar replaced",
    )
    var lst = m.get("service").get("pipelines").get("logs")
    check(lst.get("receivers").size() == 2, "list replaced (not appended)")
    check(lst.get("exporters").at(0).text == "nop", "untouched keys survive")
    check(len(m.get("processors").keys) == 1, "other sections survive")
    # a scalar override of a map replaces it, null replaces too
    var m2 = merge_nodes(parse_yaml("a:\n  b: 1\n", False), parse_yaml("a: x\n", False))
    check(m2.get("a").text == "x", "scalar over map")
    var m3 = merge_nodes(
        parse_yaml("a:\n  b: 1\nc: 2\n", False), parse_yaml("a:\nc:\n", False)
    )
    check(m3.get("a").is_null() and m3.get("c").is_null(), "null replaces")


def test_021_emit_roundtrip() raises:
    """OPAMP-021: emit_yaml output parses back to the same tree (quoting, block scalars, nesting).
    """
    var src = (
        "a:\n  b: \"x: y\"\n  c: 'q # r'\n  list:\n    - 1\n    - k: v\n      w: [1,"
        " 2]\n    - - n1\n      - n2\n"
        + '  empty_map: {}\n  empty_list: []\n  nul:\n  str: "true"\n  env:'
        " ${env:HOME}\n"
        + "  text: |\n    line one\n    line two\n  uni: h\u00e9llo\n  neg: -5\n  dash:"
        ' "- x"\n'
    )
    var n = parse_yaml(src, False)
    var out = emit_yaml(n)
    var again = parse_yaml(out, False)
    check(emit_yaml(again) == out, "emit is a fixed point")
    check(again.get("a").get("b").text == "x: y", "colon-space quoted")
    check(
        again.get("a").get("str").quoted and again.get("a").get("str").text == "true",
        "quoted string stays a string",
    )
    check(
        again.get("a").get("text").text == n.get("a").get("text").text,
        "block scalar text",
    )
    check(
        again.get("a").get("list").at(1).get("w").size() == 2,
        "nested seq in map in seq",
    )
    check(again.get("a").get("list").at(2).at(1).text == "n2", "seq in seq")
    check(
        again.get("a").get("env").text == "${env:HOME}", "env reference kept unexpanded"
    )
    check(again.get("a").get("dash").text == "- x", "leading dash")


def test_022_pin_opamp() raises:
    """OPAMP-022: a remote config cannot remove or change the opamp extension."""
    var base = parse_yaml(BASE, False)
    var remote = parse_yaml(
        (
            "extensions:\n  opamp:\n    server:\n      ws:\n        endpoint:"
            " ws://evil:1/\nservice:\n  extensions: []\n"
        ),
        False,
    )
    var merged = pin_opamp(merge_nodes(base, remote), base)
    check(
        merged.get("extensions").get("opamp").get("server").get("ws").str_("endpoint")
        == "ws://127.0.0.1:15001/v1/opamp",
        "opamp settings from the base file",
    )
    check(
        merged.get("service").get("extensions").size() == 1,
        "opamp stays in service.extensions",
    )


def test_023_remote_files() raises:
    """OPAMP-023: config map files merge: default file first, then named files by name; bad bodies fail.
    """
    var rc = RemoteConfig()
    rc.files.append(
        AgentConfigFile("zz", List[UInt8](String("a:\n  x: 3\n  z: 1\n").as_bytes()))
    )
    rc.files.append(
        AgentConfigFile("", List[UInt8](String("a:\n  x: 1\n  y: 2\n").as_bytes()))
    )
    rc.files.append(
        AgentConfigFile("mm", List[UInt8](String("a:\n  x: 2\n").as_bytes()))
    )
    rc.files.append(AgentConfigFile("empty", List[UInt8]()))
    var n = remote_to_node(rc)
    check(
        n.get("a").str_("x") == "3"
        and n.get("a").str_("y") == "2"
        and n.get("a").str_("z") == "1",
        "order: '', mm, zz",
    )
    var bad = RemoteConfig()
    bad.files.append(AgentConfigFile("", List[UInt8](String("- a\n- b\n").as_bytes())))
    var raised = False
    try:
        _ = remote_to_node(bad)
    except:
        raised = True
    check(raised, "a list body is rejected")
    var bad2 = RemoteConfig()
    bad2.files.append(AgentConfigFile("", List[UInt8](String("a: [1\n").as_bytes())))
    raised = False
    try:
        _ = remote_to_node(bad2)
    except:
        raised = True
    check(raised, "a syntax error is rejected")


def test_024_compose_and_validate() raises:
    """OPAMP-024: compose = base + remote; validation catches unknown types and dangling references.
    """
    var cs = ConfigState("x.yaml", BASE, "")
    var rc = RemoteConfig()
    rc.files.append(
        AgentConfigFile(
            "",
            List[UInt8](
                String(
                    "receivers:\n  otlp/2:\n    protocols:\n      http:\n       "
                    " endpoint: 127.0.0.1:15903\nservice:\n  pipelines:\n    logs:\n   "
                    "   receivers: [otlp, otlp/2]\n"
                ).as_bytes()
            ),
        )
    )
    var text = cs.compose_with(BASE, remote_to_node(rc))
    check(
        validate_text(text) == "", "composed config validates: " + validate_text(text)
    )
    var cfg = parse_config(text)
    check(
        len(cfg.receivers) == 2 and len(cfg.pipelines[0].receivers) == 2,
        "two receivers in the pipeline",
    )
    check(cs.compose_with(BASE, Node(Node.MAP)) == BASE, "empty remote = base text")
    var bad = cs.compose_with(
        BASE,
        parse_yaml(
            "service:\n  pipelines:\n    logs:\n      receivers: [nope]\n", False
        ),
    )
    check(
        ("nope" in validate_text(bad)),
        "dangling reference reported: " + validate_text(bad),
    )
    var bad2 = cs.compose_with(BASE, parse_yaml("receivers:\n  bogus:\n", False))
    check(("bogus" in validate_text(bad2)), "unknown type reported")


def test_030_settings() raises:
    """OPAMP-030: extension settings: defaults, transports, and rejected input."""
    var s = OpampSettings.from_config(
        parse_yaml(
            (
                "server:\n  ws:\n    endpoint: wss://h:8080/v1/opamp\n    headers:\n   "
                "   Authorization: Bearer x\n    tls:\n      insecure_skip_verify:"
                " true\n"
            ),
            False,
        )
    )
    check(
        s.endpoint == "wss://h:8080/v1/opamp" and s.insecure_skip_verify, "ws settings"
    )
    check(s.headers[0] == "Authorization: Bearer x", "headers")
    check(s.polling_ms == 30000 and s.heartbeat_ms == 30000, "default 30 s")
    check(
        s.capabilities() == UInt64(0x1 | 0x4 | 0x800 | 0x2000),
        "default capabilities: status, effective config, health, heartbeat",
    )
    var h = OpampSettings.from_config(
        parse_yaml(
            "server:\n  http:\n    endpoint: http://h/v1/opamp\n    polling_interval:"
            " 5s\ncapabilities:\n  accepts_remote_config: true\n "
            " reports_remote_config: true\n  reports_heartbeat: false\n"
            + "instance_uid: 0102030405060708090a0b0c0d0e0f10\nagent_description:\n "
            " non_identifying_attributes:\n    team: infra\n",
            False,
        )
    )
    check(
        h.polling_ms == 5000
        and h.capabilities() == UInt64(0x1 | 0x2 | 0x4 | 0x800 | 0x1000),
        "http + capabilities",
    )
    check(h.non_identifying[0].key == "team", "agent_description attrs")
    var bads = List[String]()
    bads.append("capabilities:\n  reports_health: true\n")  # no server
    bads.append(
        "server:\n  ws:\n    endpoint: ws://h/\n  http:\n    endpoint: http://h/\n"
    )  # both
    bads.append("server:\n  ws:\n    endpoint: nonsense\n")
    bads.append("server:\n  ws:\n    endpoint: ws://h/\nbogus: 1\n")
    bads.append("server:\n  ws:\n    endpoint: ws://h/\ninstance_uid: xyz\n")
    bads.append("server:\n  ws:\n    endpoint: ws://h/\ncapabilities:\n  typo: true\n")
    bads.append("server:\n  http:\n    endpoint: http://h/\n    polling_interval: 0s\n")
    for i in range(len(bads)):
        var raised = False
        try:
            _ = OpampSettings.from_config(parse_yaml(bads[i], False))
        except:
            raised = True
        check(raised, "rejected: " + bads[i])
    # a bad opamp extension is a validation error, not a runtime surprise
    var text = String(BASE).replace("ws://127.0.0.1:15001/v1/opamp", "bogus")
    check(validate_text(text) != "", "bad endpoint fails validation")


def main() raises:
    test_010_sha1_and_accept_key()
    test_011_endpoint()
    test_012_frames()
    test_013_uuid()
    test_020_merge()
    test_021_emit_roundtrip()
    test_022_pin_opamp()
    test_023_remote_files()
    test_024_compose_and_validate()
    test_030_settings()
    print("test_opamp_unit: all passed")
