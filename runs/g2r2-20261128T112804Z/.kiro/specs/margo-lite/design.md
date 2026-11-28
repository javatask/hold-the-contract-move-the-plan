# Design: margo-lite

## Overview

margo-lite is two programs that implement a device-to-fleet-manager reconciliation loop:

- `wfm/wfm.py`: a Python 3.9+ standard-library HTTP server. It loads a static desired state once at startup and serves it, and it validates and records status reports.
- `agent/agent.sh`: a POSIX `sh` script using only `curl`, `jq` and coreutils. It polls the manifest, fetches new deployments, simulates install, and reports status.

`SPEC.md` is the contract. `test/conformance.sh` is the only test, and it is black box. The design therefore optimizes for exact conformance with checks C-1 to C-12.

Findings from reading `test/conformance.sh` that shape the design:

- The harness starts `wfm` by trying several argument styles in order. The first is `python3 wfm/wfm.py --port <P> --state-dir <DIR>`. It passes `--port` first, so `wfm` must accept `--port` and `--state-dir` (the directory that contains `manifest.json` and `deployments/`). It also sets env vars (`WFM_PORT`, `PORT`, `STATE_DIR`, `DESIRED_STATE`, `DESIRED_STATE_DIR`, `WFM_STATE_DIR`, `WFM_DIR`) and tries other flags. `wfm` accepts the full set so any attempt works, and tolerates unknown arguments.
- Readiness is a successful `GET /api/v1/deployments` within about 3 seconds.
- The harness restarts `wfm` between checks, so `/status` state is in memory only and starts empty.
- C-10 uses a second state directory with `manifestVersion: 2`, the second deployment removed from `manifest.json`, and its YAML file deleted. `wfm` must load only what `manifest.json` lists.
- The agent is invoked as `sh agent/agent.sh` from the repo root, with `WFM_URL`, `DEVICE_ID`, `POLL_SECONDS`, `FAIL_RATE`, `SEED`, `ONCE`, `STATE_DIR` in the environment.
- C-12 starts the agent without `ONCE`, with `wfm` down, and expects a non-empty log within 3 seconds and later reports after `wfm` starts.

## Architecture

```mermaid
flowchart LR
    subgraph Disk
        M[manifest.json]
        Y[deployments/*.yaml]
    end
    subgraph wfm.py
        L[Loader] --> S[(Immutable desired state)]
        H[HTTP handler] --> S
        H --> V[Report validator]
        V --> R[(In-memory report store + lock)]
    end
    subgraph agent.sh
        P[Poll] --> F[Fetch + verify]
        F --> A[Apply simulation]
        A --> Q[Report]
        Q --> C[Commit state]
    end
    M --> L
    Y --> L
    P -- GET manifest, If-None-Match --> H
    F -- GET url --> H
    Q -- POST status --> H
    C --> D[(STATE_DIR)]
```

Request flow for one agent cycle: poll manifest, on 200 compute added and removed deployments, fetch and verify each added deployment, report `installing` then a final state for each, report `removing` then `removed` for each removed deployment, and commit state only if every report returned 200 or 201.

## Components and Interfaces

### wfm: configuration

| Setting | Sources (first match wins) | Default |
|---|---|---|
| port | `--port`, `WFM_PORT`, `PORT`, positional integer | `8080` (or the port in `WFM_URL` if set) |
| host | `--host`, `WFM_HOST` | `127.0.0.1` |
| desired-state dir | `--state-dir`, `--desired-state`, `--dir`, `--state`, positional non-integer, `WFM_STATE_DIR`, `DESIRED_STATE_DIR`, `DESIRED_STATE`, `WFM_DIR` | `desired-state` next to the repo root (`<script dir>/../desired-state`) |

`STATE_DIR` is deliberately not read by `wfm`: the harness sets it, but it also matches the agent's variable, so the design reads it last, only as a final fallback after all `wfm`-specific names. Parsing is hand-written over `sys.argv` (unknown arguments ignored) so unknown harness flags never cause an exit.

