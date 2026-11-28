# margo-lite: the contract

A deliberately small device-to-fleet-manager loop in the shape of the Margo Workload Fleet
Management (WFM) API. It exists so that several builds of the same thing, each produced with a
different generation of an AI coding tool, can be checked by **one shared test**.

**It is a teaching toy, not a Margo implementation.** It installs nothing, verifies no
signatures, has no onboarding, no identity, no TLS and no bundle. Read the upstream specification
for the real thing.

- Upstream: <https://github.com/margo/specification>, branch `pre-draft`, pinned commit
  `cd8039c8b3d3cc5089d28387775cafc3d94913c7` (committed 2026-11-18; tip of `pre-draft` on 2026-11-28).
- Files this contract simplifies: `system-design/specification/margo-management-interface/workload-management-api-1.0.0-rc.3.yaml`
  and `.../deployment-status.md` at that commit.

## 1. Parts

| Part | What it is | Constraint |
|---|---|---|
| `wfm` | HTTP server holding a **static** desired state read from a directory at start-up | Python 3.9+ standard library only. No third-party packages |
| `agent` | Device-side loop: poll, fetch, pretend to apply, report | POSIX `sh` + `curl` + `jq`. No other runtime. Must also run under `busybox sh` |
| `test/conformance.sh` | Black-box test that starts both and checks the rules in §5 | POSIX `sh` + `curl` + `jq` |

## 2. Desired state on disk (input to `wfm`)

```
desired-state/
  manifest.json                 # {"manifestVersion": <int>, "deployments": [{"deploymentId": "<uuid>", "file": "<name>.yaml"}]}
  deployments/<name>.yaml       # one ApplicationDeployment per file, read as opaque bytes
```

Each YAML must contain `metadata.name` and a `spec.components[].name` list. `wfm` extracts only
those names (a line-based read is enough; no YAML library). The repository ships one example
state: `manifestVersion: 1`, two deployments, one with two components and one with one component.

## 3. HTTP API (subset of rc.3, same routes)

Base URL from `WFM_URL` (default `http://127.0.0.1:8080`). JSON bodies are UTF-8.

### 3.1 `GET /api/v1/deployments`: the state manifest

- 200 body (`Content-Type: application/vnd.margo.manifest.v1+json`):
  ```json
  {"manifestVersion": 1,
   "deployments": [{"deploymentId": "<uuid>", "digest": "sha256:<hex>", "url": "/api/v1/deployments/<uuid>/sha256:<hex>"}]}
  ```
  `digest` is the sha256 of that deployment's YAML bytes.
- `ETag` header: `"sha256:<hex of the exact 200 body bytes>"` (quoted). The body must be byte-stable
  across requests (sorted keys, no whitespace variation).
- `If-None-Match` equal to the current ETag returns **304** with no body.
- Simplification: no `bundle` object (rc.3 requires it). No `Accept` negotiation; any `Accept` is served.

### 3.2 `GET /api/v1/deployments/{deploymentId}/{digest}`

- 200 with the YAML bytes, `Content-Type: application/yaml`, `ETag: "<digest>"`.
- 404 if the id is unknown **or** the digest does not match (the resource is content-addressed).

### 3.3 `POST /api/v1/deployments/{deploymentId}/status`

Request body (required fields only, as rc.3):

```json
{"deploymentId": "<uuid>", "adoptedManifestVersion": 1,
 "status": {"state": "installed"},
 "components": [{"name": "<component>", "state": "installed"}]}
```

- `state` values, overall and per component: `pending | installing | installed | removing | removed | failed`.
- A `failed` state carries `error: {code, source, message}`, all three non-empty strings. `status.error.source`
  is the deployment's `metadata.name`; a component's `error.source` is that component's name.
- Overall `status.state` must be the most severe component state, precedence
  `failed > removing > installing > pending > removed > installed`.
- `components` must hold exactly one entry per component in that deployment's YAML.
- Removal reports for a dropped deployment: when the path `deploymentId` is not in the current
  manifest, `wfm` still accepts the report if the body `deploymentId` equals the path and
  `status.state` is `removing` or `removed`. An agent sends these after the manifest drops a
  deployment it held (C-10). `wfm` no longer holds that deployment's YAML, so `components` must be
  a non-empty list of distinct names instead of the YAML's set; the precedence and `failed` error
  rules above still apply.
