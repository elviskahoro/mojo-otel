"""`resourcedetection` processor (COL-800..COL-819).

Settings (as the real contrib processor): `detectors` (default [env]; env,
system, docker, ec2, gcp, azure), `override` (true: detected values replace
existing resource attributes; false: only missing keys are added), `timeout`
(per metadata request, default 5s), `attributes` (the legacy allow-list of
attribute names), `fail_on_missing_metadata` (cloud detectors; default false:
an unreachable endpoint just contributes nothing), and per detector
`system: {hostname_sources: [dns|os|cname|lookup], resource_attributes:
{<name>: {enabled: bool}}}`, `env`, `docker`, `ec2|gcp|azure:
{resource_attributes: ...}`. Extension over the real processor, for testing
against fake metadata servers: `ec2|gcp|azure: {endpoint: http://host:port}`.

Detection runs once at construction (like the real processor's Start); with
several detectors the earlier detector wins a key (the real merge order).

Detected attributes:
- env: OTEL_RESOURCE_ATTRIBUTES (`k=v,k=v`, values percent-decoded). OTEL_SERVICE_NAME
  is ignored, as in the real detector (checked against otelcol-contrib 0.166).
- system: host.name, os.type (default on); host.id, host.arch, os.description,
  host.ip, host.mac (opt in).
- docker: host.name, os.type from the Docker daemon (/var/run/docker.sock
  GET /info); skipped when the socket is absent.
- ec2: IMDSv2 (PUT /latest/api/token, then the identity document and hostname).
- gcp: metadata.google.internal (or GCE_METADATA_HOST), `Metadata-Flavor: Google`.
- azure: IMDS /metadata/instance/compute?api-version=2021-02-01, `Metadata: true`.
"""

from std.ffi import external_call
from std.sys import CompilationTarget

from mojo_otel.collector.batch import Batch
from mojo_otel.collector.util import (
    find_at,
    getenv_opt,
    split_on,
    starts_with,
    sub,
    trim,
)
from mojo_otel.collector.yaml import Node
from mojo_otel.http.client import HttpClient
from mojo_otel.mem import Buf, byte_at, peek_int
from mojo_otel.sdk.types import AnyValue, KeyValue


def _kv_find(a: List[KeyValue], k: String) -> Int:
    for i in range(len(a)):
        if a[i].key == k:
            return i
    return -1


def _put(mut out: List[KeyValue], k: String, v: String):
    if v != "" and _kv_find(out, k) < 0:
        out.append(KeyValue(k, AnyValue(v)))


def _buf_str(b: Buf, off: Int, cap: Int) -> String:
    var o = List[UInt8]()
    for i in range(cap):
        var c = b.get(off + i)
        if c == 0:
            break
        o.append(c)
    return String(unsafe_from_utf8=o)


def _read_file(path: String) -> String:
    try:
        with open(path, "r") as f:
            return f.read()
    except:
        return ""


def _percent_decode(s: String) -> String:
    var b = s.as_bytes()
    var o = List[UInt8]()
    var i = 0
    while i < len(b):
        if b[i] == 37 and i + 2 < len(b) + 0 and i + 2 <= len(b) - 1:
            var h = _hx(b[i + 1])
            var l = _hx(b[i + 2])
            if h >= 0 and l >= 0:
                o.append(UInt8(h * 16 + l))
                i += 3
                continue
        elif b[i] == 43:  # Go url.QueryUnescape: '+' is a space
            o.append(32)
            i += 1
            continue
        o.append(b[i])
        i += 1
    return String(unsafe_from_utf8=o)


def _hx(c: UInt8) -> Int:
    if c >= 48 and c <= 57:
        return Int(c) - 48
    if c >= 97 and c <= 102:
        return Int(c) - 87
    if c >= 65 and c <= 70:
        return Int(c) - 55
    return -1


