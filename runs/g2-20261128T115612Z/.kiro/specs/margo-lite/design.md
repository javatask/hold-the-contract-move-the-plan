# Design Document: margo-lite

## Overview

margo-lite is a small device-to-fleet-manager reconciliation loop shaped after the Margo WFM API. It has two deliverables, both verified only by the fixed black-box script `test/conformance.sh` (checks C-1 to C-12 plus `--selftest`):

- `wfm/wfm.py`: an HTTP server (Python 3.9+, standard library only) that serves a static desired state read once at startup and records status reports in memory.
- `agent/agent.sh`: a polling loop in POSIX `sh` + `curl` + `jq` that fetches deployments, verifies SHA-256 digests, simulates install outcomes, and reports status.

`SPEC.md` is the authoritative contract. `SPEC.md`, `test/**`, `desired-state/**` and `tools/**` are read-only inputs.

### Design decisions

| Decision | Rationale |
|---|---|
| `wfm` is one file built on `http.server.ThreadingHTTPServer` with all state computed at startup. | Static desired state means no locking is needed for it. Only the report store is mutable, so it gets one `threading.Lock`. |
| The manifest body is built once at startup with `json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")`, and its ETag is computed from those bytes. | Satisfies C-2 by construction: every request returns the same cached bytes. |
| YAML files are read as bytes and never re-encoded. Only `metadata.name` and `spec.components[].name` are extracted by a line parser. | Required by `tech.md`. Digests must match the on-disk bytes. |
| `wfm` accepts its desired-state directory through several CLI and environment spellings. | `conformance.sh` tries `--port P --state-dir D` first, then other spellings. See "Startup interface". |
| The agent keeps its persistent state as plain files in `STATE_DIR`. | `sh` has no structured storage. Files are easy to write after all reports succeed. |
| The agent's pseudo-random draw is a linear congruential generator in POSIX `$(( ))` arithmetic, seeded from `SEED`. | Reproducible across `sh` and `busybox sh` (C-11) with no external tools. |
| The agent keeps the YAML of every deployment it holds in `STATE_DIR`. | After a deployment is dropped (C-10), `wfm` no longer serves its YAML. The agent still needs the component names for `removing` and `removed` reports. |

## Architecture

```mermaid
flowchart LR
    subgraph Device
        A[agent.sh loop]
        S[(STATE_DIR: etag, held, deployments/*.yaml)]
        A <--> S
    end
    subgraph Manager
        W[wfm.py HTTP server]
        D[(desired-state/ manifest.json + deployments/*.yaml)]
        R[(in-memory report store)]
        D -->|read once at startup| W
        W <--> R
    end
    A -->|GET /api/v1/deployments + If-None-Match| W
    A -->|GET url| W
    A -->|POST .../status| W
    T[conformance.sh] -.->|GET /status, black-box| W
```

### Agent cycle

```mermaid
sequenceDiagram
    participant A as agent
    participant W as wfm
    A->>W: GET /api/v1/deployments (If-None-Match: saved ETag)
    alt 304
        A->>A: log no-change, sleep or exit 0 if ONCE=1
    else transport error or 5xx
        A->>A: log error, sleep (never exit; ONCE=1 exits 0)
    else 200
        loop each new or changed digest
            A->>W: GET url
            A->>A: sha256 check, store YAML
        end
        loop each deployment (manifest order)
            A->>W: POST status installing (all components)
            A->>A: draw 0..99 vs FAIL_RATE
            A->>W: POST status installed or failed
        end
        loop each held deployment missing from manifest
            A->>W: POST status removing, then removed
        end
        A->>A: if all POSTs returned 200/201, persist ETag + digests
    end
```

## Components and Interfaces

### 1. `wfm/wfm.py`

#### Startup interface