### wfm: modules (all in `wfm.py`)

- `load_desired_state(dir)`: reads `manifest.json` (json module), and for each entry reads `deployments/<file>` as bytes. Returns `Desired` with `manifest_version`, an ordered list of `Deployment(id, name, components, yaml_bytes, digest)`, and prebuilt manifest body bytes and ETag.
- `parse_yaml_names(text)`: line-based extraction of `metadata.name` and `spec.components[].name`. Algorithm:
  1. Strip `#` comments and blank lines, track indent.
  2. `metadata.name`: the first `name:` line indented under a top-level `metadata:` key.
  3. Components: after a `components:` line under `spec:`, collect `- name: X` items (and `name:` keys at the item key indent for `-` on its own line) until indent returns to the `components:` level or less. Strip surrounding quotes.
- `build_manifest_body(desired)`: `json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")`. Deployments keep manifest order. ETag is `'"sha256:' + sha256(body) + '"'`. Computed once at startup, so repeated GETs are byte-identical.
- `validate_report(deployment, path_id, body_bytes)` returns `(status_code, message)`. Pure function, no I/O.
- `ReportStore`: dict `deploymentId -> {reports, last, at}` guarded by a `threading.Lock`.
- `Handler(BaseHTTPRequestHandler)` with `do_GET` and `do_POST`, served by `ThreadingHTTPServer`. Protocol is HTTP/1.1 with an explicit `Content-Length` on every response (304 and 4xx included) so curl connections stay clean. Request logging goes to stderr and is kept terse.

### wfm: routes

| Method and path | Behavior |
|---|---|
| `GET /api/v1/deployments` | 200 with body, `Content-Type: application/vnd.margo.manifest.v1+json`, `ETag`. If `If-None-Match` equals the ETag (comma-separated list, optional `W/` prefix tolerated), 304 with no body and `Content-Length: 0`. |
| `GET /api/v1/deployments/{id}/{digest}` | Look up `id`, compare `digest` to the deployment digest. Match: 200, `Content-Type: application/yaml`, `ETag: "<digest>"`, raw bytes. Otherwise 404. |
| `POST /api/v1/deployments/{id}/status` | See validation order below. |
| `GET /status` | 200 JSON of the report store (sorted keys). Empty store gives `{}`. |
| anything else | 404 JSON error. |

The digest in the URL path contains a colon (`sha256:<hex>`). Paths are split on `/` after stripping the query string. No percent-decoding is needed, but a `%3A` is decoded for tolerance.

### wfm: status report validation order

The order matters because C-6 expects distinct codes:

1. Unknown path `deploymentId` gives 404.
2. Body is not valid UTF-8 JSON, is not an object, or lacks any of `deploymentId` (string), `adoptedManifestVersion` (int, not bool), `status` (object with string `state`), `components` (list of objects with string `name` and string `state`) gives 400.
3. Body `deploymentId` differs from the path gives 404.
4. Semantic checks give 422:
   - every state (overall and per component) is in `{pending, installing, installed, removing, removed, failed}`;
   - the component names form exactly the set declared in the YAML, with no duplicates and no extras (an exact one-per-component match);
   - the overall state equals the most severe component state, using rank `failed=5, removing=4, installing=3, pending=2, removed=1, installed=0`;
   - any `failed` state (overall or component) has an `error` object whose `code`, `source`, `message` are non-empty strings;
   - overall `error.source` equals the deployment `metadata.name`; a component `error.source` equals that component's name.
   - Exception for C-10: after `wfm` restarts on a manifest that dropped a deployment, the device must still report that deployment's `removing` and `removed`. For a path id not in the loaded state, a structurally valid report whose overall state is `removing` or `removed` is accepted (component set and error source cannot be checked). Any other report for an unknown id still gets 404.
