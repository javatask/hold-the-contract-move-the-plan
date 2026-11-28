# margo-lite manifest

## Shared interface
- Routes (base `WFM_URL`, default http://127.0.0.1:8080):
  - `GET /api/v1/deployments` -> 200, `Content-Type: application/vnd.margo.manifest.v1+json`, body `{"manifestVersion":N,"deployments":[{"deploymentId","digest":"sha256:<hex>","url":"/api/v1/deployments/<id>/sha256:<hex>"}]}`, sorted keys, byte-stable; `ETag: "sha256:<hex of body>"`; `If-None-Match` equal -> 304, empty body. (C-1..C-3)
  - `GET /api/v1/deployments/{id}/{digest}` -> 200 YAML bytes (`application/yaml`, `ETag: "<digest>"`); 404 for unknown id or wrong digest. (C-4)
  - `POST /api/v1/deployments/{id}/status` -> 201 first accepted report, 200 later; 400 non-JSON/missing field; 404 unknown path id (except removal report with body id == path and state removing|removed, components non-empty distinct names) or body id != path; 422 bad state, wrong precedence (failed>removing>installing>pending>removed>installed), wrong component set, `failed` without error {code,source,message} non-empty strings (status.error.source = metadata.name; component error.source = component name). (C-5, C-6, C-10)
  - `GET /status` -> `{"<id>":{"reports":int,"last":<body>,"at":"<UTC ISO>"}}`.
- Request body: `{"deploymentId","adoptedManifestVersion":int,"status":{"state"[, "error"]},"components":[{"name","state"[, "error"]}]}`.
- wfm start flags tried by test (support at least `--port N --state-dir DIR`; also accept `--desired-state`, `--dir`, `--state`, positional DIR, env PORT/WFM_PORT/STATE_DIR/DESIRED_STATE etc.). Binds 127.0.0.1.
- Agent env: `WFM_URL`, `DEVICE_ID` (edge-lite-01), `POLL_SECONDS` (5), `FAIL_RATE` (20), `SEED`, `ONCE=1`, `STATE_DIR` (./.agent-state). No CLI flags. Log line: `<UTC> <deviceId> <action> <deploymentId> <detail>`; `no-change` logged on 304.

## Unit U1: wfm/wfm.py
- SPEC sections: 2, 3.1-3.4, 1 (constraint). Checks: C-1, C-2, C-3, C-4, C-5, C-6 (server side), C-10 (removal reports), plus server side of C-7..C-9, C-11, C-12.
- Runtime: Python 3.9+ standard library only, HTTP server.

## Unit U2: agent/agent.sh
- SPEC sections: 4, 1 (constraint), 3.3 (request shape). Checks: C-7, C-8, C-9, C-10, C-11, C-12.
- Runtime: POSIX sh + curl + jq only; must run under `busybox sh`. Seeded draws must be deterministic (same SEED+FAIL_RATE => same states); C-10 needs agent to report removing then removed (adoptedManifestVersion 2) for dropped deployments; must never exit on wfm outage unless ONCE=1 (ONCE=1 exits 0).

## Oracle integrity digests
256336ee6bae6edb51f1f7e215851fceec1a1196363be631600b65c5f9c8f3b6  SPEC.md
b0259750117a350b2570d0c2dc4e8d564713029149f09bfec547a10a17bc59be  test/conformance.sh
