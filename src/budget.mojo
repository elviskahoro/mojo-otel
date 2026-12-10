"""Server-wide in-flight decoded-bytes budget (SEC-100).

One small heap block per collector (owned by the Engine, 24 bytes: limit, bytes in
flight, refusals) whose address is handed to every HTTP/1 server, gRPC server and
Arrow reader, so concurrent connections draw on one pool instead of each being
allowed its own `max_decoded_bytes`. Address 0 means "no budget". The poll loop is
single threaded, so plain loads and stores are race free.
"""

from std.os import getenv

from mojo_otel.mem import peek_int, poke_int

comptime DEFAULT_BUDGET_BYTES = 268435456  # 256 MiB
comptime BUDGET_BLOCK_BYTES = 24
comptime _UNLIMITED = 1 << 60


def budget_init(addr: Int, limit: Int):
    poke_int(addr, limit)
    poke_int(addr + 8, 0)
    poke_int(addr + 16, 0)


def budget_available(addr: Int) -> Int:
    """Bytes that may still be reserved."""
    if addr == 0:
        return _UNLIMITED
    return max(0, peek_int(addr) - peek_int(addr + 8))


def budget_in_flight(addr: Int) -> Int:
    return 0 if addr == 0 else peek_int(addr + 8)


def budget_refused(addr: Int) -> Int:
    return 0 if addr == 0 else peek_int(addr + 16)


def budget_reserve(addr: Int, n: Int) -> Bool:
    """Take `n` bytes; False (and a refusal is counted) when the pool is short."""
    if addr == 0 or n <= 0:
        return True
    if n > budget_available(addr):
        poke_int(addr + 16, peek_int(addr + 16) + 1)
        return False
    poke_int(addr + 8, peek_int(addr + 8) + n)
    return True


def budget_release(addr: Int, n: Int):
    if addr == 0 or n <= 0:
        return
    poke_int(addr + 8, max(0, peek_int(addr + 8) - n))


def budget_limit_from_env() -> Int:
    """`MOJO_OTELCOL_MAX_INFLIGHT_DECODED_MIB` (a positive integer) or the 256 MiB
    default. Applies to the whole process (all receivers)."""
    var v = getenv("MOJO_OTELCOL_MAX_INFLIGHT_DECODED_MIB")
    var n = 0
    if v.byte_length() == 0:
        return DEFAULT_BUDGET_BYTES
    for b in v.as_bytes():
        if b < 48 or b > 57 or n > (1 << 30):
            return DEFAULT_BUDGET_BYTES
        n = n * 10 + Int(b) - 48
    return n * 1048576 if n > 0 else DEFAULT_BUDGET_BYTES
