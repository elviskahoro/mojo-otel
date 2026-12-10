"""Authenticator extensions (COL-1200..COL-1219): `basicauth`, `bearertokenauth`
and `headers_setter`, server side (receivers) and client side (exporters).

`basicauth`
    server: `htpasswd: {file: <path>, inline: "<user>:<password-or-hash>\\n..."}`;
            hashes: `$2a$`/`$2b$`/`$2y$` (bcrypt, cost 4..max_bcrypt_cost),
            `$apr1$` (Apache MD5), `{SHA}` (base64 SHA-1), plain text.
            htpasswd tuning: `max_bcrypt_cost` (12; entries above it are
            rejected at startup, hard limit 16), `max_failures` (10 per
            `failure_window`, 60 s, per user, then the user is throttled to one attempt per second
            for the rest of the window without computing), `cache_ttl` (5 m;
            verified credentials are cached keyed by a SHA-256 of
            user, password and hash), `bcrypt_budget` (500 ms of bcrypt
            compute per second; excess uncached attempts are rejected).
    client: `client_auth: {username, password}` -> `Authorization: Basic ...`
`bearertokenauth`
    `scheme` (Bearer), `token`, `tokens` (server: any of them), `filename`
    (token read from the file at startup). Client sends the first token.
`headers_setter`
    `headers: [{key, value | default_value, action: insert|update|upsert|delete}]`
    (static values only; `from_context` / `from_attribute` need per-request
    metadata and are rejected).
Receivers use `auth: {authenticator: <id>}` under `protocols.http|grpc`
(HTTP 401 + `WWW-Authenticate`, gRPC UNAUTHENTICATED); exporters use `auth:` in
their own settings.
"""

from std.math import sin

from mojo_otel.collector.bcrypt import bcrypt_cost, bcrypt_hash
from mojo_otel.collector.config import CollectorConfig, ComponentDef, Kind
from mojo_otel.collector.sha256 import sha256_hex
from mojo_otel.collector.util import (
    find_at,
    from_bytes,
    lower,
    mono_ms,
    split_on,
    starts_with,
    sub,
    trim,
)
from mojo_otel.collector.yaml import Node
from mojo_otel.opamp.ws import sha1


# ---- MD5 (RFC 1321) ----
def md5(data: Span[UInt8, _]) -> List[UInt8]:
    var m = UInt64(0xFFFFFFFF)
    var shifts = List[Int]()
    var rows: List[Int] = [7, 12, 17, 22, 5, 9, 14, 20, 4, 11, 16, 23, 6, 10, 15, 21]
    for r in range(4):
        for _k in range(4):
            for c in range(4):
                shifts.append(rows[r * 4 + c])
    var k = List[UInt64]()
    for i in range(64):
        var v = sin(Float64(i + 1))
        if v < 0.0:
            v = -v
        k.append(UInt64(v * 4294967296.0))
    var a0 = UInt64(0x67452301)
    var b0 = UInt64(0xEFCDAB89)
    var c0 = UInt64(0x98BADCFE)
    var d0 = UInt64(0x10325476)
    var msg = List[UInt8](capacity=len(data) + 72)
    for i in range(len(data)):
        msg.append(data[i])
    msg.append(0x80)
    while len(msg) % 64 != 56:
        msg.append(0)
    var bits = UInt64(len(data)) * 8
    for i in range(8):
        msg.append(UInt8((bits >> UInt64(8 * i)) & 0xFF))
    var off = 0
    while off < len(msg):
        var w = List[UInt64]()
        for t in range(16):
            w.append(
                UInt64(msg[off + 4 * t])
                | (UInt64(msg[off + 4 * t + 1]) << 8)
                | (UInt64(msg[off + 4 * t + 2]) << 16)
                | (UInt64(msg[off + 4 * t + 3]) << 24)
            )
        var a = a0
        var b = b0
        var c = c0
        var d = d0
        for i in range(64):
            var f: UInt64
            var g: Int
            if i < 16:
                f = (b & c) | ((~b & m) & d)
                g = i
            elif i < 32:
                f = (d & b) | ((~d & m) & c)
                g = (5 * i + 1) % 16
            elif i < 48:
                f = b ^ c ^ d
                g = (3 * i + 5) % 16
            else:
                f = c ^ (b | (~d & m))
                g = (7 * i) % 16
            f = (f + a + k[i] + w[g]) & m
            a = d
            d = c
            c = b
            var s = UInt64(shifts[i])
            b = (b + (((f << s) | (f >> (UInt64(32) - s))) & m)) & m
        a0 = (a0 + a) & m
        b0 = (b0 + b) & m
        c0 = (c0 + c) & m
        d0 = (d0 + d) & m
        off += 64
    var out = List[UInt8]()
    var hs: List[UInt64] = [a0, b0, c0, d0]
    for h in hs:
        for i in range(4):
            out.append(UInt8((h >> UInt64(8 * i)) & 0xFF))
    return out^


