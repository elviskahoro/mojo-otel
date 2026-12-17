---
name: mojo-ci-sandbox
description: Set up reproducible Mojo builds and CI. Use when pinning the Mojo toolchain with pixi, making CI caching work, reproducing a CI-only failure, iterating in a remote Linux sandbox, or when CI is green but you doubt it ran.
---

# Mojo CI and sandboxes

## Toolchain

- Pin Mojo exactly (`==`) in `pixi.toml`; commit `pixi.lock`; CI runs `pixi install --locked`.
- Wrap every call in `pixi run` so `mojo` is on PATH.
- If you call `mojo` directly with a package layout like `src/` imported as `pkg`, create the symlink first: `mkdir -p build && ln -sfn ../src build/pkg`, then `mojo run -I build -I . file.mojo`.

## Iterate on Linux, not the laptop

Many failures are Linux-only (pty `EIO`, no controlling tty). Use a persistent Linux sandbox/CI box with the cached toolchain that syncs uncommitted edits, so no commit or push is needed. Measured: first start ~1 min, then one test file ~4 s. Reproduce a CI-only failure there before guessing.

## CI rules

- A green status is not proof a step worked: read task logs, especially steps calling third parties (e.g. a review bot's verdict line).
- Cache `pixi install` on `pixi.toml` + `pixi.lock` only (file filters limit both the cache key and files on disk).
- Private repo clones need an explicit token, else failures surface in an unrelated "get-latest-sha" step as "Invalid username or token".
- Check CI before merging; a red `main` can go unnoticed for weeks.
- Give each test file a timeout and shard by size (see `mojo-testing`).

RWX-specific commands: `references/rwx.md`.
