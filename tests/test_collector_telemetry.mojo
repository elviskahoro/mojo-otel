"""COL-1100..COL-1119: collector self telemetry.
COL-1100 `service.telemetry.metrics` (level, address) serves Prometheus text at /metrics; the
families, types, label keys and receiver/exporter counter values equal the REAL collector's
on an equivalent pipeline (detailed and basic levels; tests/pyref/tel_diff.py).
COL-1101 the real collector's `readers: [pull: ...prometheus]` shape is accepted.
COL-1110 `service.telemetry.logs` JSON lines have the real collector's shape (level, ts, msg,
resource + fields; no caller), console encoding, output_paths, level filter, startup / config /
component / shutdown / exporter-failure messages (tests/pyref/tel_logs_check.py).
COL-1111 config validation. Needs the built binary (MOJO_OTELCOL_BIN) and the real collector."""

from mojo_otel.collector.config import parse_config
from mojo_otel.collector.tellog import iso_ts
from tests.pyref.harness import check, sh


def bad(extra: String) raises -> Bool:
    var cfg = parse_config(
        "receivers:\n  testdata:\n    logs: 1\nexporters:\n  nop:\nservice:\n "
        " telemetry:\n"
        + extra
        + "  pipelines:\n    logs: {receivers: [testdata], exporters: [nop]}\n"
    )
    return len(cfg.errors) > 0


def main() raises:
    check(
        iso_ts(UInt64(1_700_000_000_123_000_000)) == "2023-11-14T22:13:20.123Z",
        "iso_ts: " + iso_ts(UInt64(1_700_000_000_123_000_000)),
    )
    check(
        iso_ts(UInt64(951_782_400_000_000_000)) == "2000-02-29T00:00:00.000Z",
        "iso_ts leap day",
    )
    # COL-1111
    check(bad("    metrics: {level: loud}\n"), "COL-1111 metrics level")
    check(bad("    metrics: {address: nocolon}\n"), "COL-1111 metrics address")
    check(bad("    logs: {level: loud}\n"), "COL-1111 logs level")
    check(bad("    logs: {encoding: xml}\n"), "COL-1111 logs encoding")
    check(
        not bad(
            '    metrics: {level: detailed, address: "127.0.0.1:8899"}\n    logs:'
            " {level: warn, encoding: json, output_paths: [stderr]}\n"
        ),
        "COL-1111 valid telemetry",
    )
    var cfg = parse_config(
        "receivers:\n  testdata:\n    logs: 1\nexporters:\n  nop:\nservice:\n "
        " telemetry:\n    metrics:\n      level: basic\n      readers:\n        -"
        " pull:\n            exporter:\n              prometheus: {host: 0.0.0.0, port:"
        " 9999}\n  pipelines:\n    logs: {receivers: [testdata], exporters: [nop]}\n"
    )
    check(
        len(cfg.errors) == 0
        and cfg.tel_metrics_port == 9999
        and cfg.tel_metrics_host == "0.0.0.0"
        and cfg.tel_metrics_level == 1,
        "COL-1101 readers shape",
    )
    if sh('test -n "$MOJO_OTELCOL_BIN"') == 0:
        check(sh("bash scripts/fetch_otelcol.sh") == 0, "fetch collector")
        check(
            sh("TEL_LEVEL=detailed python3 -I tests/pyref/tel_diff.py /tmp/col_tel_d")
            == 0,
            "COL-1100 metrics families vs the real collector (detailed)",
        )
        check(
            sh("TEL_LEVEL=basic python3 -I tests/pyref/tel_diff.py /tmp/col_tel_b")
            == 0,
            "COL-1100 metrics families vs the real collector (basic)",
        )
        check(
            sh("python3 -I tests/pyref/tel_logs_check.py /tmp/col_tel_l") == 0,
            "COL-1110 logs vs the real collector",
        )
    print("COL-1100..1111 ok")
