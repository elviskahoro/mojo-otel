# RWX specifics

```bash
export RWX_ACCESS_TOKEN=...   # CLI reads only this name; never print it
rwx sandbox exec -- pixi run mojo run -I build -I . tests/test_x.mojo
rwx sandbox exec -- bash -c 'TUI_TEST_PART=mojo RWX_PARALLEL_INDEX=0 RWX_PARALLEL_TOTAL=8 pixi run bash scripts/test.sh'
rwx sandbox push      # sync only
rwx sandbox stop      # tear down
rwx run .rwx/ci.yml --wait --fail-fast   # CI on local changes, no push
rwx results <run-id>; rwx logs <task-id>
rwx lint .rwx/ci.yml
```

- `filter:` on a task limits its cache key and workspace files; the task still needs `use: code`.
- `git/clone` of a private repo needs `github-token: ${{ github.token }}`.
- Sandboxes are keyed by git branch + config path; worktrees get separate sandboxes.
- Stage new files with `git add` before `rwx run`.
