# margo-lite Workspace Rules

This repository is a teaching benchmark comparing how different Kiro configurations implement `margo-lite` from one shared contract (`SPEC.md`) checked by one shared black-box test (`test/conformance.sh`).

## Allowed output files

Build and edit ONLY these two files:

- `wfm/wfm.py`
- `agent/agent.sh`

Do not create additional source files, helper scripts, or documentation files.

## Protected paths (do not modify)

Never edit, overwrite, rename, or delete:

- `SPEC.md`
- `test/**` (including `test/conformance.sh`)
- `desired-state/**`
- `tools/**`

Also do not edit `README.md`, `TASK.md`, `BOT-CHARTER.md`, `AGENTS.md`, or `.gitignore` during a build run.

## Implementation constraints

### `wfm/wfm.py`

- Python 3.9+ standard library only; no third-party packages.
- Load static desired state from a directory at start-up (`manifest.json` and `deployments/<name>.yaml`).
- Extract only `metadata.name` and `spec.components[].name` with a line-based reader (no YAML library). Serve YAML files as exact opaque bytes.
- Implement every route, header, precedence rule, status code, and validation rule in `SPEC.md` §3:
  - `GET /api/v1/deployments`: `Content-Type: application/vnd.margo.manifest.v1+json`, byte-stable JSON (sorted keys, consistent formatting), quoted `ETag: "sha256:<hex>"` of exact 200 body bytes, `If-None-Match` -> `304` with empty body.
  - `GET /api/v1/deployments/{deploymentId}/{digest}`: `Content-Type: application/yaml`, `ETag: "<digest>"`, `404` on unknown id or digest mismatch.
  - `POST /api/v1/deployments/{deploymentId}/status`: states `pending | installing | installed | removing | removed | failed`; overall state precedence `failed > removing > installing > pending > removed > installed`; `failed` requires non-empty `error: {code, source, message}` (`status.error.source` = `metadata.name`, component `error.source` = component name); exact component set; `201` first accepted report, `200` subsequent accepted reports, `400` malformed JSON or missing required field, `404` unknown id or body/path mismatch, `422` semantic error.
  - `GET /status`: `200` with `{"<deploymentId>": {"reports": <int>, "last": <last accepted body>, "at": "<UTC ISO-8601>"}}`.

### `agent/agent.sh`

- POSIX `sh` + `curl` + `jq` only; no other runtime. Must run under `busybox sh` as well as system `sh`.
- Honour `WFM_URL`, `DEVICE_ID`, `POLL_SECONDS`, `FAIL_RATE`, `SEED`, `ONCE`, and `STATE_DIR` with the defaults in `SPEC.md` §4.
- Send `If-None-Match` with stored ETag; on `304` log `no-change` and sleep. On transport error or 5xx, log the error and sleep without exiting.
- Verify sha256 of fetched YAML (`DIGEST_MISMATCH` -> report `failed`), report `installing` then `installed` or `failed` (`SIMULATED_FAILURE`) according to `FAIL_RATE` and optional `SEED`, handle removed deployments (`removing` then `removed`), and persist ETag and digests only after all reports for that manifest return `200`/`201`.
- Log one line per action to stdout: `<UTC> <deviceId> <action> <deploymentId> <detail>`.

## Definition of done

- `sh test/conformance.sh` prints 12 PASS lines and `RESULT: 12/12` and exits `0`.
- `sh test/conformance.sh --selftest` exits `0`.
- `busybox sh agent/agent.sh` passes C-7 where `busybox` is installed.
- Do not merge branches or push to remotes; merging is a human decision.
