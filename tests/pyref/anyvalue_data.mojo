"""Shared nested AnyValue test data (OTAP-CBOR-*): record i has map/array
attributes; the body cycles through str, int, double, bool, map, array, bytes."""

from mojo_otel.sdk.types import AnyValue, KeyValue, LogRecord


def nested_map(i: Int) -> AnyValue:
    var inner = AnyValue.map()
    inner.put("e", AnyValue("deep é"))
    var d = AnyValue.map()
    d.put("d", inner)
    d.put("f", AnyValue.array())
    var arr = AnyValue.array()
    arr.append(AnyValue(1))
    arr.append(AnyValue("x"))
    arr.append(AnyValue(2.5))
    arr.append(AnyValue(True))
    var raw = List[UInt8]()
    raw.append(1)
    raw.append(255)
    arr.append(AnyValue(raw^))
    var m = AnyValue.map()
    m.put("a", AnyValue(i))
    m.put("neg", AnyValue(-1000 - i))
    m.put("b", arr)
    m.put("c", d)
    return m^


def nested_record(i: Int) -> LogRecord:
    var r = LogRecord("unused")
    r.time_unix_nano = UInt64(1_700_000_000_000_000_000 + i)
    r.severity_text = "INFO"
    r.attributes.append(KeyValue("n", AnyValue(i)))
    r.attributes.append(KeyValue("m", nested_map(i)))
    var arr = AnyValue.array()
    arr.append(AnyValue(i))
    var sub = AnyValue.array()
    sub.append(AnyValue(i))
    sub.append(AnyValue("n"))
    arr.append(sub)
    var k = AnyValue.map()
    k.put("k", AnyValue(False))
    arr.append(k)
    r.attributes.append(KeyValue("arr", arr))
    r.attributes.append(KeyValue("same", nested_map(7)))  # identical on every row
    var body: AnyValue
    var t = i % 7
    if t == 0:
        body = AnyValue("text " + String(i))
    elif t == 1:
        body = AnyValue(-300 - i)
    elif t == 2:
        body = AnyValue(2.5)
    elif t == 3:
        body = AnyValue(True)
    elif t == 4:
        var m = AnyValue.map()
        m.put("event", AnyValue("login"))
        var u = AnyValue.map()
        u.put("id", AnyValue(i))
        m.put("user", u)
        body = m^
    elif t == 5:
        var a = AnyValue.array()
        a.append(AnyValue(1))
        a.append(AnyValue("two"))
        a.append(AnyValue(3.5))
        body = a^
    else:
        var raw = List[UInt8]()
        raw.append(0)
        raw.append(171)
        body = AnyValue(raw^)
    r.set_body(body)
    return r^
