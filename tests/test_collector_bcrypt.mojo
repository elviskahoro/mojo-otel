"""COL-1500..COL-1503: bcrypt for the basicauth extension.

COL-1500 bcrypt (`$2a$`/`$2b$`/`$2y$`) matches known vectors (jBCrypt/OpenBSD)
and python `bcrypt` hashes of random costs and passwords (empty, unicode,
72 bytes); COL-1501 wrong passwords, malformed hashes, cost out of range and
a password over 72 bytes equals its 72-byte prefix (Go/OpenBSD); COL-1502 bcrypt base64 round trip;
COL-1504 a flood of bad logins stalls unrelated traffic for a bounded time
(tests/pyref/bcrypt_flood.py, real binary); COL-1503 AuthSpec: bcrypt entries load, the cost cap rejects a hash that is too
expensive at startup, a verified credential is cached, repeated failures lock the
user out without computing."""

from mojo_otel.collector.auth import AuthSpec, b64_encode
from mojo_otel.collector.bcrypt import (
    bcrypt_b64_decode,
    bcrypt_b64_encode,
    bcrypt_cost,
    bcrypt_hash,
)
from mojo_otel.collector.util import mono_ms, split_on, sub, trim
from tests.pyref.harness import check, read_text, sh


def unhex(h: String) -> String:
    var b = h.as_bytes()
    var out = List[UInt8]()
    for i in range(0, len(b), 2):
        var hi = Int(b[i]) - (48 if b[i] < 58 else 87)
        var lo = Int(b[i + 1]) - (48 if b[i + 1] < 58 else 87)
        out.append(UInt8(hi * 16 + lo))
    return String(unsafe_from_utf8=out)


def main() raises:
    var e1 = "$2a$06$DCq7YPn5Rq63x1Lad4cll.TV4S6ytwfsfvkgY8jIucDrjc8deX1s."
    check(
        bcrypt_hash("", e1) == e1,
        "COL-1500 vector empty password: " + bcrypt_hash("", e1),
    )
    var e2 = "$2a$05$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW"
    check(
        bcrypt_hash("U*U", e2) == e2, "COL-1500 vector U*U: " + bcrypt_hash("U*U", e2)
    )
    check(bcrypt_cost(e2) == 5 and bcrypt_cost(e1) == 6, "COL-1500 cost parse")
    check(bcrypt_hash("U*V", e2) != e2, "COL-1501 wrong password differs")
    check(
        bcrypt_cost("$2x$05$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW")
        == -1,
        "COL-1501 $2x$ rejected",
    )
    check(
        bcrypt_cost("$2a$03$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW")
        == -1,
        "COL-1501 cost 3 rejected",
    )
    check(
        bcrypt_cost("$2a$05$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOe")
        == -1,
        "COL-1501 short hash rejected",
    )
    check(
        bcrypt_cost("$2a$05$CCCCCCCCCCCCCCCCCCCC!.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW")
        == -1,
        "COL-1501 bad salt char rejected",
    )
    check(
        bcrypt_hash("x" * 73, e2) == bcrypt_hash("x" * 72, e2),
        "COL-1501 only the first 72 bytes of a password count",
    )
    var raw = List[UInt8]()
    for i in range(23):
        raw.append(UInt8(i * 11 + 3))
    var enc = bcrypt_b64_encode(raw)
    var back = bcrypt_b64_decode(enc, 23)
    check(
        enc.byte_length() == 31
        and Bool(back)
        and len(back.value()) == 23
        and back.value()[22] == raw[22]
        and back.value()[0] == raw[0],
        "COL-1502 bcrypt base64 round trip",
    )
    check(
        sh("python3 -I tests/pyref/bcrypt_vectors.py /tmp/col_bc_vectors.txt") == 0,
        "python bcrypt vectors",
    )
    var n = 0
    for ln in split_on(read_text("/tmp/col_bc_vectors.txt"), 10):
        var t = trim(ln)
        if t.byte_length() == 0:
            continue
        var parts = split_on(t, 32)
        var pw = unhex(sub(parts[0], 1, parts[0].byte_length()))
        check(
            bcrypt_hash(pw, parts[1]) == parts[1],
            "COL-1500 python bcrypt vector " + String(n) + " " + parts[1],
        )
        check(
            bcrypt_hash("!" + pw, parts[1]) != parts[1],
            "COL-1501 python vector wrong pw " + String(n),
        )
        n += 1
    check(n == 9, "COL-1500 nine python vectors")

    # COL-1503: AuthSpec behaviour
    var a = AuthSpec()
    a.kind = 1
    a.max_failures = 3
    a.add_htpasswd("alice:" + e2 + "\nbob:plain\n")
    check(len(a.users) == 2, "COL-1503 bcrypt entry loads")
    var good = "Basic " + b64("alice:U*U")
    check(a.check(good), "COL-1503 bcrypt credentials accepted")
    var t0 = mono_ms()
    for _i in range(200):
        _ = a.check(good)
    check(
        a.hash_computations == 1,
        "COL-1503 repeated valid credentials are cached, computed "
        + String(a.hash_computations),
    )
    check(mono_ms() - t0 < 500, "COL-1503 200 cached checks are fast")
    check(a.check("Basic " + b64("bob:plain")), "COL-1503 plain entry still works")
    for _i in range(3):
        check(
            not a.check("Basic " + b64("alice:wrong")),
            "COL-1503 wrong password rejected",
        )
    var c = a.hash_computations
    check(
        not a.check("Basic " + b64("alice:wrong2")),
        "COL-1503 locked-out attempt rejected",
    )
    check(
        a.hash_computations == c,
        "COL-1503 locked out user is rejected without computing",
    )
    check(a.check(good), "COL-1503 cached valid credentials still pass during lockout")
    var capped = False
    try:
        var b = AuthSpec()
        b.kind = 1
        b.max_cost = 4
        b.add_htpasswd("x:" + e2)
    except err:
        capped = "cost" in String(err)
    check(capped, "COL-1503 hash above the cost cap rejected at startup")
    if sh('test -n "$MOJO_OTELCOL_BIN"') == 0:
        check(
            sh("python3 -I tests/pyref/bcrypt_flood.py /tmp/col_bc_flood") == 0,
            (
                "COL-1504 bad-login flood: bounded stall, limiter engages (see output"
                " above)"
            ),
        )
    print("COL-1500..1504 ok")


def b64(s: String) -> String:
    return b64_encode(List[UInt8](s.as_bytes()))