5. Accept: under the lock, increment `reports`, set `last` to the parsed body, set `at` to the UTC ISO-8601 time. Return 201 if `reports` was 0 before, else 200. The response body is a small JSON object.

Step 1 before step 2 means a malformed body to an unknown path returns 404. For an unknown path with a valid body (C-6), 404 either way.

### agent: environment and files

Variables: `WFM_URL` (default `http://127.0.0.1:8080`), `DEVICE_ID` (`edge-lite-01`), `POLL_SECONDS` (`5`), `FAIL_RATE` (`20`), `SEED` (unset), `ONCE` (unset), `STATE_DIR` (`./.agent-state`).

`STATE_DIR` layout (written only at commit):

```
STATE_DIR/
  etag              # last manifest ETag, quoted, one line
  manifest_version  # integer
  held              # one line per held deployment: <deploymentId> <digest>
  yaml/<deploymentId>.yaml   # stored YAML for held deployments (needed for removal reports)
```

A scratch directory `STATE_DIR/tmp` holds response bodies and headers for the current cycle and is recreated each cycle.

### agent: functions (POSIX sh)

- `log action dep detail`: `printf '%s %s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$DEVICE_ID" ...` to stdout. All output goes to stdout, including errors, so the harness log is non-empty during C-12.
- `sha256_of file`: uses `sha256sum` if present, else `shasum -a 256`, and prints only the hex.
- `yaml_name file` and `yaml_components file`: `awk`/`sed` line-based extraction matching the `wfm` rules (`awk` is POSIX and available in busybox).
- `draw`: deterministic random draw in `0..99` (see below).
- `post_report dep version overall_state components_json [error]`: builds the body with `jq -n`, POSTs with `curl -sS -o body -w '%{http_code}'`, and returns the HTTP code. Success is 200 or 201.
- `reconcile_cycle`: the polling logic below. Returns 0 on commit or no-change, nonzero on transport or report failure (logged, not fatal).
- Main: `while :; do reconcile_cycle; [ "${ONCE:-}" = 1 ] && exit 0; sleep "$POLL_SECONDS"; done`. With `ONCE=1` the script always exits 0 once a cycle ends, including after a logged transport error, since `ONCE` means "run one cycle and exit 0".

The script uses no `local`, no `[[`, no arrays, and no `pipefail`. Functions communicate through globals prefixed per function, and loops over deployments read from a temp file with `while read` rather than a pipe subshell, so variable updates persist.

### agent: reconcile cycle

1. Read saved ETag, if any. `curl -sS -D hdr -o body -w '%{http_code}' -H 'If-None-Match: <etag>' "$WFM_URL/api/v1/deployments"`.
   - curl exit nonzero (transport) or code 5xx or other non-200/304: `log error - <detail>`, return.
   - 304: `log no-change - etag`, return.
   - 200: read new ETag from the header (case-insensitive, CR stripped) and `manifestVersion` from the body.
2. Build the desired list from the body (`jq -r '.deployments[] | "\(.deploymentId) \(.digest) \(.url)"'`) into a file, preserving order.
3. Added or changed set: entries whose `(id, digest)` pair is not in `held`. Removed set: ids in `held` that are absent from the desired list.
4. For each added entry, in manifest order:
   - Fetch the URL (prefix `WFM_URL` when relative) into a temp file. Compute its sha256.
   - Mismatch: report `failed` with code `DIGEST_MISMATCH` (source set to the deployment name if known, else the deploymentId; components come from the fetched YAML if parseable). The YAML is not stored and the pair is not recorded as held.
   - Match: read name and components from the YAML. Report `installing` for all components, then draw once.
   - Draw `< FAIL_RATE` gives failure: a second draw picks failing component index `d2 % N`. Components before the index are `installed`, the failing one is `failed` with `error {code: SIMULATED_FAILURE, source: <component>, message}`, components after are `installing`. Overall is `failed` with `error {code: SIMULATED_FAILURE, source: <metadata.name>, message}`. Otherwise all components and overall are `installed`.
   - Store the YAML into the pending set for commit.
