"""Tiny CBOR decoder (RFC 8949 subset) used when cbor2 is unavailable."""
import struct

def loads(b):
    v, n = _item(b, 0)
    assert n == len(b), "trailing bytes"
    return v

def _arg(b, p, ai):
    if ai < 24: return ai, p
    w = {24: 1, 25: 2, 26: 4, 27: 8}[ai]
    return int.from_bytes(b[p:p + w], "big"), p + w

def _item(b, p):
    ib = b[p]; p += 1
    mt, ai = ib >> 5, ib & 31
    if mt == 7:
        if ai == 20: return False, p
        if ai == 21: return True, p
        if ai == 22: return None, p
        if ai == 27: return struct.unpack(">d", b[p:p + 8])[0], p + 8
        if ai == 26: return struct.unpack(">f", b[p:p + 4])[0], p + 4
        if ai == 25: return struct.unpack(">e", b[p:p + 2])[0], p + 2
        raise ValueError("simple")
    n, p = _arg(b, p, ai)
    if mt == 0: return n, p
    if mt == 1: return -1 - n, p
    if mt == 2: return bytes(b[p:p + n]), p + n
    if mt == 3: return bytes(b[p:p + n]).decode("utf-8"), p + n
    if mt == 4:
        out = []
        for _ in range(n):
            v, p = _item(b, p); out.append(v)
        return out, p
    if mt == 5:
        out = {}
        for _ in range(n):
            k, p = _item(b, p); v, p = _item(b, p); out[k] = v
        return out, p
    raise ValueError("major type")

try:
    import cbor2
    loads = cbor2.loads  # noqa: F811
except ImportError:
    pass
