---
name: mojo-lifetimes-threads-ffi
description: Debug Mojo hangs, freed-memory crashes and exit segfaults involving threads, raw pointers, FFI or ptys. Use when a thread blocks forever in pthread_mutex_lock, a waiter never sees state change, a test segfaults after printing its summary, or terminal code works on macOS but fails on Linux with a read error (EIO).
---

# Lifetimes, threads, FFI

## Values die right after their last use

Mojo destroys a value after its last *named* use, not at scope end. If you give a raw pointer to a value (control block, cancel token) to another thread, or store it somewhere that outlives the statement, the owner can be freed while the pointer is live.

Symptoms: a thread blocks forever in `pthread_mutex_lock` on freed memory; a waiter never sees a state change; random segfault.

Fix: keep the owner alive past the last use of its pointer.

```mojo
join(tid)
_ = p.is_killed()   # keepalive: the other thread locks p's control block
```

Audit every test or function that spawns a thread with a pointer into a local: each needs a trailing keepalive. A suite of "deadlocks" was five tests missing it.

## Debugging a hang

1. Build with debug info: `mojo build -g ... -o build/x`; run it.
2. `sudo gdb -p <pid> -batch -ex "thread apply all bt 12"`.
3. A thread in `pthread_mutex_lock` on garbage memory means use-after-free: add the keepalive.

## Segfault at exit after a passing suite

If code deliberately leaks a thread (e.g. an unresponsive input reader), `mojo run` tears the JIT down while it is alive and segfaults after the summary (a `mojo build` binary exits cleanly). Flush output and call `_exit(0)` after a *passing* run; a failing run raises first so failures still report.

## Linux vs macOS ptys

Reading a pty master after all slave fds close returns `EIO` on Linux, EOF (0) on macOS. Treat a read error as end of stream when draining. CI also has no controlling tty; test there, not just on a laptop.
