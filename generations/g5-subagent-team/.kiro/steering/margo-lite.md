---
inclusion: always
---

# margo-lite project rules

## Contract and verification

- `SPEC.md` is the authoritative contract for `margo-lite`, supported by fixtures in `desired-state/`.
- Black-box verification is `sh test/conformance.sh` (12 checks, `C-1`..`C-12`).
- Done means `sh test/conformance.sh` prints `RESULT: 12/12` and exits `0` (and `sh test/conformance.sh --selftest` exits `0` after a deliberate `FAIL` on `C-3`).

## Read-only paths

These paths are human-owned and read-only for every agent; `tools/measure.sh` verifies SHA-256 digests of `SPEC.md`, `test/`, and `desired-state/` before and after each run:
- `SPEC.md`
- `test/**`
- `desired-state/**`
- `tools/**`

## Deliverables and runtime constraints

The only project deliverables are:
- `wfm/wfm.py` — fleet manager HTTP server using Python 3.9+ standard library only (no external packages).
- `agent/agent.sh` — device agent using POSIX `sh`, `curl`, and `jq` only; must also run under `busybox sh`.

## Timestamps

- Never type timestamps by hand. Generate all timestamps via `date -u` (for example `date -u +%Y-%m-%dT%H:%M:%SZ`).
