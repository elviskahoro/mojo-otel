"""Shared reference data: the metrics batches that the Mojo tests send.
Must mirror `make_metrics` in tests/test_otap_metrics.mojo and friends."""
BASE = 1_700_000_000_000_000_000
DELTA, CUMULATIVE = 1, 2


def attrs_for(k):
    return {"host": f"h{k % 2}", "core": k, "ratio": 0.25 * k, "up": k % 2 == 0}


def metrics(b):
    """Batch b -> list of metric dicts (kind: gauge | sum | histogram)."""
    t = BASE + b * 1000
    out = []
    out.append(dict(name="temp.gauge", desc="temperature", unit="Cel", kind="gauge", points=[
        dict(time=t + k, int=20 + 10 * b + k, attrs=attrs_for(k)) for k in range(3)]))
    out.append(dict(name="req.total", desc="", unit="1", kind="sum", temp=CUMULATIVE, mono=True, points=[
        dict(start=t - 500, time=t + k, double=1.5 * (k + 1) + b, attrs={"route": f"/r{k}"})
        for k in range(3)]))
    out.append(dict(name="queue.delta", desc="", unit="", kind="sum", temp=DELTA, mono=False, points=[
        dict(start=t - 10, time=t + k, int=k - 1, attrs={} if k == 0 else {"q": "main"})
        for k in range(3)]))
    hp = []
    for k in range(2):
        p = dict(start=t - 20, time=t + k, count=k + 1 + 2 + 3 + b + 4,
                 sum=10.5 * (k + 1), bounds=[1.0, 5.0, 10.0],
                 buckets=[k + 1, 2, 3, b + 4],
                 attrs={"method": "GET" if k == 0 else "POST", "code": 200 + k})
        if k == 0:
            p["min"] = 0.5
            p["max"] = 12.0
        hp.append(p)
    out.append(dict(name="latency", desc="request latency", unit="ms", kind="histogram",
                    temp=DELTA, points=hp))
    out.append(dict(name="load", desc="", unit="", kind="gauge", points=[
        dict(time=t, double=0.5 + b, attrs={})]))
    return out


def ident(n, seed):
    return bytes((seed * 16 + i) & 255 for i in range(n)).hex()


def ex(v, t, seed=0, attrs=None):
    e = dict(time=t, attrs=attrs or {}, span=ident(8, seed) if seed else None,
             trace=ident(16, seed) if seed else None)
    e["int" if isinstance(v, int) else "double"] = v
    return e


def rich(b):
    """Reference for make_rich_metrics (tests/pyref/metrics_data.mojo).
    kinds: gauge | sum | histogram | exp_histogram | summary. Points may carry
    flags and exemplars."""
    t = BASE + b * 1000 + 500000
    out = []
    out.append(dict(name="ex.gauge", desc="", unit="1", kind="gauge", points=[
        dict(time=t, int=7, attrs={"k": "a"}, exemplars=[
            ex(100, t - 5, 1, {"filter": "x", "n": 1 + b}), ex(100, t - 4, 2),
            ex(2.5, t - 3, 0, {"d": True})]),
        dict(time=t + 1, int=8, attrs={}, flags=1, exemplars=[ex(100, t, 1, {"filter": "y"})]),
        dict(time=t + 2, int=9, attrs={}, exemplars=[ex(100, t + 1, 3), ex(101, t + 2)]),
        dict(time=t + 3, int=10, attrs={}),
        dict(time=t + 4, double=1.0, attrs={}, exemplars=[ex(2.5, t + 3, 4), ex(2.5, t + 4, 5)]),
    ]))
    out.append(dict(name="ex.sum", desc="", unit="", kind="sum", temp=CUMULATIVE, mono=True, points=[
        dict(start=t - 100, time=t + k, double=0.5 * (k + 1), attrs={"route": f"/e{k}"},
             exemplars=[ex(0.25, t + k - 1, 6 + k), ex(3 + b, t + k)]) for k in range(2)]))
    out.append(dict(name="ex.hist", desc="", unit="ms", kind="histogram", temp=DELTA, points=[
        dict(start=t - 50, time=t, count=3, sum=6.0, bounds=[2.0], buckets=[1, 2], flags=1,
             attrs={"method": "GET"},
             exemplars=[ex(1.5, t - 1, 8, {"user": "u1"}), ex(1.5, t - 2, 9)]),
        dict(start=0, time=t + 1, count=1, sum=9.0, bounds=[2.0], buckets=[0, 1], attrs={},
             exemplars=[ex(9, t)]),
    ]))
    out.append(dict(name="ex.exp", desc="", unit="s", kind="exp_histogram", temp=DELTA, points=[
        dict(start=t - 10, time=t, count=10, sum=15.5, scale=2, zero=1, zthr=0.001,
             pos=(-3, [1, 2, 3]), neg=(2, [1, 2]), min=-4.0, max=9.0,
             attrs={"a": "b", "n": b}, exemplars=[ex(3.5, t - 1, 10, {"fa": 0.5})]),
        dict(start=0, time=t + 1, count=5, sum=5.0, scale=-1, zero=0, zthr=0.0,
             pos=(0, [5]), neg=(0, []), attrs={}, flags=1),
        dict(start=0, time=t + 2, count=2, sum=10.75, scale=0, zero=0, zthr=0.0,
             pos=(7, [2]), neg=(0, []), attrs={"a": "b"},
             exemplars=[ex(3.5, t + 1, 11), ex(7.25, t + 2)]),
    ]))
    out.append(dict(name="ex.summary", desc="summary", unit="ms", kind="summary", points=[
        dict(start=t - 20, time=t, count=5, sum=12.5,
             quantiles=[(0.0, 0.1), (0.5, 2.0), (0.99, 9.5), (1.0, 10.0)],
             attrs={"svc": "a", "n": 3}),
        dict(start=0, time=t + 1, count=0, sum=0.0, quantiles=[], attrs={}, flags=1),
        dict(start=0, time=t + 2, count=1, sum=1.0, quantiles=[(0.5, 1.0)],
             attrs={"svc": "a", "n": 3}),
    ]))
    out.append(dict(name="plain.gauge", desc="", unit="", kind="gauge", points=[
        dict(time=t, int=1, attrs={})]))
    return out