5. For each removed id, load the stored YAML for its components. Report `removing` for all components, then `removed` for all, both with `adoptedManifestVersion` set to the new manifest version.
6. Every report carries the `manifestVersion` from the manifest just fetched.
7. Commit (only if every report in the cycle returned 200 or 201, including the `installing` and final reports): write `yaml/` files, `held`, `manifest_version`, then `etag`, each via write to a temp name and `mv`. Write `etag` last, so an interrupted commit retries the whole manifest next cycle. On any failed report, log it and skip the commit. The next cycle repeats.

A dropped deployment that was never held (for example, after a failed commit) has nothing to remove and is ignored. A deployment that was failed by simulation is still held, since the report succeeded; this matches C-9 (second cycle sends nothing).

### agent: deterministic draw

Without `SEED`, draw from `awk 'BEGIN{srand(); print int(rand()*100)}'` mixed with the process id and a counter so successive calls in the same second differ.

With `SEED`, the generator state `S` is an integer kept in a shell variable, initialised to `SEED mod 2147483647` (non-zero fallback of 1 if the result is 0). Each draw does `S=$(( (S * 48271) % 2147483647 ))` and returns `S % 100`. 48271 times 2147483647 fits in a 64-bit signed integer, which POSIX `$(( ))` provides in `sh` and busybox `ash`. Because the draws happen in a fixed order (manifest order; one failure draw, plus one component-index draw only on failure), the same `SEED`, `FAIL_RATE` and manifest give an identical sequence (C-11). A non-numeric `SEED` is reduced by `cksum` of the string. The state starts fresh each process start; it is not persisted.

The failure test is `draw < FAIL_RATE`, so `FAIL_RATE=0` never fails (C-7) and `FAIL_RATE=100` always fails (C-8). The component-index draw runs only when the first draw fails.

## Data Models

### wfm in-memory

```python
Deployment = {id: str, name: str, components: [str], yaml: bytes, digest: "sha256:<hex>"}
Desired    = {manifest_version: int, deployments: [Deployment], by_id: {id: Deployment},
              manifest_body: bytes, manifest_etag: str}
Reports    = {deploymentId: {"reports": int, "last": <accepted body>, "at": "<UTC ISO-8601>"}}
```

### Manifest response body

```json
{"deployments":[{"deploymentId":"<uuid>","digest":"sha256:<hex>","url":"/api/v1/deployments/<uuid>/sha256:<hex>"}],"manifestVersion":1}
```

Keys sorted, compact separators, so the byte sequence is fixed.

### Status report body

```json
{"deploymentId":"<uuid>","adoptedManifestVersion":1,
 "status":{"state":"failed","error":{"code":"SIMULATED_FAILURE","source":"line-monitor","message":"..."}},
 "components":[{"name":"monitor-api","state":"failed","error":{"code":"SIMULATED_FAILURE","source":"monitor-api","message":"..."}},
               {"name":"monitor-ui","state":"installing"}]}
```

### Precedence table

| State | Rank |
|---|---|
| failed | 5 |
| removing | 4 |
| installing | 3 |
| pending | 2 |
| removed | 1 |
| installed | 0 |

## Error Handling

wfm:

- Startup: a missing directory, unreadable `manifest.json`, or a listed YAML file that is missing prints a message to stderr and exits 1. A port that is already bound exits 1, which the harness treats as a failed attempt.
- Request errors return JSON `{"error": "..."}` with the right code. An unexpected exception in a handler returns 500 and does not kill the server.
- `Content-Length` of a POST is bounded (1 MiB) and a missing or bad length gives 400.
- Broken pipes from clients that disconnect are swallowed.

agent:

