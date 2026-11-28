# Implementation Plan: margo-lite

## Overview

Build the two deliverables, `wfm/wfm.py` (Python 3.9+ stdlib) and `agent/agent.sh` (POSIX sh, curl, jq), in that order, so the agent can be tested against a working server. The design has no Correctness Properties section, so there are no property test tasks. Verification is the black-box `test/conformance.sh`. Do not modify `SPEC.md`, `test/**`, `desired-state/**`, or `tools/**`. Create no files other than the two deliverables.

## Tasks

- [x] 1. Implement the fleet manager `wfm/wfm.py`
  - [x] 1.1 Create `wfm/wfm.py` with configuration parsing and desired-state loading
    - Hand-written `sys.argv` parsing: `--port`, `--host`, `--state-dir` and the alternate flag and env names from the design; ignore unknown arguments; `STATE_DIR` is the last fallback; default dir is `<script dir>/../desired-state`
    - `load_desired_state`: read `manifest.json` and only the deployments it lists, as raw bytes; compute `sha256:<hex>` digests
    - `parse_yaml_names`: line-based extraction of `metadata.name` and `spec.components[].name` (strip comments and quotes)
    - Prebuild the manifest body with `json.dumps(sort_keys=True, separators=(",", ":"), ensure_ascii=False)` and the quoted `"sha256:<hex>"` ETag
    - Exit 1 with a stderr message on a missing directory, manifest, or YAML file
    - Read `test/conformance.sh` first to confirm the invocation flags and env vars
    - _Requirements: 1.1, 1.2, 2.1_

  - [x] 1.2 Add the HTTP server and the GET routes
    - `ThreadingHTTPServer` with HTTP/1.1 and an explicit `Content-Length` on every response
    - `GET /api/v1/deployments`: 200 with `application/vnd.margo.manifest.v1+json` and `ETag`; 304 with empty body when `If-None-Match` matches (tolerate comma lists and `W/`)
    - `GET /api/v1/deployments/{id}/{digest}`: 200 with `application/yaml`, `ETag: "<digest>"` and exact bytes; 404 for an unknown id or a digest mismatch
    - JSON 404 for other paths; swallow broken pipes; return 500 on unexpected handler errors without stopping the server
    - _Requirements: 1.1, 1.2, 1.3, 2.1_

  - [x] 1.3 Add status report validation, `POST` handling, and `GET /status`
    - `validate_report` in the order: unknown path id 404, malformed JSON or missing field 400 (bound the body to 1 MiB), body id differs from path 404, semantic checks 422
    - Semantic checks: valid states, exact component set, overall state equals the most severe component state (`failed > removing > installing > pending > removed > installed`), complete `error` object on every `failed` state, `error.source` rules
    - `ReportStore` under a `threading.Lock`: return 201 on the first accepted report per deployment, 200 afterwards; record `reports`, `last`, `at` (UTC ISO-8601)
    - `GET /status` returns the store as sorted-key JSON (`{}` when empty)
    - _Requirements: 3.1, 3.2, 4.1_

  - [x] 1.4 Wire up `main()` and smoke-test the server
    - Bind, handle bind failure with exit 1, serve until terminated
    - Start `wfm` on a spare port against `desired-state/` and use `curl` to check C-1 to C-6 behaviour and `GET /status`
    - _Requirements: 1.1, 1.2, 1.3, 2.1, 3.1, 3.2, 4.1_

- [x] 2. Checkpoint - Ensure `wfm` works
  - Ensure the smoke checks pass, ask the user if questions arise.

