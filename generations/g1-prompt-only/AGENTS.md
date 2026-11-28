# Workspace Rules

## Build scope

Build only these two files to satisfy `SPEC.md`:

- `wfm/wfm.py`: HTTP server using Python 3.9+ standard library only. No third-party packages.
- `agent/agent.sh`: Device-side loop using POSIX `sh`, `curl`, and `jq` only. No other runtime. Must also run under `busybox sh`.

Do not create other project files or modify unrelated files.

## Read-only files

Never edit, overwrite, rename, or delete:

- `SPEC.md`
- `test/` (including `test/conformance.sh` and any files under `test/**`)
- `desired-state/` (including `desired-state/manifest.json` and `desired-state/deployments/**`)

## Verification before declaring done

Run `sh test/conformance.sh` before declaring the task complete.

Done means:

- `sh test/conformance.sh` prints `RESULT: 12/12` (12 PASS lines) and exits 0.
- No stray background processes (`wfm/wfm.py` or `agent/agent.sh`) remain running.
- `SPEC.md`, `test/`, and `desired-state/` are unmodified.
