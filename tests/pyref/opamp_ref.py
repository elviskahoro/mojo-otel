"""Print `name hex` lines: reference OpAMP encodings (real opamp.proto, generated
into tests/pyref/gen) for tests/test_opamp_proto.mojo. Map keys are written in
sorted order so serialization is deterministic."""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "gen"))
from opamp.v1 import opamp_pb2 as pb  # noqa: E402
from opamp.v1 import anyvalue_pb2 as av  # noqa: E402

UID = bytes(range(1, 17))


def emit(name, msg):
    print(name, msg.SerializeToString(deterministic=True).hex() or "-")


def kv(k, **v):
    return av.KeyValue(key=k, value=av.AnyValue(**v))


emit("a2s_min", pb.AgentToServer(instance_uid=UID, sequence_num=1))
emit("a2s_seq_big", pb.AgentToServer(instance_uid=UID, sequence_num=300000))

d = pb.AgentDescription(
    identifying_attributes=[kv("service.name", string_value="mojo-otelcol"), kv("service.version", string_value="0.1.0")],
    non_identifying_attributes=[kv("os.type", string_value="linux"), kv("n", int_value=-5),
                                kv("b", bool_value=True), kv("f", double_value=1.5), kv("y", bytes_value=b"\x00\x01"),
                                kv("e", string_value="")],
)
emit("desc", d)

h = pb.ComponentHealth(healthy=True, start_time_unix_nano=1700000000123456789, status="StatusOK",
                       status_time_unix_nano=1700000009000000000, last_error="")
sub = pb.ComponentHealth(healthy=False, last_error="boom", status="StatusPermanentError")
inner = pb.ComponentHealth(healthy=True, status="StatusOK")
sub.component_health_map["receiver:otlp"].CopyFrom(inner)
h.component_health_map["pipeline:logs"].CopyFrom(sub)
h.component_health_map["pipeline:traces"].CopyFrom(inner)
emit("health", h)

ec = pb.EffectiveConfig()
ec.config_map.config_map[""].body = b"receivers:\n  otlp:\n"
ec.config_map.config_map[""].content_type = "text/yaml"
ec.config_map.config_map["extra.yaml"].body = b"a: 1\n"
ec.config_map.config_map["empty"].CopyFrom(pb.AgentConfigObject())

full = pb.AgentToServer(
    instance_uid=UID, sequence_num=7,
    agent_description=d,
    capabilities=0x1 | 0x2 | 0x4 | 0x800 | 0x1000,
    health=h,
    effective_config=ec,
    remote_config_status=pb.RemoteConfigStatus(last_remote_config_hash=b"\xaa" * 32, status=pb.RemoteConfigStatuses_FAILED,
                                               error_message="bad: config"),
    flags=1,
    custom_capabilities=pb.CustomCapabilities(capabilities=["io.opentelemetry.x", "b"]),
)
emit("a2s_full", full)
emit("a2s_status_applying", pb.AgentToServer(instance_uid=UID, sequence_num=2, capabilities=0x1801,
     remote_config_status=pb.RemoteConfigStatus(last_remote_config_hash=b"h", status=pb.RemoteConfigStatuses_APPLYING)))
emit("a2s_disconnect", pb.AgentToServer(instance_uid=UID, sequence_num=9, agent_disconnect=pb.AgentDisconnect()))
emit("a2s_empty_msgs", pb.AgentToServer(agent_description=pb.AgentDescription(), health=pb.ComponentHealth(),
     effective_config=pb.EffectiveConfig(), remote_config_status=pb.RemoteConfigStatus()))

emit("s2a_min", pb.ServerToAgent(instance_uid=UID))
rc = pb.ServerToAgent(instance_uid=UID, capabilities=0x7, flags=1)
rc.remote_config.config_hash = bytes(range(32))
rc.remote_config.config.config_map[""].body = b"receivers:\n  otlp/2:\n    protocols:\n      http:\n        endpoint: 127.0.0.1:15021\n"
rc.remote_config.config.config_map[""].content_type = "text/yaml"
rc.remote_config.config.config_map["other"].body = b"x: y"
emit("s2a_remote", rc)
emit("s2a_error", pb.ServerToAgent(instance_uid=UID, error_response=pb.ServerErrorResponse(
     type=pb.ServerErrorResponseType_Unavailable, error_message="busy",
     retry_info=pb.RetryInfo(retry_after_nanoseconds=5_000_000_000))))
emit("s2a_error_bad", pb.ServerToAgent(error_response=pb.ServerErrorResponse(
     type=pb.ServerErrorResponseType_BadRequest, error_message="nope")))
emit("s2a_ident", pb.ServerToAgent(instance_uid=UID, agent_identification=pb.AgentIdentification(new_instance_uid=bytes(range(16, 0, -1)))))
emit("s2a_cmd", pb.ServerToAgent(instance_uid=UID, command=pb.ServerToAgentCommand(type=pb.CommandType_Restart)))
emit("s2a_flags", pb.ServerToAgent(instance_uid=UID, flags=3, capabilities=0x7f,
     custom_capabilities=pb.CustomCapabilities(capabilities=["c1"])))

# messages the agent parses and ignores: only the presence is kept on re-encode
cs = pb.ServerToAgent(instance_uid=UID)
cs.connection_settings.hash = b"hh"
cs.connection_settings.opamp.destination_endpoint = "wss://x/v1/opamp"
cs.connection_settings.opamp.headers.headers.add(key="a", value="b")
cs.connection_settings.opamp.tls.insecure_skip_verify = True
cs.connection_settings.own_metrics.destination_endpoint = "http://m"
cs.connection_settings.other_connections["z"].destination_endpoint = "u"
cs.packages_available.packages["p"].version = "1"
cs.packages_available.all_packages_hash = b"x"
cs.custom_message.capability = "c"
cs.custom_message.data = b"zz"
emit("s2a_ignored", cs)

# single-entry maps: encoding is independent of map iteration order
ec1 = pb.EffectiveConfig()
ec1.config_map.config_map[""].body = b"receivers:\n  otlp:\n"
ec1.config_map.config_map[""].content_type = "text/yaml"
emit("a2s_cfg1", pb.AgentToServer(instance_uid=UID, sequence_num=3, effective_config=ec1))
ec2 = pb.EffectiveConfig()
ec2.config_map.config_map["empty"].CopyFrom(pb.AgentConfigObject())
emit("a2s_cfg_empty_obj", pb.AgentToServer(effective_config=ec2))
h1 = pb.ComponentHealth(healthy=True, start_time_unix_nano=5, status="StatusOK", status_time_unix_nano=6)
h1.component_health_map["pipeline:logs"].CopyFrom(pb.ComponentHealth(healthy=True, status="StatusOK"))
emit("health1", h1)
rc1 = pb.ServerToAgent(instance_uid=UID)
rc1.remote_config.config_hash = bytes(range(32))
rc1.remote_config.config.config_map[""].body = b"a: 1\n"
emit("s2a_remote1", rc1)
rc2 = pb.ServerToAgent(instance_uid=UID)
rc2.remote_config.config.config_map[""].CopyFrom(pb.AgentConfigObject())
emit("s2a_remote_emptybody", rc2)
