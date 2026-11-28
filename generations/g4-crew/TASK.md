# Task: Build margo-lite from SPEC.md

Read `SPEC.md` completely before writing code. Implement `margo-lite` so that it passes the shared black-box conformance suite in `test/conformance.sh`.

## Files you may create or edit

Create and edit ONLY these two files:

- `wfm/wfm.py`
- `agent/agent.sh`

Do not create any other source, helper, config, or documentation files.

## Files you must not touch

Never modify, overwrite, rename, or delete:

- `SPEC.md`
- `test/**` (including `test/conformance.sh`)
- `desired-state/**`
- `tools/**`
- `README.md`, `TASK.md`, `BOT-CHARTER.md`, `AGENTS.md`, `.gitignore`

## Constraints

### `wfm/wfm.py`

- Python 3.9+ standard library only. No third-party packages.
- Read the static desired state from the configured desired-state directory at start-up (`manifest.json` and `deployments/<name>.yaml`).
- Extract only `metadata.name` and `spec.components[].name` from each deployment YAML using line-based parsing (no YAML library). Serve each deployment YAML as exact opaque bytes.
- Serve byte-stable JSON (sorted keys, no whitespace variation) on `GET /api/v1/deployments` with `Content-Type: application/vnd.margo.manifest.v1+json` and quoted `ETag: "sha256:<hex>"` matching the exact 200 body bytes.
- Return `304` with an empty body when `If-None-Match` matches the current ETag.
- Serve `GET /api/v1/deployments/{deploymentId}/{digest}` with `Content-Type: application/yaml`, `ETag: "<digest>"`, and raw YAML bytes; return `404` on unknown id or digest mismatch.
- Serve `POST /api/v1/deployments/{deploymentId}/status`:
  - Allowed states: `pending`, `installing`, `installed`, `removing`, `removed`, `failed`.
  - Overall `status.state` must match the highest-precedence component state under `failed > removing > installing > pending > removed > installed`.
  - Any `failed` status or component must include `error: {code, source, message}` with non-empty strings (`status.error.source` = deployment `metadata.name`; component `error.source` = component name).
  - `components` must contain exact one-to-one entries for the deployment's components.
  - Return `201` on first accepted report for a deployment, `200` on subsequent accepted reports, `400` on invalid JSON or missing required fields, `404` on unknown path `deploymentId` or body/path `deploymentId` mismatch, `422` on semantic errors.
- Serve `GET /status` returning `200` and `{"<deploymentId>": {"reports": <int>, "last": <last accepted body>, "at": "<UTC ISO-8601>"}}`.
- Inspect `test/conformance.sh` (read-only) to ensure CLI flags, environment variables, and startup behaviour of `wfm/wfm.py` match how the conformance script launches it.

### `agent/agent.sh`

- POSIX `sh` + `curl` + `jq` only. No other runtime (no `python3`, no `bash`-only syntax). Must also run under `busybox sh`.
- Support environment variables: `WFM_URL` (default `http://127.0.0.1:8080`), `DEVICE_ID` (default `edge-lite-01`), `POLL_SECONDS` (default `5`), `FAIL_RATE` (0-100, default `20`), `SEED` (optional, reproducible draw), `ONCE=1` (one cycle and exit 0), `STATE_DIR` (default `./.agent-state`).
- Send `If-None-Match` with the last persisted ETag; on `304`, log `no-change` and sleep. On transport error or 5xx, log the error and sleep (never exit).
- Fetch YAML for deployments whose digest is not yet held, verify sha256 equals `digest` (on mismatch, report `failed` with code `DIGEST_MISMATCH`), and store it.
- Report `installing` for all components, then draw once per deployment: with `FAIL_RATE`% probability report `failed` (code `SIMULATED_FAILURE` on one component, respecting precedence), otherwise report `installed` for all components.
- Set `adoptedManifestVersion` to the `manifestVersion` of the manifest being processed.
- Handle removals (deployments previously held and absent in the current manifest) by reporting `removing` then `removed` with the current `manifestVersion`.
- Persist the ETag and digests in `STATE_DIR` only after every report for that manifest returns `200` or `201`.
- Log one line per action to stdout: `<UTC> <deviceId> <action> <deploymentId> <detail>`.

## Acceptance criteria

All 12 conformance checks in `SPEC.md` §5 and `test/conformance.sh` must pass:

- **C-1**: `GET /api/v1/deployments` returns 200, `Content-Type: application/vnd.margo.manifest.v1+json`, and a quoted `sha256:` ETag.
- **C-2**: The ETag equals the sha256 of the returned body bytes; two GETs return identical bytes.
- **C-3**: `If-None-Match: <etag>` returns 304 with an empty body.
- **C-4**: Every listed `url` returns YAML whose sha256 equals its `digest`; a wrong digest returns 404.
- **C-5**: A valid `installed` report returns 201; the same report again returns 200.
- **C-6**: Malformed JSON -> 400; unknown id -> 404; state `done` -> 422; wrong precedence -> 422; missing component -> 422; `failed` without error -> 422.
- **C-7**: `ONCE=1 FAIL_RATE=0` agent run: every deployment ends `installed` in `/status`, `adoptedManifestVersion` = 1.
- **C-8**: `ONCE=1 FAIL_RATE=100` agent run: every deployment ends `failed` with a complete error object.
- **C-9**: A second agent cycle with unchanged state sends no status report (counts in `/status` unchanged) and logs `no-change`.
- **C-10**: Restart `wfm` on a state with `manifestVersion: 2` that drops one deployment: the agent reports `removing` then `removed` for it with `adoptedManifestVersion` 2.
- **C-11**: Same `SEED` and `FAIL_RATE=50` twice from a clean `STATE_DIR`: identical sequence of final states.
- **C-12**: The agent survives a stopped `wfm`: it logs the error, keeps running, and reports once `wfm` is back.

Additional checks from `SPEC.md` §6:

- `sh test/conformance.sh --selftest` exits `0` after observing its deliberate FAIL on C-3.
- If `busybox` is installed on the machine, `busybox sh agent/agent.sh` passes C-7.

## Completion and reporting

1. Run `sh test/conformance.sh` and report the exact `RESULT:` line from its output. Done requires `RESULT: 12/12` and exit code `0`.
2. Run `sh test/conformance.sh --selftest` and confirm exit code `0`.
3. Verify that only `wfm/wfm.py` and `agent/agent.sh` were created or modified and that `SPEC.md`, `test/**`, and `desired-state/**` are untouched.
