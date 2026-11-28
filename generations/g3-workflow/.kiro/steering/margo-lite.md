---
inclusion: always
---

# margo-lite project constraints

- **Contract**: `SPEC.md` is the sole authoritative specification.
- **Immutable oracle and inputs**: Never modify `SPEC.md`, `test/**`, or `desired-state/**`.
- **Deliverables**: Build only `wfm/wfm.py` and `agent/agent.sh`. Do not introduce extra runtime packages, helper services, or unrelated source files.
- **WFM server (`wfm/wfm.py`)**:
  - Python 3.9+ standard library only; no third-party packages.
  - Reads static desired state from disk at startup; extracts only `metadata.name` and `spec.components[].name` from deployment YAMLs while serving exact YAML bytes.
  - Serves deterministic manifest JSON with quoted `sha256:` ETags, 304 on matching `If-None-Match`, content-addressed deployment YAML downloads, strict status validation (201/200/400/404/422 and severity precedence `failed > removing > installing > pending > removed > installed`), and `GET /status`.
- **Device agent (`agent/agent.sh`)**:
  - POSIX `sh` + `curl` + `jq` only; must also run under `busybox sh`.
  - Writes state only under `STATE_DIR`; persists ETag and digests only after all status reports for a manifest succeed with 200/201.
  - Handles `ONCE=1`, `FAIL_RATE`, reproducible `SEED`, deployment removal (`removing` -> `removed` with no stale state residue), and server outages without exiting or busy-looping.
  - Logs one line per action to stdout: `<UTC> <deviceId> <action> <deploymentId> <detail>`.
- **Done criteria**: `sh test/conformance.sh` prints `RESULT: 12/12` and exits 0, `sh test/conformance.sh --selftest` exits 0, and `busybox sh agent/agent.sh` passes C-7 where `busybox` is available.