- Responses: **201** on the first accepted report for that deployment, **200** on later ones;
  **400** for a body that is not JSON or misses a required field; **404** for an unknown
  `deploymentId` (path), except a removal report as above, or a body `deploymentId` that differs
  from the path; **422** for a semantic error (bad state value, wrong precedence, wrong component
  set, missing error on `failed`).

### 3.4 `GET /status` (not Margo; demo observability only)

200, JSON: `{"<deploymentId>": {"reports": <int>, "last": <last accepted body>, "at": "<UTC ISO-8601>"}}`.

## 4. Agent behaviour

Environment: `WFM_URL`, `DEVICE_ID` (default `edge-lite-01`), `POLL_SECONDS` (default 5),
`FAIL_RATE` (0–100, default 20), `SEED` (optional; makes the random draw reproducible),
`ONCE=1` (run one cycle and exit 0), `STATE_DIR` (default `./.agent-state`).

One cycle:

1. `GET /api/v1/deployments` with `If-None-Match` set to the last ETag held in `STATE_DIR`.
   On 304: log `no-change` and sleep. On transport error or 5xx: log and sleep (never exit).
2. For each deployment whose digest the agent does not already hold: fetch the YAML from `url`,
   check its sha256 equals `digest` (mismatch: report `failed`, code `DIGEST_MISMATCH`), store it.
3. Report `installing` for every component, then draw once per deployment: with probability
   `FAIL_RATE`% report `failed` (code `SIMULATED_FAILURE`, on one component, the rest `installed`
   or `installing` as precedence demands), otherwise report `installed` for all.
4. `adoptedManifestVersion` is the `manifestVersion` the deployment was taken from.
5. Save the ETag and digests only after every report for that manifest got 200/201.
6. Log one line per action to stdout: `<UTC> <deviceId> <action> <deploymentId> <detail>`.

Removal (a deployment present before and absent now) reports `removing` then `removed`. The
shipped static state never removes anything; the conformance test swaps state directories to cover it.

## 5. Conformance checks (`test/conformance.sh`)

Each check prints `PASS C-n` or `FAIL C-n <reason>`; the script exits 0 only if all pass and
exits 2 if a prerequisite (`python3`, `curl`, `jq`, a free port) is missing. It must prove it can
fail: `test/conformance.sh --selftest` runs check C-3 against a deliberately wrong ETag and must
see a FAIL.

| ID | Check |
|---|---|
| C-1 | `GET /api/v1/deployments` returns 200, the content type in §3.1 and a quoted `sha256:` ETag |
| C-2 | The ETag equals the sha256 of the returned body bytes; two GETs return identical bytes |
| C-3 | `If-None-Match: <etag>` returns 304 with an empty body |
| C-4 | Every listed `url` returns YAML whose sha256 equals its `digest`; a wrong digest returns 404 |
| C-5 | A valid `installed` report returns 201, the same report again returns 200 |
| C-6 | Malformed JSON → 400; unknown id → 404; state `done` → 422; wrong precedence → 422; missing component → 422; `failed` without error → 422 |
| C-7 | `ONCE=1 FAIL_RATE=0` agent run: every deployment ends `installed` in `/status`, `adoptedManifestVersion` = 1 |
| C-8 | `ONCE=1 FAIL_RATE=100` agent run: every deployment ends `failed` with a complete error object |
| C-9 | A second agent cycle with unchanged state sends no status report (counts in `/status` unchanged) and logs `no-change` |
| C-10 | Restart `wfm` on a state with `manifestVersion: 2` that drops one deployment: the agent reports `removing` then `removed` for it with `adoptedManifestVersion` 2 |
| C-11 | Same `SEED` and `FAIL_RATE=50` twice from a clean `STATE_DIR`: identical sequence of final states |
| C-12 | The agent survives a stopped `wfm`: it logs the error, keeps running, and reports once `wfm` is back |

## 6. Done means

`sh test/conformance.sh` prints 12 PASS lines and exits 0, `--selftest` exits 0 having seen its
FAIL, and `busybox sh agent/agent.sh` passes C-7 where busybox is available. Nothing else is done.
