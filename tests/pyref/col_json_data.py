"""COL-3xx: OTLP/JSON requests covering every signal, metric kind and field
(shared by col_json_diff.py and the otlphttp exporter tests)."""

def s(v): return {"stringValue": v}
def kv(k, v): return {"key": k, "value": v}

RES = {"attributes": [kv("service.name", s("shop")), kv("n", {"intValue": "7"})], "droppedAttributesCount": 2}
SCOPE = {"name": "lib", "version": "1.2", "attributes": [kv("sa", {"boolValue": True})], "droppedAttributesCount": 1}
TID = "0102030405060708090a0b0c0d0e0f10"
SID = "1112131415161718"

def exemplars():
    return [
        {"timeUnixNano": "1700000000000000500", "asInt": "-5", "traceId": TID, "spanId": SID,
         "filteredAttributes": [kv("fa", s("x"))]},
        {"timeUnixNano": "1700000000000000600", "asDouble": 2.5},
        {"timeUnixNano": "1700000000000000700"},
    ]

def metrics():
    t = {"startTimeUnixNano": "1700000000000000000", "timeUnixNano": "1700000001000000000"}
    ms = [
        {"name": "g.int", "description": "d", "unit": "1", "metadata": [kv("m", s("meta"))],
         "gauge": {"dataPoints": [dict(t, asInt="42", attributes=[kv("k", s("v"))], flags=1, exemplars=exemplars()),
                                   dict(t, asInt=-3)]}},
        {"name": "g.dbl", "gauge": {"dataPoints": [dict(t, asDouble=1.5), dict(t, asDouble="NaN"), dict(t, asDouble="Infinity"), dict(t, asDouble="-Infinity")]}},
        {"name": "s.mono", "unit": "By", "sum": {"aggregationTemporality": 1, "isMonotonic": True,
         "dataPoints": [dict(t, asInt="9223372036854775807", exemplars=exemplars())]}},
        {"name": "s.cum", "sum": {"aggregationTemporality": "AGGREGATION_TEMPORALITY_CUMULATIVE", "isMonotonic": False,
         "dataPoints": [dict(t, asDouble=-0.25)]}},
        {"name": "h", "histogram": {"aggregationTemporality": 2, "dataPoints": [
            dict(t, count="10", sum=12.5, bucketCounts=["1", "2", "3", "4"], explicitBounds=[1, 2.5, 10], min=0.1, max=33,
                 attributes=[kv("a", {"doubleValue": 0.5})], flags=1, exemplars=exemplars()),
            dict(t, count="0", bucketCounts=[], explicitBounds=[])]}},
        {"name": "eh", "exponentialHistogram": {"aggregationTemporality": 1, "dataPoints": [
            dict(t, count="18446744073709551615", sum=3.25, scale=3, zeroCount="4", zeroThreshold=0.001,
                 positive={"offset": -2, "bucketCounts": ["1", "2", "3"]}, negative={"offset": 1, "bucketCounts": ["4"]},
                 min=-9.5, max=100, flags=1, attributes=[kv("e", s("1"))], exemplars=exemplars()),
            dict(t, count="2", scale=-1, zeroCount="2")]}},
        {"name": "sm", "description": "summary", "unit": "ms", "summary": {"dataPoints": [
            dict(t, count="100", sum=500.5, quantileValues=[{"quantile": 0, "value": 1}, {"quantile": 0.5, "value": 2.5}, {"quantile": 0.99, "value": 10}],
                 attributes=[kv("q", s("z"))], flags=1),
            dict(t, count="0", sum=0)]}},
    ]
    return {"resourceMetrics": [{"resource": RES, "schemaUrl": "https://r/1",
            "scopeMetrics": [{"scope": SCOPE, "schemaUrl": "https://s/1", "metrics": ms}]}]}

def logs():
    recs = [
        {"timeUnixNano": "1700000000000000000", "observedTimeUnixNano": "1700000000000000001", "severityNumber": 13,
         "severityText": "WARN", "body": s("hello"), "attributes": [kv("a", s("b"))], "droppedAttributesCount": 3,
         "flags": 1, "traceId": TID, "spanId": SID, "eventName": "my.event"},
        {"severityNumber": "SEVERITY_NUMBER_ERROR", "body": {"bytesValue": "AQID"}},
        {"body": {"arrayValue": {"values": [s("x"), {"intValue": "1"}, {"doubleValue": 2.5}, {"boolValue": True}]}}},
        {"body": {"kvlistValue": {"values": [kv("k", s("v")), kv("n", {"kvlistValue": {"values": [kv("d", {"intValue": 5})]}})]}}},
        {"body": {}},
    ]
    return {"resourceLogs": [{"resource": RES, "schemaUrl": "https://r/1",
            "scopeLogs": [{"scope": SCOPE, "schemaUrl": "https://s/1", "logRecords": recs}]}]}

def traces():
    sp = [
        {"traceId": TID, "spanId": SID, "parentSpanId": "2122232425262728", "traceState": "a=b", "name": "op",
         "kind": 2, "startTimeUnixNano": "1700000000000000000", "endTimeUnixNano": "1700000000000000900",
         "attributes": [kv("http.status", {"intValue": "200"})], "droppedAttributesCount": 1, "droppedEventsCount": 2, "droppedLinksCount": 3,
         "flags": 257,
         "events": [{"timeUnixNano": "1700000000000000100", "name": "ev", "attributes": [kv("e", s("1"))], "droppedAttributesCount": 4}],
         "links": [{"traceId": TID, "spanId": SID, "traceState": "x=y", "attributes": [kv("l", s("1"))], "droppedAttributesCount": 5, "flags": 257}],
         "status": {"code": 2, "message": "boom"}},
        {"traceId": TID, "spanId": "3132333435363738", "name": "child", "kind": "SPAN_KIND_CLIENT",
         "startTimeUnixNano": "1", "endTimeUnixNano": "2", "status": {"code": "STATUS_CODE_OK"}},
    ]
    return {"resourceSpans": [{"resource": RES, "schemaUrl": "https://r/1",
            "scopeSpans": [{"scope": SCOPE, "schemaUrl": "https://s/1", "spans": sp}]}]}

SIGNALS = (("logs", logs), ("traces", traces), ("metrics", metrics))
