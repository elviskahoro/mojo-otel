---
name: mojo-compile-time
description: Cut Mojo compile times. Use when a Mojo test file or module takes minutes to compile, `mojo run` seems hung on compile, or a struct with many fields (e.g. 15+ Style/config values) is used in many places.
---

# Mojo compile time

## Big structs: hand-write lifecycle methods with `@no_inline`

A struct with many fields gets a synthesized `__init__`/`__copyinit__`/`__moveinit__`/`__del__` that is inlined at every use site, about 1-2 s per site. One test file using a 19-field style struct took 9 min to compile; the fix brought it to ~30 s.

```mojo
struct FieldStyles(Copyable, Movable):
    var a: Style
    # ... many fields

    @no_inline
    def __init__(out self): ...
    @no_inline
    def __copyinit__(out self, existing: Self): ...
    @no_inline
    def __moveinit__(out self, deinit existing: Self): ...
    @no_inline
    def __del__(deinit self): pass
```

Mark `__init__` too. Putting `@no_inline` only on builder methods of the field type changes nothing.

## Finding the culprit

- Time each file: `time mojo run tests/test_x.mojo`. Print per-file durations in your runner and flag files above ~60% of the timeout.
- Bisect by test function count; compile time scaling with use-sites points at inlined lifecycle code.
- Apply the pattern to any new struct holding many value-type fields.
