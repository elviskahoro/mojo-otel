"""COL-1600..COL-1609: the `http_forwarder` extension.

COL-1600 ingress requests reach the egress origin with the same method, path, raw
query, headers and body (egress.endpoint's path is ignored, as in the Collector),
COL-1601 egress.headers override the client's, `Via: HTTP/1.1 <Host>` is set on the
request and the response, COL-1602 the upstream status, headers and body come back
(gzip untouched, chunked re-framed, 204, 3xx followed up to 10 hops with a Referer),
COL-1603 hop-by-hop request headers are stripped (documented difference: the Collector
forwards them), COL-1604 an unreachable upstream or a timeout is a 502 naming the request,
COL-1605 ingress.max_request_body_size is enforced, COL-1606 config errors (egress
endpoint missing / without scheme, timeout <= 0, client certificates) are rejected at
validate. All compared against the REAL collector with the same config and a python
upstream (tests/pyref/fwd_check.py). Needs MOJO_OTELCOL_BIN and the contrib binary."""

from tests.pyref.harness import check, sh


def main() raises:
    if sh('test -n "$MOJO_OTELCOL_BIN"') != 0:
        print("SKIP: needs MOJO_OTELCOL_BIN")
        return
    check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
    check(
        sh("python3 -I tests/pyref/fwd_check.py /tmp/col_fwd") == 0,
        "COL-1600..1606 http_forwarder vs the real collector (see output above)",
    )
    print("COL-1600..1606 ok")
