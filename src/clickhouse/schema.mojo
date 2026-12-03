"""DDL for the ClickStack tables (CH-DDL-*).

The statements match docker/otel-collector/schema/seed of ClickHouse/ClickStack
(columns, codecs, indexes, partitioning, ORDER BY, TTL, settings). Logs and
traces use text indexes on ClickHouse >= 26.2 and the bloom_filter compat schema
before. The metrics tables are the same for both.
"""

from mojo_otel.clickhouse.ddl_templates import (
    _LOGS_ALIASES,
    _LOGS_COLS,
    _LOGS_INDEXES_COMPAT,
    _LOGS_INDEXES_TEXT,
    _LOGS_TAIL,
    _LOGS_TTL_PREFIX,
    _TRACES_ALIASES,
    _TRACES_COLS,
    _TRACES_INDEXES_COMPAT,
    _TRACES_INDEXES_TEXT,
    _TRACES_TAIL,
    _TRACES_TTL_PREFIX,
)


def quote_ident(name: String) -> String:
    """Backtick-quote a ClickHouse identifier."""
    var out = String("`")
    for b in name.as_bytes():
        if b == 96 or b == 92:
            out += "\\"
        out += chr(Int(b))
    return out + "`"


def qualified(database: String, table: String) -> String:
    return quote_ident(database) + "." + quote_ident(table)


def parse_version(v: String) -> Int:
    """`26.12.1.1581` -> 2612 (major * 100 + minor); 0 if unparsable."""
    var parts = String(v.strip()).split(".")
    if len(parts) < 2:
        return 0
    try:
        return Int(atol(String(parts[0]))) * 100 + Int(atol(String(parts[1])))
    except:
        return 0


def _assemble(
    qname: String,
    cols: String,
    aliases: String,
    indexes: String,
    tail: String,
    ttl_prefix: String,
    ttl: String,
    with_aliases: Bool,
) -> String:
    var sql = String("CREATE TABLE IF NOT EXISTS ") + qname + "\n"
    sql += cols
    if with_aliases:
        sql += aliases
    sql += indexes + "\n"
    var t = String(tail.replace(";", "").strip())
    var s = t.find("SETTINGS")
    if ttl.byte_length() > 0 and s:
        sql += String(t[byte = : s.value()]) + ttl_prefix + ttl + "\n"
        sql += String(t[byte = s.value() :])
    else:
        sql += t
    return sql^


def logs_ddl(
    database: String, table: String, ttl: String, text_index: Bool
) -> String:
    return _assemble(
        qualified(database, table),
        String(_LOGS_COLS),
        String(_LOGS_ALIASES),
        String(_LOGS_INDEXES_TEXT if text_index else _LOGS_INDEXES_COMPAT),
        String(_LOGS_TAIL),
        String(_LOGS_TTL_PREFIX),
        ttl,
        text_index,
    )


def traces_ddl(
    database: String, table: String, ttl: String, text_index: Bool
) -> String:
    return _assemble(
        qualified(database, table),
        String(_TRACES_COLS),
        String(_TRACES_ALIASES),
        String(_TRACES_INDEXES_TEXT if text_index else _TRACES_INDEXES_COMPAT),
        String(_TRACES_TAIL),
        String(_TRACES_TTL_PREFIX),
        ttl,
        text_index,
    )


comptime _M_HEAD = """(
    `ResourceAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(3)),
    `ResourceSchemaUrl` String CODEC(ZSTD(3)),
    `ScopeName` String CODEC(ZSTD(3)),
    `ScopeVersion` String CODEC(ZSTD(3)),
    `ScopeAttributes` Map(LowCardinality(String), String) CODEC(ZSTD(3)),
    `ScopeDroppedAttrCount` UInt32 CODEC(ZSTD(3)),
    `ScopeSchemaUrl` String CODEC(ZSTD(3)),
    `ServiceName` LowCardinality(String) CODEC(ZSTD(3)),
    `MetricName` LowCardinality(String) CODEC(ZSTD(3)),
    `MetricDescription` String CODEC(ZSTD(3)),
    `MetricUnit` String CODEC(ZSTD(3)),
    `Attributes` Map(LowCardinality(String), String) CODEC(ZSTD(3)),
    `StartTimeUnix` DateTime CODEC(Delta, ZSTD(3)),
    `TimeUnix` DateTime CODEC(Delta, ZSTD(3)),
"""

comptime _M_EXEMPLARS = """    `Exemplars.FilteredAttributes` Array(Map(LowCardinality(String), String)) CODEC(ZSTD(3)),
    `Exemplars.TimeUnix` Array(DateTime) CODEC(ZSTD(3)),
    `Exemplars.Value` Array(Float64) CODEC(ZSTD(3)),
    `Exemplars.SpanId` Array(String) CODEC(ZSTD(3)),
    `Exemplars.TraceId` Array(String) CODEC(ZSTD(3)),
"""