- Transport error (curl nonzero exit) and 5xx: logged as `error`, then sleep `POLL_SECONDS`. The loop never exits. Under `ONCE=1` the cycle ends and the script exits 0.
- Report failures (non-200/201, or curl error): logged, state not committed, retried next cycle.
- Missing prerequisites (`curl`, `jq`, a sha256 tool): printed to stdout and stderr, exit 2 at startup.
- Temp files live under `STATE_DIR/tmp`. A `trap` removes them on exit and also ends the loop cleanly on `INT` and `TERM`.
- Malformed manifest JSON from the server (jq failure) is logged as an error and treated like a transport failure.
- `curl` is always given `--connect-timeout 2 --max-time 10`, so a hung `wfm` cannot block the loop, and `-sS` so errors reach the log.

Design decisions and rationale:

| Decision | Rationale |
|---|---|
| Precompute manifest bytes and ETag at startup | Guarantees byte stability (C-2) and a cheap 304 path (C-3). |
| `wfm` accepts many flag and env spellings | `test/conformance.sh` probes several; the first working one wins, so tolerance avoids startup failures. |
| Validate in a fixed order (404 path, 400, 404 body, 422) | Matches the spec's status code definitions with no overlap. |
| Commit `etag` last | A crash or failed report leaves the old ETag, so the manifest is re-fetched (SPEC §4.5). |
| Store held YAML locally | Removal reports need the component list of a deployment that is no longer on the server. |
| Park-Miller LCG in shell arithmetic | Portable, deterministic, no `$RANDOM` or external tools (C-11). |
| `ONCE=1` exits 0 even after a transport error | Spec: "run one cycle and exit 0". |

## Testing Strategy

Property-based testing does not apply here, and this design omits a Correctness Properties section. The only specified verification is the black-box conformance script, the deliverables are limited to `wfm/wfm.py` and `agent/agent.sh`, and the stdlib-only and POSIX-only constraints rule out adding a property-testing library or extra test files. Most criteria are protocol examples (status codes, headers, sequences of reports), not universal properties over a large input space. The pure parts (`validate_report`, `parse_yaml_names`) are small enough to be covered by the C-5 and C-6 example cases.

Verification, run from the repo root:

1. `sh test/conformance.sh` must print 12 `PASS` lines and `RESULT: 12/12`, and exit 0.
2. `sh test/conformance.sh --selftest` must exit 0 after its intentional C-3 `FAIL`.
3. `busybox sh agent/agent.sh` (with `ONCE=1 FAIL_RATE=0` against a running `wfm`) must pass the C-7 condition where `busybox` is available.

Additional manual checks while implementing, using only `curl` and `jq`:

| Area | Check |
|---|---|
| YAML parsing | Run `wfm` on the shipped state and confirm `/status` accepts a report with exactly `monitor-api`, `monitor-ui` for `line-monitor` and `historian` for `edge-historian`. |
| Determinism | Run the agent twice with `SEED=42 FAIL_RATE=50` and diff the `/status` output. Try several seeds, including `0` and a large value. |
| Shell portability | Run the agent under `dash` (system `/bin/sh`) and `busybox sh`. Grep the script for `[[`, `local`, `function`, `$RANDOM`, `<(`, `python`, `perl`, `node`, `bash`. |
| Resilience | Start the agent with `wfm` down, confirm log lines appear within 3 seconds and the process stays alive, then start `wfm` and confirm reports arrive. |
| Persistence | Kill `wfm` mid-cycle and confirm `STATE_DIR/etag` is absent or old, so the next cycle repeats. |

Requirement coverage:

| Requirement | Covered by |
|---|---|
| 1 (C-1, C-2, C-3) | wfm manifest builder and GET handler |
| 2 (C-4) | wfm content-addressed GET handler |
| 3 (C-5, C-6) | wfm `validate_report` and POST handler |
| 4 | wfm `GET /status` |
| 5 (C-7 to C-12) | agent reconcile cycle, draw function, removal path, resilience rules |