def _cat(mut dst: List[UInt8], src: List[UInt8]):
    for b in src:
        dst.append(b)


def _cat_s(mut dst: List[UInt8], s: String):
    for b in s.as_bytes():
        dst.append(b)


def apr1_hash(pw: String, salt: String) -> String:
    """Apache `$apr1$` MD5 crypt: the part after `$apr1$<salt>$`."""
    var p = List[UInt8](pw.as_bytes())
    var sl = List[UInt8](salt.as_bytes())
    var alt = List[UInt8]()
    _cat(alt, p)
    _cat(alt, sl)
    _cat(alt, p)
    var fin = md5(Span(alt))
    var ctx = List[UInt8]()
    _cat(ctx, p)
    _cat_s(ctx, "$apr1$")
    _cat(ctx, sl)
    var pl = len(p)
    while pl > 0:
        var n = 16 if pl > 16 else pl
        for i in range(n):
            ctx.append(fin[i])
        pl -= 16
    var i = len(p)
    while i > 0:
        if (i & 1) != 0:
            ctx.append(0)
        else:
            ctx.append(p[0])
        i >>= 1
    fin = md5(Span(ctx))
    for r in range(1000):
        var c1 = List[UInt8]()
        if (r & 1) != 0:
            _cat(c1, p)
        else:
            _cat(c1, fin)
        if r % 3 != 0:
            _cat(c1, sl)
        if r % 7 != 0:
            _cat(c1, p)
        if (r & 1) != 0:
            _cat(c1, fin)
        else:
            _cat(c1, p)
        fin = md5(Span(c1))
    var t = (
        "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".as_bytes()
    )
    var o = List[UInt8]()
    var groups: List[Int] = [0, 6, 12, 1, 7, 13, 2, 8, 14, 3, 9, 15, 4, 10, 5]
    for gi in range(5):
        var v = (
            (Int(fin[groups[gi * 3]]) << 16)
            | (Int(fin[groups[gi * 3 + 1]]) << 8)
            | Int(fin[groups[gi * 3 + 2]])
        )
        for _c in range(4):
            o.append(t[v & 63])
            v >>= 6
    var v = Int(fin[11])
    for _c in range(2):
        o.append(t[v & 63])
        v >>= 6
    return String(unsafe_from_utf8=o)


def b64_encode(d: List[UInt8]) -> String:
    var t = (
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".as_bytes()
    )
    var o = List[UInt8]()
    var i = 0
    while i < len(d):
        var n = (
            (Int(d[i]) << 16)
            | ((Int(d[i + 1]) << 8) if i + 1 < len(d) else 0)
            | (Int(d[i + 2]) if i + 2 < len(d) else 0)
        )
        o.append(t[(n >> 18) & 63])
        o.append(t[(n >> 12) & 63])
        o.append(t[(n >> 6) & 63] if i + 1 < len(d) else 61)
        o.append(t[n & 63] if i + 2 < len(d) else 61)
        i += 3
    return String(unsafe_from_utf8=o)


def b64_decode(s: String) -> Optional[List[UInt8]]:
    """Standard base64 (padding optional); None on invalid input."""
    var out = List[UInt8]()
    var acc = 0
    var nbits = 0
    for c in s.as_bytes():
        var v = -1
        if c >= 65 and c <= 90:
            v = Int(c) - 65
        elif c >= 97 and c <= 122:
            v = Int(c) - 97 + 26
        elif c >= 48 and c <= 57:
            v = Int(c) - 48 + 52
        elif c == 43:
            v = 62
        elif c == 47:
            v = 63
        elif c == 61:
            break
        if v < 0:
            return None
        acc = (acc << 6) | v
        nbits += 6
        if nbits >= 8:
            nbits -= 8
            out.append(UInt8((acc >> nbits) & 0xFF))
    return out^


def _ct_eq(a: String, b: String) -> Bool:
    var x = a.as_bytes()
    var y = b.as_bytes()
    var diff = len(x) ^ len(y)
    for i in range(min(len(x), len(y))):
        diff |= Int(x[i] ^ y[i])
    return diff == 0


