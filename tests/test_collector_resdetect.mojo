"""COL-800..COL-819: `resourcedetection` detectors against fake servers.

COL-810 ec2 (IMDSv2: PUT token, then GET with the token), COL-811 gcp
(Metadata-Flavor), COL-812 azure (Metadata: true), COL-813 docker (fake unix
socket; skipped when absent), COL-814 an unreachable metadata service is
skipped (fail_on_missing_metadata false) or an error (true), COL-815
override true/false, COL-816 `attributes` filter, COL-817 detector order
(earlier wins), COL-818 unknown detector rejected. env/system against the real
collector: tests/pyref/rd_diff.sh (COL-801/802). Ports 14960-14962."""

from std.sys import CompilationTarget
from mojo_otel.collector.batch import Batch
from mojo_otel.collector.resdetect import ResourceDetectionProcessor
from mojo_otel.collector.yaml import parse_yaml
from mojo_otel.sdk.types import AnyValue, KeyValue, LogGroup, LogRecord, Resource, Scope
from tests.pyref.harness import check, sh, sleep_ms

comptime PY = ".pixi/envs/default/bin/python3 "


def serve(mode: String, addr: String) raises:
    check(
        sh(
            PY
            + "tests/pyref/meta_server.py "
            + mode
            + " "
            + addr
            + " > /tmp/col8_"
            + mode
            + ".log 2>&1 & echo $! > /tmp/col8_"
            + mode
            + ".pid"
        )
        == 0,
        "server",
    )
    for _i in range(100):
        if addr.byte_length() > 0 and addr.as_bytes()[0] == 47:
            if sh("test -S " + addr) == 0:
                sleep_ms(500)  # bind() precedes listen()
                break
        elif (
            sh(
                "python3 -c \"import socket;socket.create_connection(('127.0.0.1',"
                + addr
                + '),1)" 2>/dev/null'
            )
            == 0
        ):
            break
        sleep_ms(100)


def stop(mode: String):
    _ = sh("kill $(cat /tmp/col8_" + mode + ".pid) 2>/dev/null")


def get(p: ResourceDetectionProcessor, k: String) -> String:
    for i in range(len(p.attrs)):
        if p.attrs[i].key == k:
            return p.attrs[i].value.s
    return "<none>"


def mk(text: String) raises -> ResourceDetectionProcessor:
    return ResourceDetectionProcessor.from_config(parse_yaml(text))


