"""HTTP-010..HTTP-019: keep-alive, gzip, Retry-After dates, proxies."""

from std.os import listdir, setenv
from mojo_otel.http.client import (
    HttpClient,
    no_proxy_matches,
    resolve_proxy,
    ProxyConfig,
)
from mojo_otel.otlp.http_send import parse_http_date, retry_after_seconds
from tests.pyref.harness import check, payload, read_text, sh, sleep_ms


def start_server(name: String, port: Int, env: String, tls: Bool = False) raises:
    _ = sh("rm -rf /tmp/mo_hc_" + name)
    var extra = String()
    if tls:
        extra = " /tmp/mo_hc_tls/server.pem /tmp/mo_hc_tls/server.key"
    _ = sh(
        env
        + " python3 -I tests/pyref/otlp_http_server.py "
        + String(port)
        + " /tmp/mo_hc_"
        + name
        + extra
        + " >/tmp/mo_hc_"
        + name
        + ".log 2>&1 & echo $! > /tmp/mo_hc_"
        + name
        + ".pid"
    )
    sleep_ms(1000)


def stop(name: String):
    _ = sh("kill $(cat /tmp/mo_hc_" + name + ".pid) 2>/dev/null")


def test_010_keepalive() raises:
    """HTTP-010: sequential POSTs reuse one connection (one TCP connect)."""
    start_server("ka", 18301, "OTLP_KEEPALIVE=1")
    var c = HttpClient()
    var p = String('{"resourceLogs":[]}')
    for _ in range(5):
        var r = c.post(
            "http://127.0.0.1:18301/v1/logs", p.as_bytes(), "application/json"
        )
        check(r.status == 200 and r.keep_alive, "status/keepalive")
    check(
        c.connects == 1 and c.reuses == 4,
        "connects=" + String(c.connects) + " reuses=" + String(c.reuses),
    )
    check(
        sh('test "$(cat /tmp/mo_hc_ka/0.conn)" = "$(cat /tmp/mo_hc_ka/4.conn)"') == 0,
        "same server-side connection",
    )
    c.close()
    stop("ka")
    print("HTTP-010 ok")


def test_011_reconnect() raises:
    """HTTP-011: the server silently closes every connection after 2 requests;
    the client transparently reconnects (no error, all 7 delivered)."""
    start_server("rc", 18302, "OTLP_KEEPALIVE=1 OTLP_CLOSE_AFTER=2 OTLP_SILENT_CLOSE=1")
    var c = HttpClient()
    var p = String('{"x":1}')
    for _ in range(7):
        var r = c.post(
            "http://127.0.0.1:18302/v1/logs", p.as_bytes(), "application/json"
        )
        check(r.status == 200, "status")
    check(c.connects == 4, "connects=" + String(c.connects))
    check(sh("test $(ls /tmp/mo_hc_rc/*.body | wc -l) -eq 7") == 0, "7 bodies")
    c.close()
    stop("rc")
    print("HTTP-011 ok")


def test_012_announced_close() raises:
    """HTTP-012: `Connection: close` from the server is honoured (no reuse)."""
    start_server("cc", 18303, "OTLP_KEEPALIVE=1 OTLP_CLOSE_AFTER=1")
    var c = HttpClient()
    var p = String("{}")
    for _ in range(3):
        _ = c.post("http://127.0.0.1:18303/v1/logs", p.as_bytes(), "application/json")
    check(c.connects == 3 and c.reuses == 0, "connects=" + String(c.connects))
    stop("cc")
    print("HTTP-012 ok")