comptime _M_TAIL = """    INDEX idx_res_attr_key mapKeys(ResourceAttributes) TYPE bloom_filter(0.01) GRANULARITY 1,
    INDEX idx_res_attr_value mapValues(ResourceAttributes) TYPE bloom_filter(0.01) GRANULARITY 1,
    INDEX idx_scope_attr_key mapKeys(ScopeAttributes) TYPE bloom_filter(0.01) GRANULARITY 1,
    INDEX idx_scope_attr_value mapValues(ScopeAttributes) TYPE bloom_filter(0.01) GRANULARITY 1,
    INDEX idx_attr_key mapKeys(Attributes) TYPE bloom_filter(0.01) GRANULARITY 1,
    INDEX idx_attr_value mapValues(Attributes) TYPE bloom_filter(0.01) GRANULARITY 1,
    INDEX idx_time_minmax TimeUnix TYPE minmax GRANULARITY 1
)
ENGINE = MergeTree
PARTITION BY toDate(TimeUnix)
ORDER BY (ServiceName, MetricName, toStartOfHour(TimeUnix), cityHash64(Attributes), TimeUnix)
"""


def _metrics_ddl(
    qname: String, between: String, exemplars_first: Bool, ttl: String
) -> String:
    var sql = String("CREATE TABLE IF NOT EXISTS ") + qname + "\n" + _M_HEAD
    sql += between
    sql += _M_TAIL
    if ttl.byte_length() > 0:
        sql += "TTL toDateTime(TimeUnix) + " + ttl + "\n"
    sql += "SETTINGS ttl_only_drop_parts = 1"
    return sql^


def metrics_gauge_ddl(database: String, table: String, ttl: String) -> String:
    var mid = String("    `Value` Float64 CODEC(ZSTD(3)),\n")
    mid += "    `Flags` UInt32 CODEC(ZSTD(3)),\n" + _M_EXEMPLARS
    return _metrics_ddl(qualified(database, table), mid, True, ttl)


def metrics_sum_ddl(database: String, table: String, ttl: String) -> String:
    var mid = String("    `Value` Float64 CODEC(ZSTD(3)),\n")
    mid += "    `Flags` UInt32 CODEC(ZSTD(3)),\n" + _M_EXEMPLARS
    mid += "    `AggregationTemporality` Int32 CODEC(ZSTD(3)),\n"
    mid += "    `IsMonotonic` Bool CODEC(ZSTD(3)),\n"
    return _metrics_ddl(qualified(database, table), mid, True, ttl)


def metrics_histogram_ddl(database: String, table: String, ttl: String) -> String:
    var mid = String("    `Count` UInt64 CODEC(Delta, ZSTD(3)),\n")
    mid += "    `Sum` Float64 CODEC(ZSTD(3)),\n"
    mid += "    `BucketCounts` Array(UInt64) CODEC(ZSTD(3)),\n"
    mid += "    `ExplicitBounds` Array(Float64) CODEC(ZSTD(3)),\n"
    mid += _M_EXEMPLARS
    mid += "    `Flags` UInt32 CODEC(ZSTD(3)),\n"
    mid += "    `Min` Float64 CODEC(ZSTD(3)),\n"
    mid += "    `Max` Float64 CODEC(ZSTD(3)),\n"
    mid += "    `AggregationTemporality` Int32 CODEC(ZSTD(3)),\n"
    return _metrics_ddl(qualified(database, table), mid, True, ttl)


def metrics_exp_histogram_ddl(
    database: String, table: String, ttl: String
) -> String:
    var mid = String("    `Count` UInt64 CODEC(Delta, ZSTD(3)),\n")
    mid += "    `Sum` Float64 CODEC(ZSTD(3)),\n"
    mid += "    `Scale` Int32 CODEC(ZSTD(3)),\n"
    mid += "    `ZeroCount` UInt64 CODEC(ZSTD(3)),\n"
    mid += "    `PositiveOffset` Int32 CODEC(ZSTD(3)),\n"
    mid += "    `PositiveBucketCounts` Array(UInt64) CODEC(ZSTD(3)),\n"
    mid += "    `NegativeOffset` Int32 CODEC(ZSTD(3)),\n"
    mid += "    `NegativeBucketCounts` Array(UInt64) CODEC(ZSTD(3)),\n"
    mid += _M_EXEMPLARS
    mid += "    `Flags` UInt32 CODEC(ZSTD(3)),\n"
    mid += "    `Min` Float64 CODEC(ZSTD(3)),\n"
    mid += "    `Max` Float64 CODEC(ZSTD(3)),\n"
    mid += "    `AggregationTemporality` Int32 CODEC(ZSTD(3)),\n"
    return _metrics_ddl(qualified(database, table), mid, True, ttl)


def metrics_summary_ddl(database: String, table: String, ttl: String) -> String:
    var mid = String("    `Count` UInt64 CODEC(Delta, ZSTD(3)),\n")
    mid += "    `Sum` Float64 CODEC(ZSTD(3)),\n"
    mid += "    `ValueAtQuantiles.Quantile` Array(Float64) CODEC(ZSTD(3)),\n"
    mid += "    `ValueAtQuantiles.Value` Array(Float64) CODEC(ZSTD(3)),\n"
    mid += "    `Flags` UInt32 CODEC(ZSTD(3)),\n"
    return _metrics_ddl(qualified(database, table), mid, False, ttl)
