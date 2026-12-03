"""Shared by the OTAP traces checkers: the span fixture used by the Mojo tests
(mirror of make_span in tests/test_otap_traces.mojo) and normalizers.

Normalized span: dict with name, kind, trace_id, span_id, parent, start, end,
trace_state, attrs, status=(code, msg), events=[(name, time, attrs)],
links=[(trace_id, span_id, state, attrs)], res=attrs dict, scope=(name, ver).
"""

BASE = 1_700_000_000_000_000_000
RES_A = {"service.name": "mojo-a", "r.n": 1}
RES_B = {"service.name": "mojo-b", "r.ok": True, "r.f": 2.5}
SCOPE_A = ("mojo-otel", "0.1.0")
SCOPE_B = ("scope-b", "2.0")


def mk_id(n, seed):
    return bytes((seed * 7 + i * 13 + 1) & 255 for i in range(n))


def span(k, group):
    """Span number k (global index); group 0 = resource A, 1 = resource B."""
    start = BASE + k * 1000
    parent = mk_id(8, 100 + k - 1).hex() if k % 2 == 1 else ""
    events = []
    names = ["z-ev", "a-ev"] + (["a-ev"] if k % 2 else [])
    for e, n in enumerate(names):
        events.append((n, start + 10 * (e + 1),
                       {"e": e, "t": "x" + str(k % 2), "b": True}))
    links = []
    for j in range(k % 3):
        links.append((mk_id(16, 50 + (j + k) % 2).hex(), mk_id(8, 200 + k * 3 + j).hex(),
                      "ts=" + str(j), {"l": j, "lk": "lv"}))
    code = k % 3
    return {
        "name": "span-%d" % k,
        "kind": 2 if k % 2 == 0 else 3,
        "trace_id": mk_id(16, k // 2).hex(),
        "span_id": mk_id(8, 100 + k).hex(),
        "parent": parent,
        "start": start,
        "end": start + 500 + k,
        "trace_state": "k=%d" % k if k % 4 == 0 else "",
        "attrs": {"n": k, "ok": k % 2 == 0, "f": 0.5 * k, "s": "v%d" % (k % 3)},
        "status": (code, "boom" if code == 2 else ""),
        "events": events,
        "links": links,
        "res": RES_A if group == 0 else RES_B,
        "scope": SCOPE_A if group == 0 else SCOPE_B,
    }


def expected_batch(b):
    """Three spans per batch: two in resource A, one in resource B."""
    return [span(b * 3, 0), span(b * 3 + 1, 0), span(b * 3 + 2, 1)]


def stable_events(evs):
    """OTAP orders events of a span by name (stable)."""
    return sorted(evs, key=lambda e: e[0])


def stable_links(lks):
    """OTAP orders links of a span by trace id (stable)."""
    return sorted(lks, key=lambda l: l[0])


def canon(sp):
    sp = dict(sp)
    sp["events"] = stable_events(sp["events"])
    sp["links"] = stable_links(sp["links"])
    return sp