def test_013_gzip() raises:
    """HTTP-013: request gzip (Content-Encoding) incl. >1MB bodies; gzip
    response decoded transparently."""
    start_server("gz", 18304, "OTLP_KEEPALIVE=1 OTLP_GZIP_RESPONSE=1")
    var c = HttpClient()
    var big = String()
    for i in range(60000):
        big += '{"k":"value-' + String(i) + '"},'
    check(big.byte_length() > 1000000, "payload >1MB")
    var r = c.post(
        "http://127.0.0.1:18304/v1/logs",
        big.as_bytes(),
        "application/json",
        compression="gzip",
    )
    check(r.status == 200, "status")
    check(
        String(from_utf8_lossy=Span(r.body)) == '{"partialSuccess":{}}',
        "gzip response decoded",
    )
    check(
        sh('test "$(cat /tmp/mo_hc_gz/0.enc)" = gzip') == 0,
        "Content-Encoding: gzip sent",
    )
    check(
        sh(
            'python3 -I -c "import'
            " os;a=os.path.getsize('/tmp/mo_hc_gz/0.body');b=os.path.getsize('/tmp/mo_hc_gz/0.plain');assert"
            ' b>1000000 and a<b//3,(a,b)"'
        )
        == 0,
        "body compressed, plain >1MB",
    )
    var f = String('{"a":1}')
    _ = c.post("http://127.0.0.1:18304/v1/logs", f.as_bytes(), "application/json")
    check(
        sh(
            'test "$(cat /tmp/mo_hc_gz/1.enc)" = \'\' && test "$(cat'
            ' /tmp/mo_hc_gz/1.body)" = \'{"a":1}\''
        )
        == 0,
        "identity by default",
    )
    check(c.connects == 1, "one connection for both")
    c.close()
    stop("gz")
    print("HTTP-013 ok")


def test_014_retry_after_dates() raises:
    """HTTP-014: Retry-After delta-seconds and IMF-fixdate parsing."""
    check(
        parse_http_date("Sun, 06 Nov 1994 08:49:37 GMT") == 784111777,
        "epoch of RFC example",
    )
    check(parse_http_date("Thu, 01 Jan 1970 00:00:00 GMT") == 0, "epoch 0")
    check(parse_http_date("Tue, 29 Feb 2028 12:00:00 GMT") == 1835438400, "leap day")
    check(parse_http_date("garbage") == -1, "garbage")
    check(parse_http_date("Sun, 06 Xyz 1994 08:49:37 GMT") == -1, "bad month")
    check(parse_http_date("Sun, 06 Nov 1994 08:49:37 PST") == -1, "non-GMT")
    var now = 784111777
    check(retry_after_seconds("120", now) == 120, "delta")
    check(retry_after_seconds(" 7 ", now) == 7, "delta trimmed")
    check(retry_after_seconds("Sun, 06 Nov 1994 08:49:57 GMT", now) == 20, "date +20s")
    check(retry_after_seconds("Sun, 06 Nov 1994 08:49:00 GMT", now) == 0, "past date")
    check(
        retry_after_seconds("", now) == -1 and retry_after_seconds("soon", now) == -1,
        "invalid",
    )
    print("HTTP-014 ok")


def test_015_proxy_rules() raises:
    """HTTP-015: NO_PROXY matching, loopback bypass, env var selection, auth."""
    check(no_proxy_matches("example.com", "example.com"), "exact")
    check(no_proxy_matches("example.com", "a.example.com"), "suffix")
    check(no_proxy_matches(".example.com", "a.example.com"), "dot suffix")
    check(no_proxy_matches("*.example.com", "x.example.com"), "wildcard")
    check(no_proxy_matches("x.org, example.com:8080", "example.com"), "list + port")
    check(no_proxy_matches("*", "anything"), "star")
    check(not no_proxy_matches("example.com", "badexample.com"), "no partial label")
    check(not no_proxy_matches("", "example.com"), "empty")
    check(
        resolve_proxy(False, "e.com", "http://p:1", "http://s:2", "") == "http://p:1",
        "http",
    )
    check(
        resolve_proxy(True, "e.com", "http://p:1", "http://s:2", "") == "http://s:2",
        "https",
    )
    check(resolve_proxy(False, "e.com", "http://p:1", "", "e.com") == "", "no_proxy")
    check(
        resolve_proxy(False, "127.0.0.1", "http://p:1", "", "") == "", "loopback bypass"
    )
    check(
        resolve_proxy(False, "localhost", "http://p:1", "", "") == "",
        "localhost bypass",
    )
    var pc = ProxyConfig("http://user:pass@proxy.local:3128/")
    check(pc.host == "proxy.local" and pc.port == 3128, "parse host/port")
    check(pc.auth == "Basic dXNlcjpwYXNz", "basic auth " + pc.auth)
    var pd = ProxyConfig("proxy.local")
    check(pd.port == 80 and pd.auth == "", "defaults")
    print("HTTP-015 ok")