def _read_text(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


struct AuthSpec(Copyable, Movable):
    """What a receiver enforces / an exporter sends. kind: 0 none, 1 basic,
    2 bearer, 3 headers_setter."""

    var kind: Int
    var id: String
    var users: List[String]
    var secrets: List[String]  # plain text, `{SHA}...` or `$apr1$...`
    var tokens: List[String]
    var scheme: String
    var client_user: String
    var client_pass: String
    var set_keys: List[String]
    var set_values: List[String]
    var set_actions: List[String]
    # bcrypt protection (server mode)
    var max_cost: Int
    var max_failures: Int
    var fail_window_ms: Int
    var cache_ttl_ms: Int
    var budget_ms: Int
    var cache_keys: List[String]
    var cache_exp: List[Int]
    var cache_pos: Int
    var fail_users: List[String]
    var fail_count: List[Int]
    var fail_start: List[Int]
    var fail_lock: List[Int]
    var fail_last: List[Int]  # time of the last verification of a failing user
    var budget_start: Int
    var budget_spent: Int
    var hash_computations: Int
    var dummy_computations: Int  # SEC-101 equalising work for unknown users

    def __init__(out self):
        self.kind = 0
        self.id = ""
        self.users = List[String]()
        self.secrets = List[String]()
        self.tokens = List[String]()
        self.scheme = "Bearer"
        self.client_user = ""
        self.client_pass = ""
        self.set_keys = List[String]()
        self.set_values = List[String]()
        self.set_actions = List[String]()
        self.max_cost = 12
        self.max_failures = 10
        self.fail_window_ms = 60000
        self.cache_ttl_ms = 300000
        self.budget_ms = 500
        self.cache_keys = List[String]()
        self.cache_exp = List[Int]()
        self.cache_pos = 0
        self.fail_users = List[String]()
        self.fail_count = List[Int]()
        self.fail_start = List[Int]()
        self.fail_lock = List[Int]()
        self.fail_last = List[Int]()
        self.budget_start = 0
        self.budget_spent = 0
        self.hash_computations = 0
        self.dummy_computations = 0

    def enabled(self) -> Bool:
        return self.kind != 0

    def add_htpasswd(mut self, text: String) raises:
        for ln in split_on(text, 10):
            var line = trim(ln)
            if line.byte_length() == 0 or starts_with(line, "#"):
                continue
            var c = find_at(line, ":")
            if c <= 0:
                raise Error("basicauth: bad htpasswd line (want user:password)")
            var secret = sub(line, c + 1, line.byte_length())
            if secret.byte_length() == 0:
                # SEC-107: "user:" would let `Authorization: Basic user:` in
                raise Error(
                    "basicauth: empty password for user '" + sub(line, 0, c) + "'"
                )
            if starts_with(secret, "$2"):
                var cost = bcrypt_cost(secret)
                if cost < 0:
                    raise Error(
                        "basicauth: malformed or unsupported bcrypt hash for user '"
                        + sub(line, 0, c)
                        + "' (want $2a$/$2b$/$2y$, cost 4..31, 60 characters)"
                    )
                if cost > self.max_cost:
                    raise Error(
                        "basicauth: bcrypt cost "
                        + String(cost)
                        + " of user '"
                        + sub(line, 0, c)
                        + "' exceeds max_bcrypt_cost "
                        + String(self.max_cost)
                    )
            self.users.append(sub(line, 0, c))
            self.secrets.append(secret)

    def _fail_index(self, user: String) -> Int:
        for i in range(len(self.fail_users)):
            if self.fail_users[i] == user:
                return i
        return -1

    def _verify_bcrypt(mut self, user: String, secret: String, pw: String) -> Bool:
        var now = mono_ms()
        var key = sha256_hex(user + "\x00" + pw + "\x00" + secret)
        for i in range(len(self.cache_keys)):
            if self.cache_keys[i] == key:
                if self.cache_exp[i] > now:
                    return True
                self.cache_exp[i] = 0
                break
        var fi = self._fail_index(user)
        if fi >= 0 and self.fail_lock[fi] > now:
            # SEC-101: a locked user is throttled, not shut out: one verification
            # per second still runs, so the real user gets in with the right
            # password even while a third party hammers the name, and a guesser
            # is held to 1 guess/s/user. (No per-source accounting: the peer
            # address does not reach the auth layer.)
            if now - self.fail_last[fi] < 1000:
                return False
        if now - self.budget_start >= 1000:
            self.budget_start = now
            self.budget_spent = 0
        if self.budget_spent >= self.budget_ms:
            return False
        var ok = _ct_eq(bcrypt_hash(pw, secret), secret)
        self.hash_computations += 1
        var spent = mono_ms() - now
        self.budget_spent += spent if spent > 1 else 1
        now += spent
        if fi >= 0:
            self.fail_last[fi] = now
        if ok:
            if fi >= 0:
                self.fail_count[fi] = 0
                self.fail_lock[fi] = 0
            var slot = -1
            for i in range(len(self.cache_keys)):
                if self.cache_keys[i] == key or self.cache_exp[i] <= now:
                    slot = i
                    break
            if slot < 0:
                if len(self.cache_keys) < 256:
                    self.cache_keys.append(key)
                    self.cache_exp.append(now + self.cache_ttl_ms)
                    return True
                slot = self.cache_pos
                self.cache_pos = (self.cache_pos + 1) % 256
            self.cache_keys[slot] = key
            self.cache_exp[slot] = now + self.cache_ttl_ms
            return True
        if fi < 0:
            self.fail_users.append(user)
            self.fail_count.append(0)
            self.fail_start.append(now)
            self.fail_lock.append(0)
            self.fail_last.append(now)
            fi = len(self.fail_users) - 1
        if now - self.fail_start[fi] > self.fail_window_ms:
            self.fail_start[fi] = now
            self.fail_count[fi] = 0
        self.fail_count[fi] += 1
        if self.fail_count[fi] >= self.max_failures:
            self.fail_lock[fi] = now + self.fail_window_ms
        return False

    def _dummy_verify(mut self, pw: String):
        """SEC-101: an unknown user costs the same bcrypt work as a known one
        (same cost, shared budget), so response time does not reveal which users
        exist. The result is discarded."""
        var secret = String("")
        for i in range(len(self.secrets)):
            if starts_with(self.secrets[i], "$2"):
                secret = self.secrets[i]
                break
        if secret.byte_length() == 0:
            return
        var now = mono_ms()
        if now - self.budget_start >= 1000:
            self.budget_start = now
            self.budget_spent = 0
        if self.budget_spent >= self.budget_ms:
            return
        _ = bcrypt_hash(pw, secret)
        self.dummy_computations += 1
        var spent = mono_ms() - now
        self.budget_spent += spent if spent > 1 else 1

    def _verify(mut self, user: String, secret: String, pw: String) -> Bool:
        if starts_with(secret, "$2"):
            return self._verify_bcrypt(user, secret, pw)
        if starts_with(secret, "{SHA}"):
            return _ct_eq(
                sub(secret, 5, secret.byte_length()),
                b64_encode(sha1(Span(List[UInt8](pw.as_bytes())))),
            )
        if starts_with(secret, "$apr1$"):
            var rest = sub(secret, 6, secret.byte_length())
            var d = find_at(rest, "$")
            if d < 0:
                return False
            return _ct_eq(
                sub(rest, d + 1, rest.byte_length()), apr1_hash(pw, sub(rest, 0, d))
            )
        return _ct_eq(secret, pw)

    def check(mut self, authorization: String) -> Bool:
        """Does this `Authorization` header value authenticate? (server mode)"""
        if self.kind == 1:
            var sp = find_at(authorization, " ")
            if sp < 0 or lower(sub(authorization, 0, sp)) != "basic":
                return False
            var raw = b64_decode(
                trim(sub(authorization, sp + 1, authorization.byte_length()))
            )
            if not raw:
                return False
            var cred = from_bytes(raw.value())
            var c = find_at(cred, ":")
            if c < 0:
                return False
            var user = sub(cred, 0, c)
            var pw = sub(cred, c + 1, cred.byte_length())
            var ok = False
            var known = False
            for i in range(len(self.users)):
                var sec = self.secrets[i]
                if self.users[i] == user:
                    known = True
                    if self._verify(user, sec, pw):
                        ok = True
                        break
            if not known:
                self._dummy_verify(pw)
            return ok
        if self.kind == 2:
            var pre = self.scheme + " "
            if not starts_with(authorization, pre):
                return False
            var tok = sub(authorization, pre.byte_length(), authorization.byte_length())
            var ok = False
            for i in range(len(self.tokens)):
                if _ct_eq(self.tokens[i], tok):
                    ok = True
            return ok
        return True

    def challenge(self) -> String:
        if self.kind == 1:
            return 'Basic realm="mojo-otelcol"'
        return self.scheme

    def client_headers(self) -> List[String]:
        """`name: value` lines an exporter adds to each request (client mode)."""
        var out = List[String]()
        if self.kind == 1:
            out.append(
                "authorization: Basic "
                + b64_encode(
                    List[UInt8]((self.client_user + ":" + self.client_pass).as_bytes())
                )
            )
        elif self.kind == 2 and len(self.tokens) > 0:
            out.append("authorization: " + self.scheme + " " + self.tokens[0])
        elif self.kind == 3:
            for i in range(len(self.set_keys)):
                if self.set_actions[i] != "delete":
                    out.append(lower(self.set_keys[i]) + ": " + self.set_values[i])
        return out^


def build_auth(d: ComponentDef) raises -> AuthSpec:
    var a = AuthSpec()
    a.id = d.id
    var n = d.settings.copy()
    if d.type_name == "basicauth":
        a.kind = 1
        var ht = n.get("htpasswd")
        var ca = n.get("client_auth")
        if ht.is_null() and ca.is_null():
            raise Error("basicauth: one of htpasswd or client_auth is required")
        if not ht.is_null():
            a.max_cost = ht.int_("max_bcrypt_cost", 12)
            if a.max_cost < 4 or a.max_cost > 16:
                raise Error("basicauth: htpasswd.max_bcrypt_cost must be 4..16")
            a.max_failures = ht.int_("max_failures", 10)
            if a.max_failures < 1:
                raise Error("basicauth: htpasswd.max_failures must be >= 1")
            a.fail_window_ms = ht.dur_ms("failure_window", 60000)
            a.cache_ttl_ms = ht.dur_ms("cache_ttl", 300000)
            a.budget_ms = ht.dur_ms("bcrypt_budget", 500)
            if ht.str_("inline") != "":
                a.add_htpasswd(ht.str_("inline"))
            if ht.str_("file") != "":
                a.add_htpasswd(_read_text(ht.str_("file")))
            if len(a.users) == 0:
                raise Error("basicauth: htpasswd has no users")
        if not ca.is_null():
            a.client_user = ca.str_("username")
            a.client_pass = ca.str_("password")
            if a.client_user == "":
                raise Error("basicauth: client_auth.username is required")
    elif d.type_name == "bearertokenauth":
        a.kind = 2
        a.scheme = n.str_("scheme", "Bearer")
        if n.str_("token") != "":
            a.tokens.append(n.str_("token"))
        var ts = n.str_list("tokens")
        for i in range(len(ts)):
            a.tokens.append(ts[i])
        if n.str_("filename") != "":
            var t = trim(_read_text(n.str_("filename")))
            if t != "":
                a.tokens.append(t)
        if len(a.tokens) == 0:
            raise Error("bearertokenauth: one of token, tokens or filename is required")
    elif d.type_name == "headers_setter":
        a.kind = 3
        var hs = n.get("headers")
        if hs.is_null() or hs.size() == 0:
            raise Error("headers_setter: headers must list at least one header")
        for i in range(hs.size()):
            var h = hs.at(i)
            var key = h.str_("key")
            if key == "":
                raise Error("headers_setter: every header needs a key")
            if h.has("from_context") or h.has("from_attribute"):
                raise Error(
                    "headers_setter: from_context / from_attribute are not supported"
                    " (static value only)"
                )
            var action = h.str_("action", "upsert")
            if (
                action != "insert"
                and action != "update"
                and action != "upsert"
                and action != "delete"
            ):
                raise Error("headers_setter: unknown action '" + action + "'")
            var v = h.str_("value", h.str_("default_value"))
            if v == "" and action != "delete":
                raise Error("headers_setter: header '" + key + "' needs a value")
            a.set_keys.append(key)
            a.set_values.append(v)
            a.set_actions.append(action)
    else:
        raise Error(
            "extension '" + d.id + "' (" + d.type_name + ") is not an authenticator"
        )
    return a^


def is_auth_type(t: String) -> Bool:
    return t == "basicauth" or t == "bearertokenauth" or t == "headers_setter"


def resolve_auth(
    cfg: CollectorConfig, node: Node, what: String, server: Bool
) raises -> AuthSpec:
    """The authenticator named by `<node>.auth.authenticator` (none if absent)."""
    var id = node.get("auth").str_("authenticator")
    if id == "":
        return AuthSpec()
    var i = cfg.find(Kind.EXTENSION, id)
    if i < 0:
        raise Error(
            what + ": auth.authenticator '" + id + "' is not defined in 'extensions'"
        )
    var d = cfg.extensions[i].copy()
    if not is_auth_type(d.type_name):
        raise Error(
            what + ": auth.authenticator '" + id + "' is not an authenticator extension"
        )
    var a = build_auth(d)
    if server and a.kind == 1 and len(a.users) == 0:
        raise Error(
            what + ": basicauth '" + id + "' has no htpasswd (server mode needs users)"
        )
    if server and a.kind == 3:
        raise Error(what + ": headers_setter is a client-side authenticator")
    if not server and a.kind == 1 and a.client_user == "":
        raise Error(what + ": basicauth '" + id + "' has no client_auth")
    return a^
