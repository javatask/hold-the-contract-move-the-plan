# margo-lite team manifest

## Unit U1: `wfm/wfm.py`
- Runtime: Python 3.9+ standard library only. HTTP server (http.server / ThreadingHTTPServer).
- SPEC.md sections: §2 (desired state on disk), §3.1, §3.2, §3.3, §3.4.
- Conformance checks: C-1, C-2, C-3, C-4, C-5, C-6 directly. C-7..C-12 depend on it (status accept rules, removal reports for dropped deployments, /status, restart on a new state dir).

## Unit U2: `agent/agent.sh`
- Runtime: POSIX `sh` + `curl` + `jq` only. Must also run under `busybox sh`.
- SPEC.md sections: §4 (agent behaviour), and the client side of §3.1-§3.3.
- Conformance checks: C-7, C-8, C-9, C-10, C-11, C-12.

## Shared interface (as exercised by test/conformance.sh)
- wfm start: `python3 wfm/wfm.py [args]`. The test tries in order: `--port P --state-dir D`, `--port P --desired-state D`, `--port P --dir D`, `--port P --state D`, `--port P D`, `--port P`, `--state-dir D`, `D P`, no args. Env set: PORT, WFM_PORT, STATE_DIR, DESIRED_STATE, DESIRED_STATE_DIR, WFM_STATE_DIR, WFM_DIR, WFM_URL. wfm must serve on 127.0.0.1:P and read manifest.json + deployments/ from D (default `desired-state`). Support `--port` and `--state-dir` as primary flags. Start within 3 s. State is in memory; restart resets /status.
- Routes:
  - `GET /api/v1/deployments`: 200, `Content-Type: application/vnd.margo.manifest.v1+json`, body `{"manifestVersion":N,"deployments":[{"deploymentId","digest":"sha256:<hex>","url":"/api/v1/deployments/<id>/sha256:<hex>"}]}` (sorted keys, compact, byte-stable). `ETag: "sha256:<hex of body>"`. `If-None-Match` equal to the ETag: 304, empty body.
  - `GET /api/v1/deployments/{id}/{digest}`: 200 YAML bytes, `application/yaml`, `ETag: "<digest>"`. 404 on unknown id or digest mismatch.
  - `POST /api/v1/deployments/{id}/status`: 201 first accepted report, 200 later; 400 non-JSON or missing required field; 404 unknown path id (except removal reports) or body id differing from path; 422 for bad state, wrong precedence, wrong component set, failed without complete `error{code,source,message}`.
  - `GET /status`: 200 JSON `{id: {"reports":int,"last":body,"at":UTC ISO-8601}}`.
- States: pending|installing|installed|removing|removed|failed. Precedence: failed > removing > installing > pending > removed > installed. Overall state = most severe component state.
- Error source: deployment-level `status.error.source` = YAML `metadata.name`; component-level `error.source` = component name.
- Removal report: path id not in current manifest, body id == path id, status.state in {removing, removed}: accepted with a non-empty list of distinct component names. Precedence and failed-error rules still apply.
- Agent env: WFM_URL (default http://127.0.0.1:8080), DEVICE_ID (edge-lite-01), POLL_SECONDS (5), FAIL_RATE (0-100, 20), SEED (optional, reproducible draw; same SEED+FAIL_RATE gives the same final states), ONCE=1 (one cycle then exit 0), STATE_DIR (./.agent-state). No CLI flags.
- Agent log line: `<UTC> <deviceId> <action> <deploymentId> <detail>`; `no-change` logged on 304. Never exit on transport error or 5xx. Save ETag and digests only after all reports got 200/201. Removal: report `removing` then `removed` with adoptedManifestVersion = the new manifestVersion. The agent must remember the component names of held deployments (for removal reports).
- Agent invocation in test: `sh agent/agent.sh` from repo root.

## Oracle integrity digests
256336ee6bae6edb51f1f7e215851fceec1a1196363be631600b65c5f9c8f3b6  SPEC.md
b0259750117a350b2570d0c2dc4e8d564713029149f09bfec547a10a17bc59be  test/conformance.sh
