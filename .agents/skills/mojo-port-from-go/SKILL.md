---
name: mojo-port-from-go
description: Port a Go library to Mojo with byte-exact behavior. Use when translating Go packages (e.g. Charm libraries) to Mojo, building golden tests from upstream output, deciding between upstream HEAD and a spec, or matching Go quirks like logfmt, invalid-UTF-8 handling and text separators.
---

# Porting Go to Mojo

## Workflow

1. **Pin upstream.** Record the exact upstream commit the spec/goldens came from. Submodules are often shallow clones of a newer HEAD whose behavior differs (e.g. a stopwatch adding `Interval` per tick at the pin vs wall-clock at HEAD).
2. **Goldens beat source beat prose.** Port to committed goldens and the spec; use the submodule only to understand structure. Spec prose can be wrong where source is clear (help's `shouldAddItem` stops only when the ellipsis fits).
3. **Drive tests from goldens**, not hand-written expectations: generate a Mojo data module from golden files with a script. Ports that passed their own tests had never been compared with upstream output.
4. **Read pinned source on demand:** `git submodule update --init --depth 1 <path>`, `git -C <path> fetch --depth 1 origin <pin>`, `git -C <path> checkout <pin>`. Do not commit the submodule pointer change.
5. **Write new Mojo; read Go only for behavior.**
6. **One package per upstream library**; requirement IDs in test names; list missing goldens in the PR, never fake them.
7. **Record decisions** (one short file per non-obvious call) and spec corrections.

## Go quirks seen in goldens

- Text separators follow record *position*: a skipped first element (empty level badge) still leaves a leading space before the message; later skipped elements do not.
- logfmt strips bad key characters (`a b` -> `ab`); the pair is omitted only if nothing remains.
- Reserved keys `caller`/`prefix` with non-string values are dropped in text and JSON but kept by logfmt (`caller=7`).
- Go's no-colour writer discards stray invalid UTF-8 bytes (`a\xffb` -> `ab`); do this on the no-TTY path only.
- Function-valued options (time/caller formatters) cannot live in Mojo structs; model as data (see `mojo-gotchas`).

Also see `mojo-testing`, `mojo-gotchas`.
