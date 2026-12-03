"""OTAP-EXEMPLAR-001/002: exemplar rows are sorted per spec 6.4.3 (equality
columns int_value / double_value: no value, then ints ascending, then doubles
ascending, then data point id) so the quasi-delta `parent_id` compresses.
001: exact encoded parent_id column and receiver-style decoding (every
exemplar lands on its data point with its attributes).
002: 40 data points x 3 shared values: parent_ids stay deltas of 0/1."""

from mojo_otel.arrow.testing import write_file, run_checker
from mojo_otel.otap.metrics import OtapMetricsEncoder
from mojo_otel.sdk.metrics import Exemplar, Metric, NumberDataPoint
from mojo_otel.sdk.types import AnyValue, KeyValue, Resource, Scope


def tagged(var e: Exemplar, tag: String) -> Exemplar:
    e.filtered_attributes.append(KeyValue("src", AnyValue(tag)))
    return e^


def novalue(tag: String) -> Exemplar:
    var e = Exemplar(0, UInt64(1))
    e.has_value = False
    return tagged(e^, tag)


def encode(prefix: String, ms: List[Metric]) raises:
    var enc = OtapMetricsEncoder()
    var res = Resource()
    res.attributes.append(KeyValue("service.name", AnyValue("demo")))
    write_file(prefix, enc.encode(res, Scope(), ms).encode())


def main() raises:
    var g = Metric.gauge("g")
    var dps = List[NumberDataPoint]()
    for i in range(6):
        dps.append(NumberDataPoint(i, UInt64(100 + i)))
    dps[0].exemplars.append(tagged(Exemplar(7, UInt64(1)), "0/0"))
    dps[0].exemplars.append(tagged(Exemplar(2.5, UInt64(2)), "0/1"))
    dps[0].exemplars.append(novalue("0/2"))
    dps[0].exemplars.append(tagged(Exemplar(3, UInt64(3)), "0/3"))
    dps[1].exemplars.append(tagged(Exemplar(7, UInt64(4)), "1/0"))
    dps[1].exemplars.append(novalue("1/1"))
    dps[1].exemplars.append(tagged(Exemplar(2.5, UInt64(5)), "1/2"))
    dps[2].exemplars.append(tagged(Exemplar(3, UInt64(6)), "2/0"))
    dps[2].exemplars.append(tagged(Exemplar(7, UInt64(7)), "2/1"))
    dps[2].exemplars.append(tagged(Exemplar(1.5, UInt64(8)), "2/2"))
    dps[3].exemplars.append(tagged(Exemplar(7, UInt64(9)), "3/0"))
    dps[4].exemplars.append(novalue("4/0"))
    dps[5].exemplars.append(tagged(Exemplar(2.5, UInt64(10)), "5/0"))
    dps[5].exemplars.append(tagged(Exemplar(3, UInt64(11)), "5/1"))
    for i in range(6):
        g.number_points.append(dps[i].copy())
    var ms = List[Metric]()
    ms.append(g^)
    encode("/tmp/otap_exemplar1.pb", ms)
    run_checker("check_otap_exemplar.py", "/tmp/otap_exemplar1.pb", "sorted")
    print("OTAP-EXEMPLAR-001 ok")

    var g2 = Metric.gauge("g2")
    for i in range(40):
        var p = NumberDataPoint(i, UInt64(100 + i))
        for v in range(3):
            p.exemplars.append(Exemplar(30 - v * 10, UInt64(i)))
        g2.number_points.append(p^)
    var ms2 = List[Metric]()
    ms2.append(g2^)
    encode("/tmp/otap_exemplar2.pb", ms2)
    run_checker("check_otap_exemplar.py", "/tmp/otap_exemplar2.pb", "compress")
    print("OTAP-EXEMPLAR-002 ok")
