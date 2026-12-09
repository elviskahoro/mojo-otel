"""CH-ENC-001..: encoders, DDL and error classification (no server)."""

from mojo_otel.clickhouse.encode import (
    any_to_string,
    attrs_json,
    dt64,
    format_float_go_json,
    hex_or_empty,
    json_float,
)
from mojo_otel.clickhouse.exporter import exception_code, is_retryable, urlencode
from mojo_otel.clickhouse.schema import (
    logs_ddl,
    metrics_sum_ddl,
    parse_version,
    traces_ddl,
)
from mojo_otel.sdk.types import AnyValue, KeyValue
from tests.pyref.harness import check


def main() raises:
    check(format_float_go_json(1e21) == "1e+21", "CH-ENC-001 1e21")
    check(format_float_go_json(1e-7) == "1e-7", "CH-ENC-001 1e-7")
    check(format_float_go_json(3.0) == "3", "CH-ENC-001 3")
    check(format_float_go_json(123456789.125) == "123456789.125", "CH-ENC-001 mid")
    check(format_float_go_json(-0.5) == "-0.5", "CH-ENC-001 neg")
    check(json_float(Float64(1) / Float64(0)) == '"inf"', "CH-ENC-002 inf")
    check(
        dt64(UInt64(1_700_000_000_000_000_001)) == '"1700000000.000000001"',
        "CH-ENC-003 dt64",
    )
    check(dt64(0) == '"0.000000000"', "CH-ENC-003 zero")
    var z = List[UInt8]()
    for _ in range(8):
        z.append(0)
    check(
        hex_or_empty(z) == "" and hex_or_empty(List[UInt8]()) == "",
        "CH-ENC-004 empty ids",
    )
    z[7] = 171
    check(hex_or_empty(z) == "00000000000000ab", "CH-ENC-004 hex")
    check(any_to_string(AnyValue(True)) == "true", "CH-ENC-005 bool")
    check(any_to_string(AnyValue.empty()) == "", "CH-ENC-005 empty")
    var m = AnyValue.map()
    m.put("b", AnyValue(1))
    m.put("a", AnyValue("x<"))
    check(any_to_string(m) == '{"a":"x<","b":1}', "CH-ENC-005 map sorted")
    var kv = List[KeyValue]()
    kv.append(KeyValue("k2", AnyValue("v2")))
    kv.append(KeyValue("k1", AnyValue("v1")))
    kv.append(KeyValue("k2", AnyValue("new")))
    check(attrs_json(kv) == '{"k1":"v1","k2":"new"}', "CH-ENC-006 dedupe+sort")
    check(exception_code("Code: 60. DB::Exception: x") == 60, "CH-ENC-007 code")
    check(exception_code("oops") == -1, "CH-ENC-007 nocode")
    check(
        is_retryable(503, -1) and is_retryable(500, 252) and is_retryable(502, -1),
        "CH-ENC-008 retryable",
    )
    check(
        not is_retryable(404, 60)
        and not is_retryable(500, 27)
        and not is_retryable(401, 516),
        "CH-ENC-008 permanent",
    )
    check(
        urlencode("INSERT INTO `a`.`b`") == "INSERT%20INTO%20%60a%60.%60b%60",
        "CH-ENC-009 urlencode",
    )
    check(parse_version("26.12.1.1581") == 2612, "CH-DDL-001 version")
    var d = logs_ddl("db", "otel_logs", "INTERVAL 3 DAY", True)
    check(
        "ORDER BY (toStartOfFiveMinutes(Timestamp), ServiceName, Timestamp)" in d,
        "CH-DDL-002 logs order",
    )
    check("TTL toDateTime(Timestamp) + INTERVAL 3 DAY\nSETTINGS" in d, "CH-DDL-003 ttl")
    check("text(tokenizer" in d and "bloom_filter" not in d, "CH-DDL-004 text index")
    check("bloom_filter" in logs_ddl("db", "t", "", False), "CH-DDL-004 compat")
    check(
        "ORDER BY (ServiceName, SpanName, toDateTime(Timestamp))"
        in traces_ddl("db", "t", "", True),
        "CH-DDL-005 traces",
    )
    check("`IsMonotonic` Bool" in metrics_sum_ddl("db", "t", ""), "CH-DDL-006 sum")
    print("CH-ENC/DDL ok")