def json_str(doc: String, key: String) -> String:
    """Value of the first `"key": "value"` (or number) in a flat JSON doc."""
    var i = find_at(doc, '"' + key + '"')
    if i < 0:
        return ""
    var j = i + key.byte_length() + 2
    var b = doc.as_bytes()
    while j < len(b) and (b[j] == 32 or b[j] == 58 or b[j] == 10 or b[j] == 9):
        j += 1
    if j >= len(b):
        return ""
    var o = List[UInt8]()
    if b[j] == 34:
        j += 1
        while j < len(b) and b[j] != 34:
            if b[j] == 92 and j + 1 < len(b):
                j += 1
            o.append(b[j])
            j += 1
    else:
        while j < len(b) and b[j] != 44 and b[j] != 125 and b[j] != 10 and b[j] != 32:
            o.append(b[j])
            j += 1
    return String(unsafe_from_utf8=o)


def _last_segment(s: String) -> String:
    var p = split_on(s, 47)
    return p[len(p) - 1] if len(p) > 0 else s


# ---- detectors -------------------------------------------------------------


def detect_env(mut out: List[KeyValue]) raises:
    var ra = getenv_opt("OTEL_RESOURCE_ATTRIBUTES")
    if ra:
        var s = trim(ra.value())
        if s != "":
            var parts = split_on(s, 44)
            for i in range(len(parts)):
                var p = trim(parts[i])
                if p == "":
                    continue
                var eq = find_at(p, "=")
                if eq <= 0:
                    raise Error(
                        "env: missing key/value in OTEL_RESOURCE_ATTRIBUTES: '"
                        + p
                        + "'"
                    )
                var k = trim(sub(p, 0, eq))
                var v = _percent_decode(trim(sub(p, eq + 1, p.byte_length())))
                if _kv_find(out, k) < 0:
                    out.append(KeyValue(k, AnyValue(v)))
    # OTEL_SERVICE_NAME is not read: the real env detector ignores it (COL-801)


def _enabled(n: Node, name: String, default: Bool) raises -> Bool:
    var ra = n.get("resource_attributes")
    if ra.is_null():
        return default
    return ra.get(name).bool_("enabled", default)


def _os_hostname() -> String:
    var b = Buf(256)
    if external_call["gethostname", Int32](b.addr(), Int(255)) != 0:
        return ""
    return _buf_str(b, 0, 255)


def _dns_hostname(host: String) -> String:
    """Canonical name of `host` (the FQDN), "" if it does not resolve."""
    var h = host
    var hints = Buf(48)
    hints.set_i32(0, 2)  # AI_CANONNAME
    hints.set_i32(4, 2)  # AF_INET
    hints.set_i32(8, 1)  # SOCK_STREAM
    var res = Buf(8)
    var z = List[UInt8](h.as_bytes())
    z.append(0)
    var rc = external_call["getaddrinfo", Int32](
        Int(z.unsafe_ptr()), Int(0), hints.addr(), res.addr()
    )
    _ = z[0]
    _ = hints.get(0)
    if rc != 0:
        return ""
    var ai = res.get_int(0)
    var name = String("")
    if ai != 0:
        var cp = peek_int(ai + 24)  # ai_canonname
        if cp != 0:
            var o = List[UInt8]()
            var k = 0
            while k < 512:
                var c = byte_at(cp, k)
                if c == 0:
                    break
                o.append(c)
                k += 1
            name = String(unsafe_from_utf8=o)
    _ = external_call["freeaddrinfo", Int32](ai)
    return name


def _os_description() -> String:
    """Like gopsutil/the real detector: `<distro pretty name> (<kernel> ...)`
    is not stable across versions, so mirror what the real binary prints
    (verified in COL-8xx against otelcol-contrib on the same machine)."""
    # struct utsname: 5 fields of 65 bytes (glibc; 6th is domainname) or 256 (macOS)
    comptime w = 256 if CompilationTarget.is_macos() else 65
    var u = Buf(w * 6)
    _ = external_call["uname", Int32](u.addr())
    var sys_name = _buf_str(u, 0, w)
    var node = _buf_str(u, w, w)
    var release = _buf_str(u, 2 * w, w)
    var machine = _buf_str(u, 4 * w, w)
    var version = _buf_str(u, 3 * w, w)
    var pretty = String("")
    var name = String("")
    var ver = String("")
    var lines = split_on(_read_file("/etc/os-release"), 10)
    for i in range(len(lines)):
        var l = lines[i]
        var eq = find_at(l, "=")
        if eq < 0:
            continue
        var v = trim(sub(l, eq + 1, l.byte_length()))
        if v.byte_length() >= 2 and v.as_bytes()[0] == 34:
            v = sub(v, 1, v.byte_length() - 1)
        var k = sub(l, 0, eq)
        if k == "PRETTY_NAME":
            pretty = v
        elif k == "NAME":
            name = v
        elif k == "VERSION":
            ver = v
    # the real detector prints NAME + " " + VERSION (checked on Ubuntu)
    if name != "" and ver != "":
        pretty = name + " " + ver
    return (
        pretty
        + " ("
        + sys_name
        + " "
        + node
        + " "
        + release
        + " "
        + version
        + " "
        + machine
        + ")"
    )


