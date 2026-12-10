"""SEC-010 (Arrow IPC zstd buffers: forged lengths and cumulative budget), SEC-040
(CR/LF/NUL in request heads), SEC-060 (opamp `tls.insecure` alone keeps certificate
verification), SEC-070 (regex: evil patterns/inputs stay linear and bounded)."""

from mojo_otel.arrow.reader import IpcReader
from mojo_otel.budget import (
    BUDGET_BLOCK_BYTES,
    budget_available,
    budget_in_flight,
    budget_init,
    budget_refused,
    budget_release,
    budget_reserve,
)
from mojo_otel.mem import Buf
from mojo_otel.collector.auth import AuthSpec, b64_encode
from mojo_otel.collector.fileglob import expand_glob
from mojo_otel.collector.extensions import _is_downgrade, _redact_url
from mojo_otel.collector.regex import Regex
from mojo_otel.collector.util import mono_ms
from mojo_otel.collector.yaml import parse_yaml
from mojo_otel.http.client import HttpClient
from mojo_otel.opamp.agent import OpampSettings
from tests.pyref.harness import check, sh


def arrow_cases() raises:
    check(sh("python3 -I tests/pyref/sec_arrow_gen.py") == 0, "generate arrow streams")
    var names = List[String]()
    names.append("huge")
    names.append("cap")
    names.append("sum")
    names.append("neg")
    var raw = List[UInt8]()
    with open("/tmp/sec_arrow/ok.arrow", "r") as f:
        raw = f.read_bytes()
    var r0 = IpcReader()
    var good = r0.read(raw)
    check(
        len(good) == 1 and good[0].num_rows == 1000,
        "SEC-010 control: genuine zstd stream reads",
    )
    for n in names:
        var data = List[UInt8]()
        with open("/tmp/sec_arrow/" + n + ".arrow", "r") as f:
            data = f.read_bytes()
        var r = IpcReader()
        var raised = False
        try:
            _ = r.read(data)
        except:
            raised = True
        check(raised, "SEC-010 forged uncompressed length '" + n + "' is rejected")
    print("SEC-010 ok")
    # SEC-104: a 1 MiB dictionary entry referenced by 300 rows would expand to 300 MiB
    var dok = List[UInt8]()
    with open("/tmp/sec_arrow/dict_ok.arrow", "r") as f:
        dok = f.read_bytes()
    var rd0 = IpcReader()
    check(len(rd0.read(dok)) == 1, "SEC-104 control: modest dictionary expansion reads")
    var dbomb = List[UInt8]()
    with open("/tmp/sec_arrow/dict_bomb.arrow", "r") as f:
        dbomb = f.read_bytes()
    var rd1 = IpcReader()
    var dr = False
    try:
        _ = rd1.read(dbomb)
    except:
        dr = True
    check(dr, "SEC-104 dictionary expansion beyond the batch budget is rejected")
    print("SEC-104 ok")
    # SEC-112: a batch with more rows than the cap
    var rok = List[UInt8]()
    with open("/tmp/sec_arrow/rows_ok.arrow", "r") as f:
        rok = f.read_bytes()
    var rd2 = IpcReader()
    check(len(rd2.read(rok)) == 1, "SEC-112 control: 1000-row batch reads")
    var rbomb = List[UInt8]()
    with open("/tmp/sec_arrow/rows_bomb.arrow", "r") as f:
        rbomb = f.read_bytes()
    var rd3 = IpcReader()
    var rr = False
    try:
        _ = rd3.read(rbomb)
    except:
        rr = True
    check(rr, "SEC-112 a batch of 5M rows is rejected")
    print("SEC-112 ok")


def http_head_cases() raises:
    var c = HttpClient()
    var bodies = List[UInt8]()
    var bad = List[String]()
    bad.append("x-a: b\r\nX-Injected: 1")
    bad.append("x-a: b\nX-Injected: 1")
    bad.append("x-a: b\x00")
    for h in bad:
        var hs = List[String]()
        hs.append(h)
        var raised = False
        var msg = String("")
        try:
            _ = c.post("http://127.0.0.1:1/x", Span(bodies), "application/json", hs)
        except e:
            raised = True
            msg = String(e)
        check(
            raised and "control character" in msg,
            "SEC-040 post header rejected before connecting: " + msg,
        )
        raised = False
        try:
            _ = c.request("GET", "http://127.0.0.1:1/x", hs, Span(bodies))
        except e:
            msg = String(e)
            raised = "control character" in msg
        check(raised, "SEC-040 request header rejected: " + msg)
        raised = False
        try:
            _ = c.get("http://127.0.0.1:1/x", hs)
        except e:
            msg = String(e)
            raised = "control character" in msg
        check(raised, "SEC-040 get header rejected: " + msg)
    var raised = False
    var msg = String("")
    try:
        _ = c.post(
            "http://127.0.0.1:1/x\r\nX-Injected: 1", Span(bodies), "application/json"
        )
    except e:
        msg = String(e)
        raised = "control character" in msg
    check(raised, "SEC-040 CRLF in the URL path rejected: " + msg)
    print("SEC-040 ok")


