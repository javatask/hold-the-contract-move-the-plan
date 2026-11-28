# Implementation Plan: margo-lite

## Overview

Build the two deliverables, `wfm/wfm.py` (Python 3.9+ stdlib) and `agent/agent.sh` (POSIX sh, curl, jq), in that order, then verify with `test/conformance.sh`. No other files are created. `SPEC.md`, `test/**`, `desired-state/**` and `tools/**` are read-only. Read `test/conformance.sh` before starting task 1 to confirm CLI flags and environment variables.

## Tasks

- [x] 1. Build the fleet manager `wfm/wfm.py`
  - [x] 1.1 Create startup, argument parsing and desired-state loading
    - Create `wfm/wfm.py` with lenient `parse_args` (port, host, directory from flags, positionals and env as in the design)
    - Implement `parse_yaml_names` (line-based `metadata.name` and `spec.components[].name`) and `load_desired_state`
    - Read YAML as raw bytes, compute digests, build the cached manifest body (sorted keys, compact separators, UTF-8) and its quoted `"sha256:<hex>"` ETag
    - Exit non-zero with a stderr message on a missing directory or unreadable manifest
    - _Requirements: 1.1, 1.2, 2.1_

  - [x] 1.2 Implement the manifest and deployment GET endpoints
    - Add `ThreadingHTTPServer` with `allow_reuse_address = True` and a `Handler` with a top-level exception guard
    - `GET /api/v1/deployments`: `200` with `application/vnd.margo.manifest.v1+json` and ETag, or `304` with empty body on matching `If-None-Match`
    - `GET /api/v1/deployments/{id}/{digest}`: `200` with `application/yaml`, `ETag: "<digest>"` and raw bytes, else `404`
    - Return `404` for unknown paths and `405` for wrong methods on known paths
    - _Requirements: 1.1, 1.2, 1.3, 2.1_

  - [x] 1.3 Implement status reporting and observability
    - Add `ReportStore` (lock-protected; `201` first report, `200` after) and `GET /status` returning `{id: {reports, last, at}}` with UTC ISO-8601 timestamps
    - Add `validate_status_report` with the order 400, then 404, then 422 (states, precedence `failed > removing > installing > pending > removed > installed`, component set, `error` object, `error.source` rules)
    - Accept `removing` and `removed` reports for deployment ids absent from the current manifest
    - Wire `POST /api/v1/deployments/{id}/status` to validation and the store
    - _Requirements: 3.1, 3.2, 4.1, 5.4_

- [x] 2. Checkpoint - Verify the fleet manager
  - Start `wfm` with the invocation used by `test/conformance.sh`, check C-1 to C-6 behaviour with `curl`, and confirm the manifest bytes and ETag are stable. Ensure all tests pass, ask the user if questions arise.

- [x] 3. Build the device agent `agent/agent.sh`
  - [x] 3.1 Create the script skeleton and helpers
    - Create `agent/agent.sh` with environment defaults, startup check for `curl` and `jq` (exit `2` if missing), `STATE_DIR` and `STATE_DIR/tmp` creation
    - Implement `log`, `sha256_of` (`sha256sum`, falling back to `shasum -a 256`), the seeded LCG `rand100`, `yaml_name`, `yaml_components`, `build_report` (via `jq -n`), `post_report` and `report_ok`
    - Use POSIX constructs only; no `local`, `[[ ]]`, arrays or `$RANDOM`
    - _Requirements: 5.1, 5.5_

  - [x] 3.2 Implement the poll cycle with fetch, verify and install reporting
    - Poll with `If-None-Match` from the saved `etag`; log `no-change` on `304`; log an error and continue on transport failure, `5xx` or unexpected codes
    - Fetch each deployment whose `id digest` is not in `held`, verify SHA-256 (report `failed` with `DIGEST_MISMATCH` on mismatch), and stage the YAML
    - Report `installing` for all components, draw once against `FAIL_RATE`, then report `installed` or `failed` with `SIMULATED_FAILURE` on one component (second draw picks it) and correct `error.source` values
    - Set `adoptedManifestVersion` from the manifest
    - _Requirements: 5.1, 5.2, 5.3, 5.5_

  - [x] 3.3 Implement removals, persistence and the main loop
    - Report `removing` then `removed` for held deployments missing from the manifest, using the stored YAML for component names
    - Persist `etag`, `manifest_version`, `held` and YAML files via temp file and `mv` only when every report returned `200` or `201`, no fetch failed and no digest mismatch occurred; delete YAML of removed deployments
    - Implement `main`: loop `poll_once`, sleep `POLL_SECONDS`, exit `0` after one cycle when `ONCE=1`, and never exit on transport or `5xx` errors
    - _Requirements: 5.1, 5.4, 5.6_

- [x] 4. Checkpoint - Verify the agent against the fleet manager
  - Run the agent with `ONCE=1 FAIL_RATE=0` and `FAIL_RATE=100` against a running `wfm` under `sh`, and confirm `GET /status`, a second-cycle `no-change`, and no forbidden constructs (`python3`, `bash`, `[[`, `$RANDOM`). Ensure all tests pass, ask the user if questions arise.

- [x] 5. Final verification
  - [x] 5.1 Run the full conformance suite
    - Run `sh test/conformance.sh` and confirm 12 `PASS` lines, `RESULT: 12/12` and exit `0`
    - Fix any failing check in `wfm/wfm.py` or `agent/agent.sh` only, then rerun
    - _Requirements: 1.1, 1.2, 1.3, 2.1, 3.1, 3.2, 4.1, 5.1, 5.2, 5.3, 5.4, 5.5, 5.6_

  - [x] 5.2 Run the selftest
    - Run `sh test/conformance.sh --selftest` and confirm exit `0` after its intentional `FAIL` on C-3
    - _Requirements: 1.3_

  - [x] 5.3 Run the busybox check
    - Where `busybox` is available, run `ONCE=1 FAIL_RATE=0 busybox sh agent/agent.sh` against a running `wfm` and confirm the C-7 outcome (all deployments `installed`, `adoptedManifestVersion` `1`, exit `0`)
    - If `busybox` is absent, record that the check was skipped
    - _Requirements: 5.1_

## Notes

- Only `wfm/wfm.py` and `agent/agent.sh` are created; do not modify `SPEC.md`, `test/**`, `desired-state/**` or `tools/**`
- The design has no Correctness Properties section, so there are no property-based test tasks; the conformance script is the test suite
- Each task references the acceptance criteria in `requirements.md` by requirement and criterion number

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["1.3"] },
    { "id": 3, "tasks": ["2"] },
    { "id": 4, "tasks": ["3.1"] },
    { "id": 5, "tasks": ["3.2"] },
    { "id": 6, "tasks": ["3.3"] },
    { "id": 7, "tasks": ["4"] },
    { "id": 8, "tasks": ["5.1"] },
    { "id": 9, "tasks": ["5.2"] },
    { "id": 10, "tasks": ["5.3"] }
  ]
}
```
