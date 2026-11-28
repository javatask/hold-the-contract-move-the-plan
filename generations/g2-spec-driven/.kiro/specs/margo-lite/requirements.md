# Requirements: margo-lite

## Introduction

This specification defines the requirements for `margo-lite`, derived from `SPEC.md` (which remains the authoritative contract). The implementation consists of two deliverables:

1. `wfm/wfm.py` — HTTP server in Python 3.9+ standard library only (no third-party packages), serving static desired state loaded at startup from `desired-state/manifest.json` and `desired-state/deployments/<name>.yaml` using line-based extraction of `metadata.name` and `spec.components[].name`.
2. `agent/agent.sh` — Device-side polling and reporting script in POSIX `sh` + `curl` + `jq` only, also compatible with `busybox sh`.

`SPEC.md`, `test/**`, and `desired-state/**` are read-only human-authored inputs and must not be modified. Read `test/conformance.sh` before writing `design.md` to confirm the exact invocation arguments and environment variables used by the conformance harness. Done means `sh test/conformance.sh` prints 12 `PASS` lines and `RESULT: 12/12` and exits `0`, `sh test/conformance.sh --selftest` exits `0`, and `busybox sh agent/agent.sh` passes C-7 where `busybox` is available.

---

## Requirement 1: State Manifest Endpoint (`GET /api/v1/deployments`, SPEC §3.1)

Base URL is configured via `WFM_URL` (default `http://127.0.0.1:8080`). All JSON bodies are UTF-8. There is no `bundle` object and no `Accept` header negotiation (any `Accept` header is served).

### Acceptance Criteria

1. **[C-1]**
   WHEN a client sends `GET /api/v1/deployments` without a matching `If-None-Match` header
   THE SYSTEM SHALL respond with HTTP status `200`, `Content-Type: application/vnd.margo.manifest.v1+json`, a quoted `ETag` header of the form `"sha256:<hex>"`, and a UTF-8 JSON body of the form `{"manifestVersion": <int>, "deployments": [{"deploymentId": "<uuid>", "digest": "sha256:<hex>", "url": "/api/v1/deployments/<uuid>/sha256:<hex>"}]}` where each `digest` is the SHA-256 hex digest of that deployment's YAML bytes.

2. **[C-2]**
   WHEN a client sends two `GET /api/v1/deployments` requests against the same static desired state
   THE SYSTEM SHALL return byte-for-byte identical response bodies (sorted keys, stable whitespace) and set the `ETag` header to `"sha256:<hex>"` matching the SHA-256 digest of those exact `200` response body bytes.

3. **[C-3]**
   WHEN a client sends `GET /api/v1/deployments` with an `If-None-Match` header equal to the current quoted `ETag`
   THE SYSTEM SHALL respond with HTTP status `304` and an empty response body.

---

## Requirement 2: Content-Addressed Deployment Endpoint (`GET /api/v1/deployments/{deploymentId}/{digest}`, SPEC §3.2)

Deployment YAML files are read from disk as opaque bytes and addressed by both `deploymentId` and `digest`.

### Acceptance Criteria

1. **[C-4]**
   WHEN a client sends `GET /api/v1/deployments/{deploymentId}/{digest}` for a listed `deploymentId` and matching `digest`
   THE SYSTEM SHALL respond with HTTP status `200`, `Content-Type: application/yaml`, `ETag: "<digest>"`, and the exact YAML bytes whose SHA-256 equals `digest`; AND WHEN `deploymentId` is unknown or `digest` does not match that deployment's YAML bytes, THE SYSTEM SHALL respond with HTTP status `404`.

---

## Requirement 3: Deployment Status Reporting Endpoint (`POST /api/v1/deployments/{deploymentId}/status`, SPEC §3.3)

Request bodies carry required fields `deploymentId`, `adoptedManifestVersion`, `status` (`{"state": "<state>", "error"?: {...}}`), and `components` (`[{"name": "<component>", "state": "<state>", "error"?: {...}}]`). Valid states are `pending`, `installing`, `installed`, `removing`, `removed`, and `failed`. Overall `status.state` must equal the most severe component state according to the precedence `failed > removing > installing > pending > removed > installed`. Any `failed` state (overall or component) requires `error: {"code": "<str>", "source": "<str>", "message": "<str>"}` with three non-empty strings, where `status.error.source` is the deployment's `metadata.name` and a component's `error.source` is that component's name. `components` must hold exactly one entry per component declared in that deployment's YAML.

### Acceptance Criteria