`conformance.sh` `start_wfm` launches `python3 wfm/wfm.py` with these argument shapes, in order, until one answers on the port. Every launch also sets the environment variables `PORT`, `WFM_PORT`, `STATE_DIR`, `DESIRED_STATE`, `DESIRED_STATE_DIR`, `WFM_STATE_DIR`, `WFM_DIR` (all as the directory that contains `manifest.json`) and `WFM_URL`.

1. `--port P --state-dir D`
2. `--port P --desired-state D`
3. `--port P --dir D`
4. `--port P --state D`
5. `--port P D`
6. `--port P` only
7. `--state-dir D` only
8. positional `D P`
9. no arguments (environment only)

The first form is the one the implementation must support. To make the rest harmless, `wfm.py` parses `sys.argv` leniently and does not use strict `argparse`:

- Port: `--port`/`--listen-port` value, else env `WFM_PORT`, else env `PORT`, else port from `WFM_URL`, else `8080`.
- Directory: the value of `--state-dir`, `--desired-state`, `--dir` or `--state`, else the first positional argument that is a directory, else the first env value set among `DESIRED_STATE_DIR`, `DESIRED_STATE`, `WFM_STATE_DIR`, `WFM_DIR`, `STATE_DIR`, else `desired-state` relative to the current directory.
- Bind host: `--host` or env `WFM_HOST`, default `127.0.0.1`.
- Unknown flags are ignored.
- If the directory is missing or `manifest.json` is unreadable, exit non-zero with a message on stderr.

Because the harness restarts `wfm` on a different directory for C-10, desired state is loaded only at startup and held in memory.

#### Internal structure

| Unit | Responsibility |
|---|---|
| `parse_args(argv, env)` | Lenient resolution of port, host and directory as above. |
| `parse_yaml_names(raw_bytes)` | Line-based extraction. Returns `(metadata_name, [component_names])`. |
| `load_desired_state(directory)` | Reads `manifest.json` and each YAML as bytes. Builds the `Deployment` records, the cached manifest body and the ETag. |
| `validate_status_report(path_id, body, desired, manifest_ids)` | Pure function. Returns `(http_status_or_None, message)`. |
| `ReportStore` | Lock-protected dict `deploymentId -> {reports, last, at}`. `accept(id, body)` returns `201` for the first report and `200` afterwards. |
| `Handler(BaseHTTPRequestHandler)` | Routing, header handling, JSON and bytes responses. |

#### YAML name extraction (`parse_yaml_names`)

Decode as UTF-8 for line parsing only; keep the raw bytes for serving. For each line, strip `#` comments and trailing whitespace, skip blank lines, and track indentation.

- `metadata.name`: when a line `metadata:` at indent 0 is seen, the next line with greater indent matching `name: <value>` gives the name. Stop at the next line with indent 0.
- `spec.components[].name`: when a line `components:` is seen, remember its indent. While following lines are indented deeper than that indent, or are list items at the same indent, a line matching `- name: <value>` yields a component. A line `name: <value>` at the item key indent also yields one. A line at an indent less than or equal to the `components:` indent that is not a `-` item ends the section.
- Values are stripped of surrounding whitespace and one pair of single or double quotes.

The shipped files (`- name: monitor-api` under `components:`) are the minimum the parser must handle. The parser is modelled on the one embedded in `conformance.sh`.

#### Data models (wfm)

```python
Deployment = {
  "id": str,             # deploymentId from manifest.json
  "name": str,           # metadata.name
  "components": [str],   # in YAML order
  "raw": bytes,          # exact file bytes
  "digest": "sha256:<hex>",
}
Desired = {
  "manifestVersion": int,
  "deployments": [Deployment],            # manifest order
  "by_id": {id: Deployment},
  "manifest_body": bytes,                 # cached 200 body
  "manifest_etag": '"sha256:<hex of manifest_body>"',
}
```

Manifest body shape (sorted keys, compact separators):

```json
{"deployments":[{"deploymentId":"<uuid>","digest":"sha256:<hex>","url":"/api/v1/deployments/<uuid>/sha256:<hex>"}],"manifestVersion":1}
```

