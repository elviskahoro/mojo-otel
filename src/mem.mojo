"""Raw byte buffers for FFI (Mojo 1.3: `alloc` returns an owning `Allocation`).

`Buf` owns n bytes (zero-filled), frees on drop, and exposes the address as an
`Int` so it can be passed straight to `external_call` / `OwnedDLHandle.call`.
"""

from std.memory import alloc, Layout
from std.memory.alloc import ManagedAllocation
from std.os import abort


struct Buf(Movable):
    var mem: ManagedAllocation[UInt8]
    var n: Int

    def __init__(out self, n: Int):
        self.mem = alloc[UInt8](Layout[UInt8](length=n)).into_managed()
        self.n = n
        var p = self.mem.unsafe_ptr()
        for i in range(n):
            p.unsafe_offset(i).unsafe_store(UInt8(0))

    def addr(self) -> Int:
        return Int(self.mem.unsafe_ptr())

    def in_bounds(self, i: Int) -> Bool:
        return i >= 0 and i < self.n

    def get(self, i: Int) -> UInt8:
        if i < 0 or i >= self.n:
            abort(
                "Buf.get: index "
                + String(i)
                + " out of bounds (n="
                + String(self.n)
                + ")"
            )
        return self.mem.unsafe_ptr().unsafe_load(i)

    def set(mut self, i: Int, v: UInt8):
        if i < 0 or i >= self.n:
            abort(
                "Buf.set: index "
                + String(i)
                + " out of bounds (n="
                + String(self.n)
                + ")"
            )
        self.mem.unsafe_ptr().unsafe_store(i, v)

    def get_int(self, byte_off: Int) -> Int:
        """Native-endian 64-bit load at a byte offset."""
        var v = 0
        for k in range(8):
            v |= Int(self.get(byte_off + k)) << (8 * k)
        return v

    def set_int(mut self, byte_off: Int, v: Int):
        for k in range(8):
            self.set(byte_off + k, UInt8((v >> (8 * k)) & 0xFF))

    def get_i32(self, byte_off: Int) -> Int:
        var v = 0
        for k in range(4):
            v |= Int(self.get(byte_off + k)) << (8 * k)
        return v

    def set_i32(mut self, byte_off: Int, v: Int):
        for k in range(4):
            self.set(byte_off + k, UInt8((v >> (8 * k)) & 0xFF))


def cstr(mut s: String) -> Int:
    """Address of a NUL-terminated copy of `s`'s bytes (valid while `s` lives)."""
    return Int(s.as_c_string_span().ptr())


def addr_of(data: Span[UInt8, _]) -> Int:
    return Int(data.unsafe_ptr())


def byte_at(addr: Int, i: Int) -> UInt8:
    return Pointer[UInt8, MutAnyOrigin](unsafe_from_address=addr).unsafe_load(i)


def peek_int(addr: Int) -> Int:
    """Native-endian 64-bit load from an arbitrary address."""
    var v = 0
    for k in range(8):
        v |= Int(byte_at(addr, k)) << (8 * k)
    return v


def poke_byte(addr: Int, i: Int, v: UInt8):
    Pointer[UInt8, MutAnyOrigin](unsafe_from_address=addr).unsafe_store(i, v)


def poke_int(addr: Int, v: Int):
    """Native-endian 64-bit store to an arbitrary address."""
    for k in range(8):
        poke_byte(addr, k, UInt8((v >> (8 * k)) & 0xFF))