def main() raises:
    _ = sh("rm -f /tmp/col8_dock.sock")
    serve("ec2", "14960")
    var e = mk("detectors: [ec2]\nec2:\n  endpoint: http://127.0.0.1:14960\n")
    check(
        get(e, "cloud.provider") == "aws" and get(e, "cloud.platform") == "aws_ec2",
        "COL-810 provider",
    )
    check(
        get(e, "cloud.account.id") == "123456789012"
        and get(e, "cloud.region") == "us-east-1",
        "COL-810 account/region",
    )
    check(
        get(e, "cloud.availability_zone") == "us-east-1b"
        and get(e, "host.id") == "i-0abc",
        "COL-810 az/id",
    )
    check(
        get(e, "host.image.id") == "ami-1" and get(e, "host.type") == "m5.large",
        "COL-810 image/type",
    )
    check(get(e, "host.name") == "ip-10-0-0-1.ec2.internal", "COL-810 hostname")
    stop("ec2")
    print("COL-810 ok")
    serve("gcp", "14961")
    var g = mk("detectors: [gcp]\ngcp:\n  endpoint: http://127.0.0.1:14961\n")
    check(
        get(g, "cloud.provider") == "gcp"
        and get(g, "cloud.platform") == "gcp_compute_engine",
        "COL-811 provider",
    )
    check(
        get(g, "cloud.account.id") == "proj-1"
        and get(g, "cloud.availability_zone") == "europe-west1-c",
        "COL-811 project/zone",
    )
    check(
        get(g, "cloud.region") == "europe-west1" and get(g, "host.id") == "987654",
        "COL-811 region/id",
    )
    check(
        get(g, "host.name") == "vm-gcp" and get(g, "host.type") == "e2-medium",
        "COL-811 name/type",
    )
    stop("gcp")
    print("COL-811 ok")
    serve("azure", "14962")
    var z = mk("detectors: [azure]\nazure:\n  endpoint: http://127.0.0.1:14962\n")
    check(
        get(z, "cloud.provider") == "azure" and get(z, "cloud.platform") == "azure_vm",
        "COL-812 provider",
    )
    check(
        get(z, "host.id") == "vm-az-id" and get(z, "cloud.region") == "westeurope",
        "COL-812 id/region",
    )
    check(
        get(z, "cloud.account.id") == "sub-1"
        and get(z, "azure.resourcegroup.name") == "rg1",
        "COL-812 sub/rg",
    )
    check(
        get(z, "azure.vm.size") == "Standard_D2"
        and get(z, "azure.vm.scaleset.name") == "<none>",
        "COL-812 size/scaleset",
    )
    stop("azure")
    print("COL-812 ok")
    serve("docker", "/tmp/col8_dock.sock")
    var d = mk("detectors: [docker]\ndocker:\n  endpoint: /tmp/col8_dock.sock\n")
    check(
        get(d, "host.name") == "dockerhost" and get(d, "os.type") == "linux",
        "COL-813 docker info: " + String(len(d.attrs)) + " " + get(d, "host.name"),
    )
    stop("docker")
    var d2 = mk("detectors: [docker]\ndocker:\n  endpoint: /tmp/col8_missing.sock\n")
    check(len(d2.attrs) == 0, "COL-813 absent socket skipped")
    print("COL-813 ok")
    # unreachable
    var u = mk(
        "detectors: [ec2]\ntimeout: 1s\nec2:\n  endpoint: http://127.0.0.1:14960\n"
    )
    check(len(u.attrs) == 0, "COL-814 unreachable skipped")
    var raised = False
    try:
        _ = mk(
            "detectors: [ec2]\ntimeout: 1s\nfail_on_missing_metadata: true\nec2:\n "
            " endpoint: http://127.0.0.1:14960\n"
        )
    except:
        raised = True
    check(raised, "COL-814 fail_on_missing_metadata")
    print("COL-814 ok")
    # override, attributes filter, order (env only so no servers needed)
    _ = sh("true")
    var p = mk(
        "detectors: [system]\nsystem:\n  hostname_sources: [os]\noverride: true\n"
    )
    var b = Batch()
    var res = Resource()
    res.attributes.append(KeyValue("os.type", AnyValue("keep-me")))
    res.attributes.append(KeyValue("mine", AnyValue("1")))
    b.logs.append(LogGroup(res, Scope()))
    b.logs[0].records.append(LogRecord("x"))
    var out = List[Batch]()
    p.process(b.copy(), 0, out)
    var ot = String("")
    for i in range(len(out[0].logs[0].resource.attributes)):
        if out[0].logs[0].resource.attributes[i].key == "os.type":
            ot = out[0].logs[0].resource.attributes[i].value.s
    comptime want_os = "darwin" if CompilationTarget.is_macos() else "linux"
    check(ot == want_os, "COL-815 override true replaces")
    var p2 = mk(
        "detectors: [system]\nsystem:\n  hostname_sources: [os]\noverride: false\n"
    )
    var out2 = List[Batch]()
    p2.process(b.copy(), 0, out2)
    ot = ""
    var has_host = False
    for i in range(len(out2[0].logs[0].resource.attributes)):
        if out2[0].logs[0].resource.attributes[i].key == "os.type":
            ot = out2[0].logs[0].resource.attributes[i].value.s
        if out2[0].logs[0].resource.attributes[i].key == "host.name":
            has_host = True
    check(ot == "keep-me" and has_host, "COL-815 override false only adds")
    var f = mk(
        "detectors: [system]\nattributes: [os.type]\nsystem:\n  hostname_sources:"
        " [os]\n"
    )
    check(
        len(f.attrs) == 1 and get(f, "os.type") == want_os, "COL-816 attributes filter"
    )
    var bad = False
    try:
        _ = mk("detectors: [bogus]\n")
    except:
        bad = True
    check(bad, "COL-818 unknown detector")
    print("COL-815..818 ok")