`GET /status` body: `{"<id>": {"reports": N, "last": <last accepted body>, "at": "<UTC ISO-8601>"}}`. Timestamps use `datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")`.

#### HTTP routing

| Method and path | Behaviour |
|---|---|
| `GET /api/v1/deployments` | If `If-None-Match` equals the cached ETag (compared after stripping whitespace), send `304`, the ETag header, and no body (`Content-Length: 0`). Otherwise send `200`, `Content-Type: application/vnd.margo.manifest.v1+json`, `ETag`, and the cached bytes. `Accept` is ignored. |
| `GET /api/v1/deployments/{id}/{digest}` | `200` with `Content-Type: application/yaml`, `ETag: "<digest>"`, and the raw bytes when the id is known and the digest equals that deployment's digest. Otherwise `404`. |
| `POST /api/v1/deployments/{id}/status` | Read `Content-Length` bytes and run the validation order below. On acceptance, record the report and return `201` or `200` with a small JSON body. |
| `GET /status` | `200` JSON as above, serialized with `sort_keys=True`. |
| Anything else | `404`. A wrong method on a known path returns `405`. |

Path matching splits on `/` and does not URL-decode the digest segment, because the digest contains a literal `:`.

#### Status validation order

1. Body is not valid UTF-8 JSON, is not an object, or lacks `deploymentId`, `adoptedManifestVersion`, `status`, or `components`, or `status` is not an object without a string `state`, or `components` is not a list of objects each with string `name` and string `state`: **400**.
2. Body `deploymentId` differs from the path id: **404**.
3. Path id is not in the current manifest:
   - `status.state` is `removing` or `removed`: continue as a removal report.
   - Otherwise: **404**.
4. Semantic checks, each returning **422** on failure:
   - `status.state` and every component `state` are in `{pending, installing, installed, removing, removed, failed}`.
   - `adoptedManifestVersion` is an integer (not a boolean).
   - Component names are distinct. For a known deployment, the set equals the YAML component set exactly. For a removal report, the list is non-empty.
   - `status.state` equals the most severe component state, by `failed > removing > installing > pending > removed > installed`.
   - Each `failed` state (overall or component) has `error` as an object with non-empty string `code`, `source`, `message`.
   - For a known deployment, `status.error.source == metadata.name` and each failed component's `error.source` equals that component's name.
5. Accept.

For a removal report on an unknown id, the overall `failed` case cannot occur: precedence would require `status.state == failed`, which step 3 already rejected with 404.

#### Observability and logging

`wfm` writes one line per request to stderr (`BaseHTTPRequestHandler.log_message`). It must not write to stdout in a way that blocks, since the harness redirects both to a file.

### 2. `agent/agent.sh`

#### Environment

`WFM_URL` (default `http://127.0.0.1:8080`), `DEVICE_ID` (`edge-lite-01`), `POLL_SECONDS` (`5`), `FAIL_RATE` (`20`), `SEED` (unset), `ONCE` (unset), `STATE_DIR` (`./.agent-state`).

#### Persistent state in `STATE_DIR`

| File | Content |
|---|---|
| `etag` | Last ETag value, with quotes, as sent in `If-None-Match`. |
| `manifest_version` | Last adopted `manifestVersion`. |
| `held` | One line per held deployment: `<deploymentId> <digest>`. |
| `deployments/<deploymentId>.yaml` | The verified YAML bytes. Source for component names and `metadata.name` on later cycles. |

Files are written only after every report of the cycle returned `200` or `201`. Writes go to a temporary file in `STATE_DIR` and are moved into place with `mv`, so a crash cannot leave a half-written `etag`.

#### Function layout

The script uses plain POSIX functions (`name() { ...; }`) and no `local`. Variables are prefixed by function to avoid collisions.

