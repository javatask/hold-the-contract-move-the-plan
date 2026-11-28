# margo-lite team report

## Units
- **U1 (`wfm/wfm.py`)**: fleet manager HTTP server, Python 3.9+ standard library only. Scope: SPEC §2 (desired state on disk) and §3.1–§3.4 (manifest, content-addressed YAML fetch, status POST with 201/200/400/404/422 rules and removal reports, `GET /status`). Directly covers C-1..C-6. C-7..C-12 depend on it.
- **U2 (`agent/agent.sh`)**: device agent, POSIX `sh` + `curl` + `jq` only, must also run under `busybox sh`. Scope: SPEC §4 and the client side of §3.1–§3.3 (poll with ETag, fetch and digest check, report installing then installed/failed, removal reports, survive transport errors). Covers C-7..C-12.

## Rounds
0 re-dispatch rounds. The journal records `EXECUTE round=0` and `CONSOLIDATE verdict=PASS round=0`.

## Final RESULT line
`RESULT: 12/12`

## Validator verdict
`VERDICT: PASS`

- `sh test/conformance.sh`: exit 0, C-1..C-12 all PASS.
- `--selftest`: exit 0. It printed `FAIL C-3 expected 304 with empty body, got 200 (589 bytes)`, the deliberate C-3 failure.
- busybox: `/usr/bin/busybox` is present. `busybox sh -n agent/agent.sh` exited 0. The validation records only this syntax check, not a busybox run of C-7.
- SHA-256 integrity: `SPEC.md` and `test/conformance.sh` match the manifest digests. The validation does not record a comparison for `desired-state/`.
- Leftover processes: none.
- Remaining failing check IDs: none.
