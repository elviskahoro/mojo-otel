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