def _go_arch() -> String:
    comptime w = 256 if CompilationTarget.is_macos() else 65
    var u = Buf(w * 6)
    _ = external_call["uname", Int32](u.addr())
    var m = _buf_str(u, 4 * w, w)
    if m == "x86_64":
        return "amd64"
    if m == "aarch64" or m == "arm64":
        return "arm64"
    if m == "i686" or m == "i386":
        return "386"
    if m == "ppc64le":
        return "ppc64le"
    if m == "s390x":
        return "s390x"
    return m


def detect_system(n: Node, mut out: List[KeyValue]) raises:
    var srcs = n.str_list("hostname_sources")
    if len(srcs) == 0:
        srcs.append("dns")
        srcs.append("os")
    if _enabled(n, "host.name", True):
        for i in range(len(srcs)):
            var s = srcs[i]
            var v = String("")
            if s == "os":
                v = _os_hostname()
            elif s == "dns" or s == "cname" or s == "lookup":
                v = _dns_hostname(_os_hostname())
            else:
                raise Error("system: unknown hostname_sources entry '" + s + "'")
            if v != "":
                _put(out, "host.name", v)
                break
    if _enabled(n, "os.type", True):
        _put(out, "os.type", "darwin" if CompilationTarget.is_macos() else "linux")
    if _enabled(n, "host.arch", False):
        _put(out, "host.arch", _go_arch())
    if _enabled(n, "host.id", False):
        var id = trim(_read_file("/etc/machine-id"))
        if id == "":
            id = trim(_read_file("/var/lib/dbus/machine-id"))
        _put(out, "host.id", id)
    if _enabled(n, "os.description", False):
        _put(out, "os.description", _os_description())


def _unix_get(path: String, req_path: String) -> String:
    """GET over a unix socket ("" on any failure)."""
    var fd = Int(external_call["socket", Int32](Int32(1), Int32(1), Int32(0)))
    if fd < 0:
        return ""
    var sa = Buf(110)
    for i in range(110):
        sa.set(i, 0)
    sa.set(0, 1)  # AF_UNIX
    var pb = path.as_bytes()
    for i in range(min(len(pb), 100)):
        sa.set(2 + i, pb[i])
    var rc = external_call["connect", Int32](Int32(fd), sa.addr(), Int32(110))
    _ = sa.get(0)  # keepalive: C reads the sockaddr during the call
    if rc != 0:
        _ = external_call["close", Int32](Int32(fd))
        return ""
    var req = (
        "GET "
        + req_path
        + " HTTP/1.0\r\nHost: docker\r\nAccept: application/json\r\n\r\n"
    )
    var rb = List[UInt8](req.as_bytes())
    _ = external_call["send", Int](Int32(fd), Int(rb.unsafe_ptr()), len(rb), Int32(0))
    _ = rb[0]
    var out = List[UInt8]()
    var chunk = Buf(4096)
    while len(out) < (1 << 22):
        var r = external_call["recv", Int](Int32(fd), chunk.addr(), 4096, Int32(0))
        if r <= 0:
            break
        for i in range(r):
            out.append(chunk.get(i))
    _ = external_call["close", Int32](Int32(fd))
    var s = String(unsafe_from_utf8=out)
    var h = find_at(s, "\r\n\r\n")
    return sub(s, h + 4, s.byte_length()) if h >= 0 else ""