1. **[C-5]**
   WHEN a client sends a valid `POST /api/v1/deployments/{deploymentId}/status` report (such as an `installed` report) for a known deployment
   THE SYSTEM SHALL respond with HTTP status `201` on the first accepted report for that deployment and HTTP status `200` on every subsequent accepted report for that deployment.

2. **[C-6]**
   WHEN a client sends an invalid `POST /api/v1/deployments/{deploymentId}/status` request
   THE SYSTEM SHALL respond with HTTP status `400` if the body is malformed JSON or misses a required field, HTTP status `404` if the path `deploymentId` is unknown or the body `deploymentId` differs from the path `deploymentId`, and HTTP status `422` if a semantic rule is violated (including an unknown state such as `done`, wrong overall state precedence relative to component states, a missing or mismatched component set, or a `failed` state without a complete `error` object).

---

## Requirement 4: Observability Status Endpoint (`GET /status`, SPEC §3.4)

This endpoint is for demo observability and conformance verification (used by C-7, C-8, and C-9).

### Acceptance Criteria

1. WHEN a client sends `GET /status`
   THE SYSTEM SHALL respond with HTTP status `200` and a UTF-8 JSON object mapping each reported `<deploymentId>` to `{"reports": <int>, "last": <last accepted body>, "at": "<UTC ISO-8601>"}`.

---

## Requirement 5: Device Agent Behaviour (`agent/agent.sh`, SPEC §4)

Environment variables: `WFM_URL` (default `http://127.0.0.1:8080`), `DEVICE_ID` (default `edge-lite-01`), `POLL_SECONDS` (default `5`), `FAIL_RATE` (`0`–`100`, default `20`), `SEED` (optional, for reproducible random draws), `ONCE=1` (run one cycle and exit `0`), `STATE_DIR` (default `./.agent-state`).

In each cycle the agent polls `GET /api/v1/deployments` with `If-None-Match` set to the last saved ETag in `STATE_DIR`; fetches any deployment whose digest is not already held; checks that the fetched YAML SHA-256 equals `digest` (on mismatch, reports `failed` with code `DIGEST_MISMATCH`); stores the YAML; reports `installing` for every component before drawing the final outcome; sets `adoptedManifestVersion` to the `manifestVersion` of the manifest; persists ETag and digests only after every report for that manifest receives HTTP `200` or `201`; and writes one stdout log line per action in the format `<UTC> <deviceId> <action> <deploymentId> <detail>`.

### Acceptance Criteria

1. **[C-7]**
   WHEN `agent/agent.sh` runs with `ONCE=1` and `FAIL_RATE=0` against a running `wfm` (including under `busybox sh`)
   THE SYSTEM SHALL fetch each deployment, verify its SHA-256 digest, report `installing` and then `installed` for every component with `adoptedManifestVersion` equal to `1`, save ETag and digests to `STATE_DIR`, log each action to stdout, exit `0`, and leave every deployment in state `installed` with `adoptedManifestVersion` `1` in `GET /status`.

2. **[C-8]**
   WHEN `agent/agent.sh` runs with `ONCE=1` and `FAIL_RATE=100`
   THE SYSTEM SHALL report `installing` and then `failed` with code `SIMULATED_FAILURE` on one component (and the remaining components `installed` or `installing` consistent with precedence) so that every deployment ends in state `failed` in `GET /status` with complete `error` objects (`code`, `source`, `message`).

3. **[C-9]**
   WHEN `agent/agent.sh` runs a second cycle against unchanged desired state using the existing `STATE_DIR`
   THE SYSTEM SHALL send `If-None-Match` with the saved ETag, receive HTTP `304`, log `no-change`, and send no status reports so that report counts in `GET /status` remain unchanged.

4. **[C-10]**
   WHEN `wfm` is restarted on a desired state with `manifestVersion: 2` that drops one previously present deployment and `agent/agent.sh` runs with the same `STATE_DIR`
   THE SYSTEM SHALL detect the removed deployment and report `removing` followed by `removed` for it with `adoptedManifestVersion` equal to `2`.

5. **[C-11]**
   WHEN `agent/agent.sh` runs twice from a clean `STATE_DIR` with the same `SEED` and `FAIL_RATE=50`
   THE SYSTEM SHALL produce the identical sequence of final deployment states on both runs.

6. **[C-12]**
   WHEN `wfm` is stopped while `agent/agent.sh` is running without `ONCE=1`
   THE SYSTEM SHALL log the transport or 5xx error, keep running without exiting, continue polling every `POLL_SECONDS`, and fetch and report deployments once `wfm` becomes reachable again.
