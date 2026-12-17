---
name: mojo-testing
description: Write, run, shard and debug Mojo test suites (TestSuite, `mojo run tests/test_*.mojo`). Use when adding Mojo tests, when a test file hangs or runs too slowly, when tests behave differently under xargs/background jobs, or when setting up a parallel/sharded test runner.
---

# Testing Mojo

## Test files

- One self-contained module per file, `tests/test_<area>.mojo`, ending with
  `TestSuite.discover_tests[__functions_in_module()]().run()`.
- Run one file: `pixi run mojo run -I build -I . tests/test_x.mojo`.
- Put a requirement ID (`CMP-SPN-003`) in the test name or docstring so `grep -r ID tests/` finds its test.
- Threads get raw pointers only, and the owner needs a keepalive after the last `join` (see `mojo-lifetimes-threads-ffi`).
- Don't pass list elements straight into variadic calls (see `mojo-gotchas`).

## Runner design (template: `references/test.sh.example`)

1. **Per-file timeout** (`timeout --kill-after=10 $N`, default 300 s) printing `TIMEOUT: <file>`. One hung file otherwise eats the whole CI limit and hides that the rest is fast.
2. **Concurrent files via `xargs -P`**: xargs/background jobs replace stdin with `/dev/null`. Save the caller's stdin (`exec 3<&0`) and give it back per test (`<&3`) for tests that read stdin.
3. **Buffer each file's output** and print it whole to avoid interleaving.
4. **Shard by file size, not name**: `ls -S`, deal round-robin across `TOTAL` shards (`i % TOTAL == INDEX`). 4 shards x 4 jobs cut a suite from >15 min to ~3.5 min.
5. **Per-file duration report** (informational), flagging files above 60% of the timeout.
6. Fail if a shard ran zero files unexpectedly; an empty `tests/` is a valid empty suite.

## Debugging

- Hang: bisect with a copy of the file whose `main` calls each test after `print("RUN <name>", file=stderr)`.
- Thread stacks: see `mojo-lifetimes-threads-ffi`.
- Segfault after the summary with a deliberately leaked thread: `_exit(0)` after a passing run.
- Test on Linux (no controlling tty, pty `EIO`), not only macOS.

The `.example` script is from a real project; strip its project-specific harness steps before reuse.
