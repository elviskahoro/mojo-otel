"""COL-1200..COL-1219: extensions. COL-1200/1201 health_check path, response_body and
check_collector_pipeline (503 while exporters fail, 200 after the window); COL-1210..1214 zpages
pages (pipelinez, servicez, extensionz, runtime) as HTML and JSON; COL-1202..1209 basicauth
(htpasswd inline: plain, {SHA}, $apr1$, bcrypt) and bearertokenauth server mode on the
otlp HTTP and gRPC receivers, and client mode / headers_setter on the otlphttp exporter,
each compared against the REAL collector's extensions (tests/pyref/ext_check.py).
Unit checks: MD5 / apr1 vectors, base64. Needs the built binary (MOJO_OTELCOL_BIN)."""

from mojo_otel.collector.auth import apr1_hash, b64_decode, b64_encode, md5
from mojo_otel.collector.util import hex_of
from tests.pyref.harness import check, sh


def main() raises:
    check(
        hex_of(md5(Span(List[UInt8]("".as_bytes()))))
        == "d41d8cd98f00b204e9800998ecf8427e",
        "COL-1202 md5 empty",
    )
    check(
        hex_of(md5(Span(List[UInt8]("abc".as_bytes()))))
        == "900150983cd24fb0d6963f7d28e17f72",
        "COL-1202 md5 abc",
    )
    check(
        apr1_hash("myPassword", "r31.....") == "HqJZimcKQFAMYayBlzkrA/",
        "COL-1203 apr1 (Apache docs vector): " + apr1_hash("myPassword", "r31....."),
    )
    check(
        b64_encode(List[UInt8]("alice:s:e c".as_bytes())) == "YWxpY2U6czplIGM=",
        "COL-1204 base64 encode",
    )
    var d = b64_decode("YWxpY2U6czplIGM=")
    check(
        Bool(d) and String(unsafe_from_utf8=d.value()) == "alice:s:e c",
        "COL-1204 base64 decode",
    )
    check(not Bool(b64_decode("!!!!")), "COL-1204 base64 rejects junk")
    if sh('test -n "$MOJO_OTELCOL_BIN"') == 0:
        check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
        check(
            sh("python3 -I tests/pyref/ext_check.py /tmp/col_ext") == 0,
            "COL-1200..1214 extensions vs the real collector (see output above)",
        )
    print("COL-1200..1214 ok")