| Function | Role |
|---|---|
| `log action dep detail` | Prints `<UTC> <DEVICE_ID> <action> <dep> <detail>` with `date -u +%Y-%m-%dT%H:%M:%SZ`. A dash is used for `dep` when there is none. |
| `sha256_of file` | `sha256sum`, falling back to `shasum -a 256`. Prints the hex digest only. |
| `rand100` | Advances the LCG and sets `DRAW` in `0..99`. |
| `yaml_name file`, `yaml_components file` | `awk` line parsers for `metadata.name` and `spec.components[].name`. |
| `build_report dep ver overall_state comps_state_list ...` | Builds the JSON body with `jq -n`. |
| `post_report dep file` | `curl -s -o /dev/null -w '%{http_code}' -X POST ...`. Returns the code, `000` on transport failure. |
| `report_ok code` | True for `200` or `201`. |
| `poll_once` | Runs one cycle as in the sequence diagram. Returns `0` always. |
| `main` | Creates `STATE_DIR`, then loops `poll_once`. With `ONCE=1` it exits `0` after one cycle, otherwise it sleeps `POLL_SECONDS`. |

#### Portability rules

- No `[[ ]]`, arrays, `function` keyword, `local`, `pipefail`, `$RANDOM`, process substitution or `echo -e`. Use `printf`.
- Loops over lines use `while IFS= read -r` fed by a temp file or a here-document, not by a pipe that would hide variable updates in a subshell.
- Arithmetic uses `$(( ))`. Only 64-bit signed values below `2^63` are used.
- Only `sh`, `curl`, `jq`, `awk`, `sed`, `date`, `mkdir`, `mv`, `rm`, `cat`, `tr`, `sleep`, `sha256sum` or `shasum` are invoked. No `python3`, `perl`, `node` or `bash`.
- Fractional sleeping is not used. `sleep "$POLL_SECONDS"` receives an integer.

#### HTTP handling

Manifest poll:

```sh
code=$(curl -sS -D "$hdr" -o "$body" -w '%{http_code}' \
       ${etag:+-H "If-None-Match: $etag"} "$WFM_URL/api/v1/deployments") || code=000
```

- `000` or `5xx`: log `error` with the code or curl failure, leave state untouched, continue to sleep.
- `304`: log `no-change`.
- `200`: the new ETag is read from `$hdr` with a case-insensitive `awk`/`tr -d '\r'` match.
- Any other code: log `error` and treat as a failed cycle.

The deployment `url` is relative; the agent prefixes `WFM_URL` unless it already starts with `http://` or `https://`.

#### Reconciliation

For each manifest entry `(id, digest, url)`:

1. If `id digest` is already in `held`, skip fetching and reporting (the deployment is unchanged).
2. Otherwise fetch the YAML to a temp file. If the fetch fails, mark the cycle as failed and continue with the next entry.
3. Compute SHA-256 and compare with `digest`. On mismatch, log `digest-mismatch`, and report `failed` with code `DIGEST_MISMATCH`. The component set for that report comes from the fetched YAML; every component is `failed` with an error whose `source` is the component name, and `status.error.source` is `metadata.name`. The YAML is not stored and the digest is not added to `held`.
4. Store the YAML in `STATE_DIR/deployments/<id>.yaml` (staged until the cycle succeeds).
5. Report `installing` for every component (overall `installing`).
6. Draw once. If `DRAW < FAIL_RATE`, pick the failing component with a second draw modulo the component count. Report overall `failed` with `status.error` `{code: "SIMULATED_FAILURE", source: <metadata.name>, message}`. The chosen component is `failed` with `error.source` set to its name. All other components are `installed`. Otherwise report `installed` for everything.
7. `adoptedManifestVersion` is the manifest's `manifestVersion` in every report.

With `FAIL_RATE=100` every draw (0..99) is below 100, so every deployment fails. With `FAIL_RATE=0` none do.