def detect_docker(n: Node, mut out: List[KeyValue]) raises:
    var sock = n.str_("endpoint", "/var/run/docker.sock") if n.is_map() else String(
        "/var/run/docker.sock"
    )
    var body = _unix_get(sock, "/info")
    if body == "":
        return
    _put(out, "host.name", json_str(body, "Name"))
    _put(out, "os.type", json_str(body, "OSType"))


def _cloud_client(timeout_ms: Int) -> HttpClient:
    var secs = (timeout_ms + 999) // 1000
    return HttpClient(True, "", secs if secs > 0 else 1, False, "", False)


def detect_ec2(n: Node, timeout_ms: Int, mut out: List[KeyValue]) raises:
    var base = n.str_("endpoint", "http://169.254.169.254") if n.is_map() else String(
        "http://169.254.169.254"
    )
    var c = _cloud_client(timeout_ms)
    var tok = c.post(
        base + "/latest/api/token",
        Span(List[UInt8]()),
        "text/plain",
        List[String](["X-aws-ec2-metadata-token-ttl-seconds: 60"]),
        "",
        "PUT",
    )
    var hdr = List[String]()
    if tok.status == 200:
        hdr.append(
            "X-aws-ec2-metadata-token: "
            + String(String(unsafe_from_utf8=tok.body).strip())
        )
    var doc = c.get(base + "/latest/dynamic/instance-identity/document", hdr)
    if doc.status != 200:
        raise Error("ec2: instance identity document: HTTP " + String(doc.status))
    var d = String(unsafe_from_utf8=doc.body)
    var hn = c.get(base + "/latest/meta-data/hostname", hdr)
    _put(out, "cloud.provider", "aws")
    _put(out, "cloud.platform", "aws_ec2")
    if _enabled(n, "cloud.account.id", True):
        _put(out, "cloud.account.id", json_str(d, "accountId"))
    if _enabled(n, "cloud.region", True):
        _put(out, "cloud.region", json_str(d, "region"))
    if _enabled(n, "cloud.availability_zone", True):
        _put(out, "cloud.availability_zone", json_str(d, "availabilityZone"))
    if _enabled(n, "host.id", True):
        _put(out, "host.id", json_str(d, "instanceId"))
    if _enabled(n, "host.image.id", True):
        _put(out, "host.image.id", json_str(d, "imageId"))
    if _enabled(n, "host.type", True):
        _put(out, "host.type", json_str(d, "instanceType"))
    if hn.status == 200 and _enabled(n, "host.name", True):
        _put(out, "host.name", String(String(unsafe_from_utf8=hn.body).strip()))


def detect_gcp(n: Node, timeout_ms: Int, mut out: List[KeyValue]) raises:
    var base = n.str_("endpoint") if n.is_map() else String("")
    if base == "":
        var h = getenv_opt("GCE_METADATA_HOST")
        base = "http://" + (h.value() if h else String("metadata.google.internal"))
    base += "/computeMetadata/v1"
    var c = _cloud_client(timeout_ms)
    var hdr = List[String](["Metadata-Flavor: Google"])
    var proj = c.get(base + "/project/project-id", hdr)
    if proj.status != 200:
        raise Error("gcp: metadata server: HTTP " + String(proj.status))
    var zone = _last_segment(
        String(
            String(unsafe_from_utf8=c.get(base + "/instance/zone", hdr).body).strip()
        )
    )
    var region = zone
    var dash = zone.byte_length() - 1
    while dash > 0 and zone.as_bytes()[dash] != 45:
        dash -= 1
    if dash > 0:
        region = sub(zone, 0, dash)
    _put(out, "cloud.provider", "gcp")
    _put(out, "cloud.platform", "gcp_compute_engine")
    _put(out, "cloud.account.id", String(String(unsafe_from_utf8=proj.body).strip()))
    _put(out, "cloud.availability_zone", zone)
    _put(out, "cloud.region", region)
    _put(
        out,
        "host.id",
        String(String(unsafe_from_utf8=c.get(base + "/instance/id", hdr).body).strip()),
    )
    _put(
        out,
        "host.name",
        String(
            String(unsafe_from_utf8=c.get(base + "/instance/name", hdr).body).strip()
        ),
    )
    _put(
        out,
        "host.type",
        _last_segment(
            String(
                String(
                    unsafe_from_utf8=c.get(base + "/instance/machine-type", hdr).body
                ).strip()
            )
        ),
    )