def opamp_tls() raises:
    var s = OpampSettings.from_config(
        parse_yaml(
            (
                "server:\n  ws:\n    endpoint: wss://h:8080/v1/opamp\n    tls:\n     "
                " insecure: true\n"
            ),
            False,
        )
    )
    check(
        not s.insecure_skip_verify,
        "SEC-060 tls.insecure alone must keep verification on",
    )
    var s2 = OpampSettings.from_config(
        parse_yaml(
            (
                "server:\n  ws:\n    endpoint: wss://h:8080/v1/opamp\n    tls:\n     "
                " insecure_skip_verify: true\n"
            ),
            False,
        )
    )
    check(s2.insecure_skip_verify, "SEC-060 insecure_skip_verify still honoured")
    print("SEC-060 ok")


def regex_cases() raises:
    var t0 = mono_ms()
    var a = String("")
    for _ in range(50000):
        a += "a"
    var evil = List[String]()
    evil.append("(a*)*b")
    evil.append("(a+)+$")
    evil.append("(a|aa)+$")
    evil.append("(.*a){20}x")
    evil.append("((a*)*)*c")
    for p in evil:
        var rx = Regex(p)
        var inp = a + "!"
        var t1 = mono_ms()
        var m = rx.search(inp)
        var dt = mono_ms() - t1
        check(dt < 20000, "SEC-070 '" + p + "' took " + String(dt) + " ms")
        _ = m
    # a huge program x huge input: refused (no match) instead of a multi-GB memo
    var rx = Regex("(a|b|c|d|e|f|g|h)+x")
    var big = String("")
    for _ in range(1 << 18):
        big += "abcdefgh"
    var t2 = mono_ms()
    _ = rx.search(big)
    check(mono_ms() - t2 < 60000, "SEC-070 large input bounded")
    # the pattern size limit
    var raised = False
    try:
        var q = String("(")
        for _ in range(300000):
            q += "a?"
        q += ")"
        _ = Regex(q)
    except:
        raised = True
    check(raised, "SEC-070 oversized program rejected")
    print("SEC-070 ok in " + String(mono_ms() - t0) + " ms")


def budget_cases() raises:
    var b = Buf(BUDGET_BLOCK_BYTES)
    var a = b.addr()
    budget_init(a, 1000)
    check(budget_reserve(a, 600), "SEC-100 reserve within the budget")
    check(not budget_reserve(a, 401), "SEC-100 reserve past the budget refused")
    check(budget_reserve(a, 400), "SEC-100 exact fit")
    check(budget_available(a) == 0 and budget_refused(a) == 1, "SEC-100 accounting")
    budget_release(a, 1000)
    check(budget_in_flight(a) == 0, "SEC-100 release returns the bytes")
    check(budget_reserve(0, 1 << 40), "SEC-100 address 0 = no budget")
    # Arrow: batch decompression draws on the shared budget and gives it back
    var raw = List[UInt8]()
    check(sh("python3 -I tests/pyref/sec_arrow_gen.py") == 0, "generate arrow")
    with open("/tmp/sec_arrow/ok.arrow", "r") as f:
        raw = f.read_bytes()
    budget_init(a, 64)
    var r1 = IpcReader()
    r1.budget_addr = a
    var raised = False
    try:
        _ = r1.read(raw)
    except e:
        raised = "budget" in String(e)
    check(raised, "SEC-100 arrow batch over the budget is refused")
    check(budget_in_flight(a) == 0, "SEC-100 arrow refusal leaves nothing reserved")
    budget_init(a, 256 << 20)
    var r2 = IpcReader()
    r2.budget_addr = a
    var got = r2.read(raw)
    check(len(got) == 1, "SEC-100 arrow batch within the budget reads")
    check(budget_in_flight(a) == 0, "SEC-100 arrow batch gives the budget back")
    _ = b.n  # keep the buffer alive until here (Mojo destroys values early)
    print("SEC-100 ok")


def forwarder_cases() raises:
    check(
        _redact_url("http://bob:s3cret@h:80/x?a=b@c") == "http://REDACTED@h:80/x?a=b@c",
        "SEC-102 userinfo redacted in the egress URL",
    )
    check(
        _redact_url("https://tok@h/x") == "https://REDACTED@h/x",
        "SEC-102 user-only userinfo redacted",
    )
    check(
        _redact_url("http://h:80/p@q") == "http://h:80/p@q",
        "SEC-102 an @ in the path is not userinfo",
    )
    check(_is_downgrade("https://a/x", "http://b/y"), "SEC-102 https->http refused")
    check(not _is_downgrade("http://a/x", "https://b/y"), "SEC-102 http->https allowed")
    check(not _is_downgrade("https://a/x", "https://b/y"), "SEC-102 https->https ok")
    print("SEC-102 ok")