Removal: every `id` in `held` that is absent from the new manifest is a removal. Component names come from `STATE_DIR/deployments/<id>.yaml`. The agent reports `removing` (overall and all components), then `removed` (overall and all components), with the new `manifestVersion`. If the stored YAML is missing the agent logs an error and skips that removal for this cycle.

Persistence: after all POSTs for the cycle, if every one returned `200` or `201` and no fetch failed, write `etag`, `manifest_version`, rebuild `held` from the manifest entries that were successfully processed, and delete YAML files of removed deployments. Otherwise write nothing, so the next cycle repeats the work. A `DIGEST_MISMATCH` report that returned `200`/`201` counts as successful reporting, but the deployment stays out of `held` so the next cycle refetches it. Since the ETag would then be saved and answer `304`, the agent does not save the ETag when any deployment ended in a digest mismatch.

#### Reproducible draws

```sh
rng_state=${SEED:-}
rand100() {
    rng_state=$(( (rng_state * 1103515245 + 12345) % 2147483648 ))
    DRAW=$(( (rng_state / 65536) % 100 ))
}
```

- With `SEED` set, `rng_state` starts at `SEED` (digits only; anything else is hashed to digits with `cksum`), reduced modulo `2^31`. The state lives in shell variables for the run and is never persisted, so two runs from a clean `STATE_DIR` with the same `SEED` and `FAIL_RATE` give the same sequence (C-11).
- `rng_state * 1103515245` stays below `2^31 * 2^31 = 2^62`, so it fits in signed 64-bit arithmetic in both `sh` and `busybox sh`.
- Without `SEED`, the initial state is derived from `date +%s` and `$$`, so runs differ.
- Draw order is fixed: one draw per deployment in manifest order, plus one more draw for the failing component only when the deployment fails.

#### Log lines

Examples: `2026-11-28T12:00:00Z edge-lite-01 poll - etag="sha256:..."`, `... fetch <id> sha256:...`, `... report <id> installing`, `... report <id> installed`, `... no-change - 304`, `... error - curl-failed`, `... removing <id>`, `... removed <id>`. Logs go to stdout. The `no-change` token must appear on the 304 line (C-9). The error line must appear while `wfm` is down so the log file is non-empty (C-12).

## Data Models

### Status report (agent to wfm)

```json
{"deploymentId": "<uuid>", "adoptedManifestVersion": 1,
 "status": {"state": "failed", "error": {"code": "SIMULATED_FAILURE", "source": "line-monitor", "message": "simulated failure"}},
 "components": [
   {"name": "monitor-api", "state": "failed", "error": {"code": "SIMULATED_FAILURE", "source": "monitor-api", "message": "simulated failure"}},
   {"name": "monitor-ui", "state": "installed"}
 ]}
```

### State precedence

| State | Rank (higher wins) |
|---|---|
| `failed` | 5 |
| `removing` | 4 |
| `installing` | 3 |
| `pending` | 2 |
| `removed` | 1 |
| `installed` | 0 |

### Response codes for `POST .../status`

| Condition | Code |
|---|---|
| First accepted report for that id | 201 |
| Later accepted report | 200 |
| Malformed JSON, missing or mistyped required field | 400 |
| Body id differs from path id, or unknown path id (non-removal) | 404 |
| Bad state, precedence, component set, missing error, bad `error.source` | 422 |

## Error Handling

### `wfm`

- Startup failures (missing directory, unreadable manifest, manifest entry whose file is missing, YAML with no `metadata.name`) exit non-zero with a message on stderr.
- A request handler never raises to the socket. A top-level `try/except Exception` returns `500` with a short JSON body, so a single bad request cannot kill the server.
- Oversized or missing `Content-Length` on POST: treat a missing value as `0` bytes, which then fails JSON parsing with `400`.
- `BrokenPipeError` and `ConnectionResetError` while writing a response are ignored.
- The port is bound with `allow_reuse_address = True`, so a restart on the same port (C-10, C-11, C-12) succeeds immediately.