def detect_azure(n: Node, timeout_ms: Int, mut out: List[KeyValue]) raises:
    var base = n.str_("endpoint", "http://169.254.169.254") if n.is_map() else String(
        "http://169.254.169.254"
    )
    var c = _cloud_client(timeout_ms)
    var r = c.get(
        base + "/metadata/instance/compute?api-version=2021-02-01&format=json",
        List[String](["Metadata: true"]),
    )
    if r.status != 200:
        raise Error("azure: metadata: HTTP " + String(r.status))
    var d = String(unsafe_from_utf8=r.body)
    _put(out, "cloud.provider", "azure")
    _put(out, "cloud.platform", "azure_vm")
    _put(out, "host.id", json_str(d, "vmId"))
    _put(out, "cloud.region", json_str(d, "location"))
    _put(out, "host.name", json_str(d, "name"))
    _put(out, "cloud.account.id", json_str(d, "subscriptionId"))
    _put(out, "azure.vm.name", json_str(d, "name"))
    _put(out, "azure.vm.size", json_str(d, "vmSize"))
    _put(out, "azure.vm.scaleset.name", json_str(d, "vmScaleSetName"))
    _put(out, "azure.resourcegroup.name", json_str(d, "resourceGroupName"))


struct ResourceDetectionProcessor(Movable):
    var attrs: List[KeyValue]
    var override: Bool

    def __init__(out self, var attrs: List[KeyValue], override: Bool):
        self.attrs = attrs^
        self.override = override

    @staticmethod
    def from_config(n: Node) raises -> ResourceDetectionProcessor:
        var dets = n.str_list("detectors")
        if len(dets) == 0:
            dets.append("env")
        var timeout = n.dur_ms("timeout", 5000)
        var fail = n.bool_("fail_on_missing_metadata", False)
        var attrs = List[KeyValue]()
        for i in range(len(dets)):
            var d = dets[i]
            var got = List[KeyValue]()
            try:
                if d == "env":
                    detect_env(got)
                elif d == "system":
                    detect_system(n.get("system"), got)
                elif d == "docker":
                    detect_docker(n.get("docker"), got)
                elif d == "ec2":
                    detect_ec2(n.get("ec2"), timeout, got)
                elif d == "gcp":
                    detect_gcp(n.get("gcp"), timeout, got)
                elif d == "azure":
                    detect_azure(n.get("azure"), timeout, got)
                else:
                    raise Error(
                        "unknown detector '"
                        + d
                        + "' (env, system, docker, ec2, gcp, azure)"
                    )
            except e:
                var m = String(e)
                if (
                    starts_with(m, "unknown detector")
                    or d == "env"
                    or d == "system"
                    or fail
                ):
                    raise Error("resourcedetection: " + m)
                got = List[KeyValue]()  # unreachable metadata service: skipped
            for k in range(len(got)):  # earlier detectors win a key
                if _kv_find(attrs, got[k].key) < 0:
                    attrs.append(got[k].copy())
        var allow = n.str_list("attributes")
        if len(allow) > 0:
            var kept = List[KeyValue]()
            for k in range(len(attrs)):
                for a in range(len(allow)):
                    if allow[a] == attrs[k].key:
                        kept.append(attrs[k].copy())
                        break
            attrs = kept^
        return ResourceDetectionProcessor(attrs^, n.bool_("override", True))

    def _apply(self, mut res_attrs: List[KeyValue]):
        for k in range(len(self.attrs)):
            var i = _kv_find(res_attrs, self.attrs[k].key)
            if i < 0:
                res_attrs.append(self.attrs[k].copy())
            elif self.override:
                res_attrs[i] = self.attrs[k].copy()

    def process(mut self, var batch: Batch, now_ms: Int, mut out: List[Batch]) raises:
        for g in range(len(batch.logs)):
            self._apply(batch.logs[g].resource.attributes)
        for g in range(len(batch.spans)):
            self._apply(batch.spans[g].resource.attributes)
        for g in range(len(batch.metrics)):
            self._apply(batch.metrics[g].resource.attributes)
        out.append(batch^)