- [x] 3. Implement the device agent `agent/agent.sh`
  - [x] 3.1 Create `agent/agent.sh` with environment, helpers, and the deterministic draw
    - Defaults for `WFM_URL`, `DEVICE_ID`, `POLL_SECONDS`, `FAIL_RATE`, `SEED`, `ONCE`, `STATE_DIR`
    - Prerequisite check (`curl`, `jq`, a sha256 tool) with exit 2; `trap` for cleanup and for `INT` and `TERM`
    - `log` writing `<UTC> <deviceId> <action> <deploymentId> <detail>` to stdout
    - `sha256_of` (`sha256sum`, falling back to `shasum -a 256`); `awk`-based YAML name and component extraction
    - `draw`: with `SEED`, Park-Miller `S=$(( (S * 48271) % 2147483647 ))` and `S % 100`, with `cksum` for a non-numeric seed; without `SEED`, an `awk` `srand` mix
    - POSIX only: no `[[ ]]`, arrays, `local`, `function`, `$RANDOM`, or `pipefail`
    - _Requirements: 5.1, 5.5_

  - [x] 3.2 Implement polling, fetch with digest check, and reporting
    - `post_report` builds JSON with `jq -n`, POSTs with `curl --connect-timeout 2 --max-time 10 -sS`, and returns the HTTP code
    - Poll with `If-None-Match` from the saved ETag; on 304 log `no-change` and send no reports; on transport error or a non-200 response log the error and return
    - For each added deployment: fetch, verify SHA-256 (on mismatch report `failed` with `DIGEST_MISMATCH`), report `installing` for all components, draw, then report the final state (`installed`, or `failed` with `SIMULATED_FAILURE` on one component with the others consistent with precedence)
    - Set `adoptedManifestVersion` from the manifest; use `while read` over temp files, not pipes, so variables persist
    - _Requirements: 5.1, 5.2, 5.3, 5.5_

  - [x] 3.3 Implement removal reporting and state commit
    - Detect held deployments that are absent from the new manifest; report `removing` then `removed` using the stored YAML components and the new `adoptedManifestVersion`
    - Commit `yaml/`, `held`, `manifest_version`, then `etag` (last) via temp file and `mv`, only if every report in the cycle returned 200 or 201
    - _Requirements: 5.1, 5.3, 5.4_

  - [x] 3.4 Implement the main loop and resilience
    - `while :` loop: run a cycle, exit 0 under `ONCE=1`, otherwise `sleep "$POLL_SECONDS"`
    - Never exit on transport errors or 5xx; the first error log line appears within 3 seconds when `wfm` is down
    - Check the script with `sh -n` and under `busybox sh -n` if available; grep for forbidden constructs and interpreters
    - _Requirements: 5.1, 5.6_

- [x] 4. Final checkpoint - Run conformance
  - Run `sh test/conformance.sh`; it must print 12 `PASS` lines and `RESULT: 12/12` and exit 0
  - Run `sh test/conformance.sh --selftest`; it must exit 0
  - If `busybox` is available, run the agent under `busybox sh agent/agent.sh` with `ONCE=1 FAIL_RATE=0` against a running `wfm` and confirm C-7 passes
  - Fix any failure in `wfm/wfm.py` or `agent/agent.sh` only, ask the user if questions arise.
  - _Requirements: 1.1, 1.2, 1.3, 2.1, 3.1, 3.2, 4.1, 5.1, 5.2, 5.3, 5.4, 5.5, 5.6_

## Notes

- There are no optional tasks; the design omits property-based testing, and the only specified test is the conformance script.
- Tasks 1.1 to 1.4 all edit `wfm/wfm.py`, and tasks 3.1 to 3.4 all edit `agent/agent.sh`, so they run in separate waves.
- Requirement numbers use `<requirement>.<acceptance criterion>`; for example 5.4 is Requirement 5, criterion 4 (C-10).

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["1.3"] },
    { "id": 3, "tasks": ["1.4"] },
    { "id": 4, "tasks": ["2"] },
    { "id": 5, "tasks": ["3.1"] },
    { "id": 6, "tasks": ["3.2"] },
    { "id": 7, "tasks": ["3.3"] },
    { "id": 8, "tasks": ["3.4"] },
    { "id": 9, "tasks": ["4"] }
  ]
}
```