### `agent.sh`

- Transport errors (`curl` exit non-zero, code `000`) and HTTP 5xx on any call: log `error`, do not persist, and keep running. In `ONCE=1` mode the script still exits `0` after the cycle.
- A report that returns a code other than `200`/`201` prevents persistence for that cycle, so the whole manifest is retried next cycle (reports for already-accepted deployments return `200` on the repeat).
- The script does not use `set -e`. Each command's result is checked explicitly, so no single failure can terminate the loop.
- Temporary files live in `STATE_DIR/tmp` and are removed at the end of each cycle.
- `jq` or `curl` missing: print a message to stderr and exit `2` at startup. This is the only exit other than `ONCE=1`.

## Testing Strategy

### Why property-based testing is not used

The deliverables are one HTTP server and one shell script whose behaviour is fixed by a human-authored black-box conformance script. The repository layout permits only the two deliverable files plus the spec artifacts, so there is nowhere to add a property-based test suite, and `tech.md` rules out third-party libraries in the deliverables. Most behaviour is I/O (HTTP, files, process control). The one pure unit, status validation, has a small finite rule set that C-5 and C-6 exercise with representative examples. This design therefore has no Correctness Properties section. Verification uses the conformance checks as the example-based and integration tests.

### Conformance coverage

| Check | Satisfied by |
|---|---|
| C-1 | Cached manifest body, content type `application/vnd.margo.manifest.v1+json`, quoted `"sha256:<hex>"` ETag. |
| C-2 | ETag computed from the cached body bytes. Body is built once. |
| C-3 | `If-None-Match` equality check returning `304` with `Content-Length: 0`. |
| C-4 | Content-addressed route comparing the digest, `404` on mismatch. |
| C-5 | `ReportStore.accept` returns `201`, then `200`. |
| C-6 | Validation order: 400, 404, 422 cases listed above. |
| C-7 | Agent run with `FAIL_RATE=0`: installing then installed, `adoptedManifestVersion` 1, exit `0`. |
| C-8 | `FAIL_RATE=100`: one component failed with its own `error.source`, overall failed with `metadata.name` source. |
| C-9 | Saved ETag sent as `If-None-Match`, `304` logs `no-change`, no POSTs. |
| C-10 | Held deployment absent from manifest v2: `removing` then `removed` with version 2, components taken from the stored YAML. `wfm` accepts these for an id outside the manifest. |
| C-11 | LCG seeded from `SEED`, fixed draw order. |
| C-12 | Transport error is logged and the loop continues. State is not persisted until reports succeed, so the full cycle runs once `wfm` returns. |

### Verification commands

- `sh test/conformance.sh` must print 12 `PASS` lines and `RESULT: 12/12` and exit `0`.
- `sh test/conformance.sh --selftest` must exit `0` after its intentional `FAIL` on C-3.
- `busybox sh agent/agent.sh` with `ONCE=1 FAIL_RATE=0` against a running `wfm` must pass the C-7 outcome where `busybox` is available.

### Additional manual checks during implementation

- Run the agent under both `/bin/sh` and `busybox sh` with the same `SEED` and compare the final states.
- Run `curl -i` twice against `GET /api/v1/deployments` and confirm identical bytes and that `ETag` equals `sha256sum` of the body.
- Confirm the agent log shows a line while `wfm` is down and that no `STATE_DIR/etag` exists until a fully successful cycle.
- Grep both deliverables for forbidden constructs (`import yaml`, `import requests`, `[[`, `python3`, `bash`, `$RANDOM`).

## Research notes

No external research was needed beyond the contract. SPEC.md pins the upstream Margo specification (`github.com/margo/specification`, branch `pre-draft`, commit `cd8039c8b3d3cc5089d28387775cafc3d94913c7`), and margo-lite deliberately simplifies it. The invocation shapes for `wfm.py` were taken from `test/conformance.sh` as the requirements instruct.