def start_proxy(port: Int, upstream: Int, auth: String = "") raises:
    _ = sh("rm -f /tmp/mo_hc_proxy.log")
    _ = sh(
        "python3 -I tests/pyref/connect_proxy.py "
        + String(port)
        + " "
        + String(upstream)
        + " /tmp/mo_hc_proxy.log "
        + auth
        + " >/tmp/mo_hc_proxy.out 2>&1 & echo $! > /tmp/mo_hc_proxy.pid"
    )
    sleep_ms(800)


def test_016_plain_proxy() raises:
    """HTTP-016: plain http through a proxy: absolute-URI request line, proxy
    credentials; a wrong/missing credential gets 407."""
    start_server("px", 18305, "")
    start_proxy(18306, 18305, "alice:s3cret")
    var p = String('{"via":"proxy"}')
    var c = HttpClient(keep_alive=False, proxy="http://alice:s3cret@127.0.0.1:18306")
    var r = c.post(
        "http://otel.test:4318/v1/logs",
        p.as_bytes(),
        "application/json",
        compression="gzip",
    )
    check(r.status == 200, "status " + String(r.status))
    check(
        sh(
            'test "$(cat /tmp/mo_hc_proxy.log)" = \'POST'
            " http://otel.test:4318/v1/logs'"
        )
        == 0,
        "proxy saw absolute URI",
    )
    check(
        sh('test "$(cat /tmp/mo_hc_px/0.plain)" = \'{"via":"proxy"}\'') == 0,
        "origin got body",
    )
    var c2 = HttpClient(keep_alive=False, proxy="http://127.0.0.1:18306")
    var r2 = c2.post("http://otel.test:4318/v1/logs", p.as_bytes(), "application/json")
    check(r2.status == 407, "407 without credentials, got " + String(r2.status))
    _ = sh("kill $(cat /tmp/mo_hc_proxy.pid) 2>/dev/null")
    stop("px")
    print("HTTP-016 ok")


def test_017_connect_tunnel() raises:
    """HTTP-017: https through CONNECT; TLS is verified against the origin
    (not the proxy); the tunnel is reused (keep-alive)."""
    _ = sh(
        "rm -rf /tmp/mo_hc_tls && mkdir -p /tmp/mo_hc_tls && python3 -I"
        " tests/pyref/mkcert.py /tmp/mo_hc_tls"
    )
    start_server("tl", 18307, "OTLP_KEEPALIVE=1", tls=True)
    start_proxy(18308, 18307)
    var p = String('{"tls":"tunnel"}')
    var c = HttpClient(ca_file="/tmp/mo_hc_tls/ca.pem", proxy="http://127.0.0.1:18308")
    for _ in range(3):
        var r = c.post(
            "https://localhost:18307/v1/logs", p.as_bytes(), "application/json"
        )
        check(r.status == 200, "status " + String(r.status))
    check(c.connects == 1 and c.reuses == 2, "tunnel reused")
    check(
        sh("test \"$(cat /tmp/mo_hc_proxy.log)\" = 'CONNECT localhost:18307'") == 0,
        "one CONNECT",
    )
    # untrusted CA must still fail through the tunnel
    var c2 = HttpClient(proxy="http://127.0.0.1:18308")
    var failed = False
    try:
        _ = c2.post("https://localhost:18307/v1/logs", p.as_bytes(), "application/json")
    except:
        failed = True
    check(failed, "untrusted cert rejected through tunnel")
    _ = sh("kill $(cat /tmp/mo_hc_proxy.pid) 2>/dev/null")
    stop("tl")
    print("HTTP-017 ok")


