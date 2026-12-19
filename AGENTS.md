# Agent instructions

## Build, test and run only in the RWX sandbox

**Never** install pixi/Mojo or build, test or run servers in your own workspace
VM (the Conductor cloud sandbox, a local machine, etc.). Do all of that in the
**RWX sandbox** via the `rwx` CLI. The workspace VM is for editing, git and
the `gh` / `rwx` CLIs only. Don't conclude "there's no Mojo/pixi here, so I can't
verify": run it in RWX.

```bash
export RWX_ACCESS_TOKEN="$(printenv RWX_ACCESS_TOKEN_<OWNER>)"   # e.g. RWX_ACCESS_TOKEN_ELVISKAHORO
rwx sandbox exec -- bash -c 'export PATH=$HOME/.pixi/bin:$PATH; pixi run test'
rwx sandbox exec -- pixi run -e python314 build-python-ext build/python_ext
```

- Run from your own worktree directory; uncommitted changes are shipped to the
  sandbox as a patch, and files written there (e.g. `dist/`) are pulled back.
- Long jobs: `rwx sandbox background --key <k> -- ...`, then
  `rwx sandbox background logs --key <k> --follow`; stop with
  `rwx sandbox background stop --key <k>` and `rwx sandbox stop`.
- See the "Develop" section of `README.md` for worktree and test conventions.

## RWX skills

Installed in `.agents/skills/` (from `rwx-cloud/skills`): `rwx`, `migrate-from-gha`,
`review-gha-migration`. Read `rwx` before editing anything in `.rwx/`; run
`rwx lint` on every change.

## Mojo skills

Installed in `.agents/skills/` (from `elviskahoro/mojo-skills`). Read the
relevant one before touching Mojo code:

- `mojo-gotchas`
- `mojo-lifetimes-threads-ffi`
- `mojo-testing`
- `mojo-compile-time`
- `mojo-ci-sandbox`
- `mojo-port-from-go`

**Contributing back.** If you learn something durable and non-obvious about
Mojo (a compiler/JIT quirk, crash, lifetime bug, CI gotcha, test-runner trick)
that the skills don't cover or get wrong, file an issue at
https://github.com/elviskahoro/mojo-skills/issues with
`gh issue create -R elviskahoro/mojo-skills`. Search existing issues first to
avoid duplicates. Include:

- Title: `[skill-name] short summary` (or `[new-skill]`)
- Symptom, cause, and fix/snippet
- Mojo version
- Which skill it belongs in

Never include secrets, private repo code, or personal details.

**Refresh skills** with `npx skills update` (or re-run
`npx skills add elviskahoro/mojo-skills -y`).