def auth_cases() raises:
    var e2 = "$2a$05$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW"
    var a = AuthSpec()
    a.kind = 1
    a.max_failures = 3
    a.add_htpasswd("alice:" + e2 + "\n")
    var good = "Basic " + b64_encode(List[UInt8]("alice:U*U".as_bytes()))
    # timing equalisation: an unknown user costs bcrypt work too
    _ = a.check("Basic " + b64_encode(List[UInt8]("mallory:x".as_bytes())))
    check(
        a.dummy_computations == 1 and a.hash_computations == 0,
        "SEC-101 unknown user does dummy bcrypt work",
    )
    # targeted lockout: a third party fails as alice, the real alice still gets in
    for _i in range(3):
        _ = a.check("Basic " + b64_encode(List[UInt8]("alice:bad".as_bytes())))
    var c = a.hash_computations
    check(
        not a.check("Basic " + b64_encode(List[UInt8]("alice:bad2".as_bytes())))
        and a.hash_computations == c,
        "SEC-101 locked user: guesses within 1 s are rejected without computing",
    )
    a.fail_last[0] -= 1500  # one second later
    check(
        a.check(good),
        "SEC-101 the real user's right password gets through a lockout",
    )
    # and a guesser is still held to 1 verification per second
    for _i in range(3):
        _ = a.check("Basic " + b64_encode(List[UInt8]("alice:bad".as_bytes())))
    a.fail_last[0] -= 1500
    _ = a.check("Basic " + b64_encode(List[UInt8]("alice:bad3".as_bytes())))
    c = a.hash_computations
    _ = a.check("Basic " + b64_encode(List[UInt8]("alice:bad4".as_bytes())))
    check(a.hash_computations == c, "SEC-101 guesser throttled to 1/s while locked")
    print("SEC-101 ok")


def htpasswd_cases() raises:
    var e2 = "$2a$05$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW"
    var bad = List[String]()
    bad.append("bob:")  # empty password would accept `bob:`
    bad.append("bob:\n")
    bad.append("bob")  # no colon
    bad.append(":pw")  # empty user
    bad.append("bob:$2a$31$" + "C" * 22 + "." * 31)  # cost 31, wrong shape
    bad.append("bob:$2a$05$short")
    bad.append("bob:$2x$05$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW")
    bad.append("bob:$2a$13$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW")
    bad.append("bob:$2a$99$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW")
    for i in range(len(bad)):
        var a = AuthSpec()
        a.kind = 1
        var raised = False
        try:
            a.add_htpasswd(bad[i])
        except:
            raised = True
        check(raised, "SEC-107 htpasswd entry " + String(i) + " is rejected")
    # CRLF files, comments, blank lines, a colon inside the password
    var a = AuthSpec()
    a.kind = 1
    a.add_htpasswd("# c\r\n\r\nu:p:w\r\n")
    check(
        a.check("Basic " + b64_encode(List[UInt8]("u:p:w".as_bytes()))),
        "SEC-107 CRLF line and a password containing a colon",
    )
    check(
        not a.check("Basic " + b64_encode(List[UInt8]("u:".as_bytes())))
        and not a.check("Basic " + b64_encode(List[UInt8]("u:p".as_bytes())))
        and not a.check("Basic " + b64_encode(List[UInt8]("u".as_bytes())))
        and not a.check("Basic ")
        and not a.check("Basic !!!!"),
        "SEC-107 truncated or malformed credentials are refused",
    )
    print("SEC-107 ok")


def glob_cases() raises:
    _ = sh(
        "rm -rf /tmp/sec_glob && mkdir -p /tmp/sec_glob/d/sub && cd /tmp/sec_glob/d &&"
        " ln -s . l1 && ln -s . l2 && ln -s .. l3 && ln -s . sub/l4 && ln -s . sub/l5"
        " && echo x > f.log && echo y > sub/g.log"
    )
    var t0 = mono_ms()
    var r = expand_glob("/tmp/sec_glob/**/*.log")
    check(
        len(r) == 2 and mono_ms() - t0 < 2000,
        "SEC-108 `**` does not loop through self-referencing directory symlinks",
    )
    var r2 = expand_glob("/tmp/sec_glob/**")
    check(len(r2) < 100, "SEC-108 trailing `**` is bounded on symlink loops")
    _ = sh("rm -rf /tmp/sec_glob")
    print("SEC-108 ok")


def main() raises:
    glob_cases()
    htpasswd_cases()
    budget_cases()
    auth_cases()
    forwarder_cases()
    arrow_cases()
    http_head_cases()
    opamp_tls()
    regex_cases()