def test_019_connect_hostname() raises:
    """SEC-109: through a CONNECT proxy the certificate is checked against the
    origin host name, not only against the CA: a trusted cert for another name
    (the proxy or a MITM presenting its own valid cert) is refused."""
    _ = sh(
        "rm -rf /tmp/mo_hc_tls && mkdir -p /tmp/mo_hc_tls && python3 -I"
        " tests/pyref/mkcert.py /tmp/mo_hc_tls"
    )
    start_server("tm", 18327, "OTLP_KEEPALIVE=1", tls=True)
    start_proxy(18328, 18327)
    var p = String("{}")
    var c = HttpClient(ca_file="/tmp/mo_hc_tls/ca.pem", proxy="http://127.0.0.1:18328")
    var failed = False
    try:
        _ = c.post("https://otel.test:18327/v1/logs", p.as_bytes(), "application/json")
    except:
        failed = True
    check(failed, "SEC-109 CA-trusted cert for localhost refused for otel.test")
    # SEC-111: failed handshakes (direct and through the tunnel) leak no descriptors
    var before = len(listdir("/proc/self/fd"))
    for _i in range(30):
        try:
            _ = c.post(
                "https://otel.test:18327/v1/logs", p.as_bytes(), "application/json"
            )
        except:
            pass
        var cd = HttpClient()
        try:
            _ = cd.post(
                "https://localhost:18327/v1/logs", p.as_bytes(), "application/json"
            )
        except:
            pass
        var cu = HttpClient(proxy="http://127.0.0.1:18328")
        try:
            _ = cu.post(
                "https://localhost:18327/v1/logs", p.as_bytes(), "application/json"
            )
        except:
            pass
    var after = len(listdir("/proc/self/fd"))
    check(
        after - before < 5,
        "SEC-111 failed TLS handshakes leak descriptors: " + String(after - before),
    )
    _ = sh("kill $(cat /tmp/mo_hc_proxy.pid) 2>/dev/null")
    stop("tm")
    print("SEC-109 ok")


def test_018_env_proxy() raises:
    """HTTP-018: HTTP_PROXY / NO_PROXY from the environment."""
    start_server("ev", 18309, "")
    start_proxy(18310, 18309)
    _ = setenv("NO_PROXY", "")
    _ = setenv("no_proxy", "")
    _ = setenv("HTTP_PROXY", "http://127.0.0.1:18310")
    var p = String("{}")
    var c = HttpClient(keep_alive=False)
    var r = c.post("http://otel.test:4318/v1/logs", p.as_bytes(), "application/json")
    check(r.status == 200, "status via env proxy")
    check(
        sh(
            'test "$(cat /tmp/mo_hc_proxy.log)" = \'POST'
            " http://otel.test:4318/v1/logs'"
        )
        == 0,
        "went through proxy",
    )
    _ = setenv("NO_PROXY", "otel.test")
    var c3 = HttpClient(keep_alive=False)
    var r2 = c3.post("http://127.0.0.1:18309/v1/logs", p.as_bytes(), "application/json")
    check(r2.status == 200, "loopback direct")
    check(sh("test $(wc -l < /tmp/mo_hc_proxy.log) -eq 1") == 0, "no extra proxy hits")
    _ = setenv("HTTP_PROXY", "")
    _ = sh("kill $(cat /tmp/mo_hc_proxy.pid) 2>/dev/null")
    stop("ev")
    print("HTTP-018 ok")


def main() raises:
    test_014_retry_after_dates()
    test_015_proxy_rules()
    test_010_keepalive()
    test_011_reconnect()
    test_012_announced_close()
    test_013_gzip()
    test_016_plain_proxy()
    test_017_connect_tunnel()
    test_019_connect_hostname()
    test_018_env_proxy()
