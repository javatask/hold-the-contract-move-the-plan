---
inclusion: always
---

# Technical Constraints: margo-lite

## Fleet Manager (`wfm/wfm.py`)

- Runtime: Python 3.9+ standard library only. Do not import third-party packages (no `PyYAML`, `requests`, `flask`, or similar).
- Desired state loading: read `desired-state/manifest.json` and `desired-state/deployments/<name>.yaml` at startup. Serve YAML files as exact raw bytes; extract only `metadata.name` and `spec.components[].name` using a line-based parser.
- Manifest stability: serialize `GET /api/v1/deployments` JSON deterministically (sorted keys, fixed separators, UTF-8) so repeated requests return identical bytes and the quoted `ETag` matches `"sha256:<hex>"` of the exact `200` body bytes.
- Read `test/conformance.sh` before finalizing CLI flags or environment variables for `wfm/wfm.py` so startup options (such as bind host, port, and desired-state directory) match what the test harness invokes.

## Device Agent (`agent/agent.sh`)

- Runtime: POSIX `sh`, `curl`, and `jq` only. Do not invoke `python3`, `perl`, `node`, or `bash`.
- Portability: must run cleanly under both system `/bin/sh` and `busybox sh`. Avoid bashisms (`[[ ]]`, arrays, `set -o pipefail`, `$RANDOM`, process substitution, `function` keyword, non-POSIX `local` assumptions if unsafe).
- Digest verification: compute SHA-256 portably (for example `sha256sum`, falling back to `shasum -a 256` if `sha256sum` is absent).
- Reproducible failure simulation: when `SEED` is set, compute deterministic draws in `0..99` using portable integer arithmetic (POSIX `$(( ... ))` or `awk`) so repeated runs with the same `SEED` and `FAIL_RATE` produce the same sequence of final states.
- Resilience: never exit on `curl` transport errors or HTTP 5xx responses during polling; log the error and sleep `POLL_SECONDS`.
- Persistence: write ETag and known digests to `STATE_DIR` (default `./.agent-state`) only after every status report for that manifest returns HTTP `200` or `201`.

## Verification

- `sh test/conformance.sh` — must print 12 `PASS` lines and `RESULT: 12/12` and exit `0`.
- `sh test/conformance.sh --selftest` — must exit `0` after seeing its intentional `FAIL` on C-3.
- `busybox sh agent/agent.sh` — must pass C-7 where `busybox` is available.
