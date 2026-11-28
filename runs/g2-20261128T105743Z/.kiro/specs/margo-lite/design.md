# Design: margo-lite

Derived from `requirements.md` (authoritative contract: `SPEC.md`).

## wfm/wfm.py
- `http.server.ThreadingHTTPServer`, stdlib only.
- CLI (matches `test/conformance.sh`, first attempted form): `--port N --state-dir DIR`. Also accepted: `--host`, `--desired-state|--dir|--state`, a positional dir, and env `WFM_PORT`/`PORT`/`STATE_DIR`/`DESIRED_STATE`. Defaults: host 127.0.0.1, port 8080 (or from `WFM_URL`), dir `desired-state`.
- Startup: read `manifest.json`, each YAML as raw bytes, sha256 digest, line-based extraction of `metadata.name` and `spec.components[].name`.
- Manifest body: `json.dumps(sort_keys=True, separators=(",",":"))` UTF-8, built once; ETag `"sha256:<hex of body>"`. `If-None-Match` match returns 304, no body.
- `GET /api/v1/deployments/{id}/{digest}`: 200 raw bytes (`application/yaml`, `ETag: "<digest>"`), else 404.
- `POST .../{id}/status`: order of checks: JSON parse and required fields/types (400), unknown path id or body id mismatch (404), semantic rules (422): valid states, exact component set, overall = most severe (`failed > removing > installing > pending > removed > installed`), `failed` needs `error{code,source,message}` non-empty, with source = deployment name (overall) or component name. 201 first accepted report, 200 afterwards. In-memory store feeds `GET /status`.
- Assumption: a deployment dropped from desired state is unknown to a restarted wfm, yet C-10 needs its `removing`/`removed` reports accepted. A report for an unknown id is therefore accepted (without component-set check) only when every state is `removing` or `removed`; otherwise 404.

## agent/agent.sh
POSIX sh, curl, jq. `STATE_DIR` holds `etag`, `digests` (`id digest` lines) and `yaml/<id>.yaml`.
- Cycle: conditional GET of manifest. 304 logs `no-change`. Transport error or non-200 logs and sleeps (with `ONCE=1` the cycle ends and exits 0).
- For each deployment with a digest not held: fetch, verify sha256 (`sha256sum`, fallback `shasum -a 256`); mismatch reports `failed`/`DIGEST_MISMATCH`. Else store, report `installing` for all components, draw, report `installed` or `failed` (`SIMULATED_FAILURE` on first component, others `installed`).
- Removal: ids in saved digests but not in manifest report `removing` then `removed` from the stored YAML's components.
- Draw: with `SEED`, LCG `s=(s*1103515245+12345)%2147483648`, draw `(s/65536)%100`; otherwise `/dev/urandom` via `od`.
- Persist etag, digests only if all reports returned 200/201.
- Log: `<UTC> <deviceId> <action> <deploymentId|-> <detail>`.
- Component names read from YAML using awk.
