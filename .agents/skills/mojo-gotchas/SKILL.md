---
name: mojo-gotchas
description: Fixes for Mojo 1.2 compiler/JIT errors and crashes. Use when writing or debugging Mojo and you hit "fn" errors, file-scope expression or global-variable errors, a segfault inside libKGENCompilerRTShared.so, compiler out-of-memory, "aliasing values passed immutably", `Optional` rejected for function types, `len(String)` errors, or `math` import failures.
---

# Mojo 1.2 gotchas

Verified on Mojo 1.2.0. Re-check on newer toolchains before trusting a "bug" entry.

## Syntax and stdlib changes

| Symptom | Fix |
| --- | --- |
| `fn` rejected | Use `def` (add `raises` where needed). |
| Expression at file scope (`__all__ = [...]`) | Not allowed; delete it. |
| `import math` fails | `from std.math import exp, sqrt`. |
| `len(String)` rejected | `s.byte_length()`. |
| Helper method with `out self` | Not allowed; do the work inline in `__init__`. |
| Unused result warning/error | Discard explicitly: `_ = list.pop()`. |
| Module named `global` | `global` is a keyword; pick another name. |

## No global variables

`var counter = ...` at file scope is an error. For lazily created process-wide state with a real value:

```mojo
from std.ffi import _Global

def _init() -> Logger: ...
comptime _DEFAULT = _Global["unique_name", _init]
var p = _DEFAULT.get_or_create_ptr()   # raises; mutable pointer
p[] = new_value
```

`init_pointee_move` does not exist on these pointer types, so malloc-and-move does not work. For plain integers only, one anonymous `mmap` page at a fixed hint address (`MAP_FIXED_NOREPLACE`) works; it is not atomic across threads.

## Crashes

- **List element into a variadic call** (`style.render(frames[i])` with `*strs: String`) crashes `mojo run` inside `libKGENCompilerRTShared.so`. Copy to a local first: `var f = frames[i]; style.render(f)`.
- **`Optional[BigStruct]`** crashes the JIT at runtime. **Struct-valued default arguments** (`p: Painter = Painter()`) OOM the compiler. Pass the struct explicitly (bool + value, or an overload).
- **Function types** cannot be stored in `Optional` or struct fields ("`T` has `AnyType` type"), and a plain `def` passed to a `def(...) raises -> String` parameter fails ("cannot be converted ... thin"). Model the choice as data (enum/flags) and dispatch by name.

## Aliasing

`s = String(s[byte=0:end])` fails with "aliasing values passed immutably". Bind a temporary: `var t = String(s[byte=0:end]); s = t`.

## See also

`mojo-lifetimes-threads-ffi` for destruction-order bugs, `mojo-compile-time` for slow builds.
