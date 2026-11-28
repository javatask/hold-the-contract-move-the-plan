# margo-lite implementation plan

Authority: `SPEC.md` only. Section tags (§n) mark the source of each behavior. This plan contains no implementation code. The implementer builds `wfm/wfm.py` and `agent/agent.sh` and nothing else (§1, §6). `SPEC.md`, `test/**` and `desired-state/**` are read-only.

## 0. Inputs inspected

- `desired-state/manifest.json` (§2): `manifestVersion: 1`, deployments in this order:
  - `a3e2f5dc-912e-494f-8395-52cf3769bc06` -> `line-monitor.yaml`
  - `5b1c7e2a-3f4d-4c8e-9a61-0d2b8f7e4c13` -> `edge-historian.yaml`
- `deployments/line-monitor.yaml`: `metadata.name: line-monitor`, components `monitor-api`, `monitor-ui`.
- `deployments/edge-historian.yaml`: `metadata.name: edge-historian`, component `historian`.
- Both YAMLs use 2-space indents and `    - name: x` list items, with a trailing newline. The extractor must still handle the general shapes in §0.1 below.
- Manifest JSON is multi-line, so wfm must re-serialize it (§3.1) and never serve it raw.

### 0.1 YAML line-extraction rules (shared by wfm and the agent) (§2)

- Strip `\r`. Drop everything after `#` on a line (comments). Skip blank lines. Indent is the count of leading spaces.
- `metadata.name`: after a column-0 `metadata:` line, the first child line (indent > 0) matching `name:\s*value` ends the search. A line at indent 0 ends the `metadata` block.
- `spec.components[].name`: find a `components:` line (indent c, under `spec:`). The block is the following lines with indent > c. A `-` item at indent == c is also accepted, since YAML allows it. The block ends at the first non-blank line with indent < c, or indent == c and not starting with `-`.
- Inside the block, collect:
  - `- name: value`
  - a bare `-` followed by a `name: value` line at item indent + 2
  - a `name:` key on the item's own indent, but only when the item has no `name` yet
- Values: trim whitespace, strip one pair of matching `"` or `'`. Preserve order. Do not dedupe.
- Nested `name:` keys deeper inside a component (for example under `properties:`) must not be collected. Only the item's own key counts.
- The shipped files use only `- name: x`. Anything beyond the rules above is out of scope (§2: "a line-based read is enough").

## 1. `wfm/wfm.py`

Python 3.9+, standard library only: `http.server`, `json`, `hashlib`, `threading`, `argparse`, `re`, `os`, `sys`, `datetime`, `urllib.parse` (§1).

### 1.1 Invocation and configuration (§3 base URL, §5 harness)

`test/conformance.sh` (`start_wfm`) tries invocation styles in order until `GET /api/v1/deployments` answers:

1. `python3 wfm/wfm.py --port P --state-dir D`
2. `--port P --desired-state D`
3. `--dir D`
4. `--state D`
5. `--port P D`
6. `--port P`
7. `--state-dir D`
8. `D P`
9. No arguments.

Every attempt also exports `PORT`, `WFM_PORT`, `STATE_DIR`, `DESIRED_STATE`, `DESIRED_STATE_DIR`, `WFM_STATE_DIR`, `WFM_DIR` and `WFM_URL`. Here `D` is a copy of `desired-state/` and `P` is a free port in 18080..18099. The cwd is the repo root.

Plan:
- Implement style 1 as the canonical interface. Use `argparse.parse_known_args` so unknown flags never abort. Also accept `--desired-state`, `--dir` and `--state` as aliases of `--state-dir`. Accept `--host`.
- Resolve the directory in this order: CLI flag, first positional argument that is an existing directory, env (`DESIRED_STATE_DIR`, `DESIRED_STATE`, `WFM_STATE_DIR`, `WFM_DIR`, `STATE_DIR`), then `./desired-state`.
- Resolve the port in this order: `--port`, `PORT`/`WFM_PORT`, port parsed from `WFM_URL` (default `http://127.0.0.1:8080`, §3), then 8080.
- Bind `127.0.0.1` by default. Set `allow_reuse_address = True` so the harness can restart on the same port quickly (C-10, C-11, C-12).
- Use `ThreadingHTTPServer`. Guard the mutable status table with a `threading.Lock`.
- Send no unrequested stderr noise. Override `log_message` to write a short line to stderr.
- Startup failure (missing or invalid manifest, missing referenced YAML, no `metadata.name`, no components, duplicate `deploymentId`) prints a clear message and exits non-zero. This makes `start_wfm` fall through rather than serve a broken state.

### 1.2 Startup loading (§2, §1)

- Read `<dir>/manifest.json` as UTF-8 JSON. Require integer `manifestVersion` (not bool) and a list `deployments` of objects with string `deploymentId` and `file`.
- Read each referenced `<dir>/deployments/<file>` as **raw bytes** and never re-encode them (§2, §3.2). Reject `file` values containing a path separator or `..`. Enumerating `deployments/*.yaml` is only for sanity. Serve only manifest-referenced files.
- Per deployment, compute and store in an in-memory dict keyed by `deploymentId`:
  - `file`
  - `bytes`
  - `digest = "sha256:" + sha256(bytes).hexdigest()`
  - `name` (`metadata.name`)
  - `components` (ordered list)
  - `url = "/api/v1/deployments/<id>/<digest>"`
- Everything is read once at start. There is no reload (§1 "static"). No disk access happens at request time.

### 1.3 `GET /api/v1/deployments` (§3.1)

- Body object: `{"manifestVersion": N, "deployments": [{"deploymentId", "digest", "url"}, ...]}`. The deployments list keeps manifest order. Entries have no extra keys (no `bundle`).
- Serialize **once at startup**: `json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("utf-8")`. No trailing newline. Cache the bytes so every response is byte-identical (§3.1, C-2).
- `ETag = '"sha256:' + sha256(body).hexdigest() + '"'` (quoted, C-1, C-2). Compute it from those exact cached bytes.
- 200 headers:
  - `Content-Type: application/vnd.margo.manifest.v1+json` (exactly, C-1)
  - `ETag`
  - `Content-Length`
- `Accept` is ignored (§3.1).
- 304: parse `If-None-Match` as a comma-separated list. Strip surrounding whitespace and a leading `W/`. If any element equals the current ETag (quotes included), send 304 with the `ETag` header, **no body and no Content-Length body** (C-3). Otherwise send 200. A wrong or absent header always gives 200 (this is what makes `--selftest` see a FAIL).

### 1.4 `GET /api/v1/deployments/{id}/{digest}` (§3.2)

- Path split: strip the query string, `urllib.parse.unquote` each segment (so `sha256%3Aabc` equals `sha256:abc`), and require exactly `/api/v1/deployments/<id>/<digest>`.
- 200 when the id is known **and** `digest` equals the stored digest. Body is the exact stored bytes. Headers: `Content-Type: application/yaml`, `ETag: "<digest>"` (quoted, e.g. `"sha256:<hex>"`), `Content-Length`.
- 404 (JSON or empty body) when the id is unknown, or the digest differs, or the digest is any garbage (C-4). A known id with another deployment's digest is also 404.

### 1.5 `POST /api/v1/deployments/{id}/status` (§3.3)

Validation runs in this order. The first failure wins. Reads the body using `Content-Length` (a missing or invalid length is treated as an empty body -> 400).

1. **Path id lookup.**
   - Known id: continue.
   - Unknown id: apply the removal-tombstone exception in §1.5.1. If it does not apply, return **404** (§3.3, C-6).
2. **400** (§3.3): body is not valid UTF-8 JSON, is not a JSON object, or is missing or mistyped a required field. Required fields:
   - `deploymentId`: string
   - `adoptedManifestVersion`: integer, and `bool` is rejected
   - `status`: object with string `state`
   - `components`: list of objects, each with string `name` and string `state`
3. **404** (§3.3): body `deploymentId` != path id.
4. **422** (§3.3) semantic errors, with a short JSON message `{"error": "<reason>"}`:
   - overall or component `state` not in `pending|installing|installed|removing|removed|failed` (C-6 "done")
   - component set != the deployment's YAML components: no duplicates, no unknown names, none missing, same count (C-6 missing component)
   - overall `status.state` != the most severe component state under `failed(5) > removing(4) > installing(3) > pending(2) > removed(1) > installed(0)` (C-6 precedence)
   - `failed` error rules:
     - Every component in `failed` needs `error: {code, source, message}`, all non-empty strings, with `source == component.name`.
     - Overall `failed` needs `status.error` with the same shape and `source == deployment metadata.name`.
     - A missing `error` on any `failed` entry gives 422 (C-6 "failed without error").
   - Overall `failed` implies at least one failed component, by the precedence rule above.
   - `error` on a non-failed state is ignored (§3.3 is silent).
   - Extra unknown fields are ignored.
5. **Accept** (under the lock):
   - Increment `reports[id]`.
   - Store `last = body` (the parsed object as received).
   - Store `at = UTC "%Y-%m-%dT%H:%M:%SZ"`.
   - Return **201** if this is the first accepted report for that id, otherwise **200** (C-5). The body is a small JSON object such as `{"deploymentId": id, "reports": n}`.
   - Rejected requests never change `reports` or `last`.

#### 1.5.1 Removal tombstone exception (needed by C-10; flagged for review)

C-10 restarts wfm on a state that has already dropped the deployment (manifest entry gone, YAML file deleted). The agent must still report `removing` then `removed` for it, and `/status` must show `reports >= 2` and `last.status.state == "removed"` with `adoptedManifestVersion == 2` (§4 Removal, §5 C-10). A strict 404 for unknown ids (§3.3) would make that impossible, so wfm applies this narrow exception:

- Path id not in the loaded state, body parses as a JSON object, body `deploymentId == path id`, and the body passes the 400 checks, and the overall `status.state` is `removing` or `removed`, and all components have that same state, and `components` is non-empty with unique non-empty names (the component set cannot be checked because the YAML is gone).
- Then accept using §1.5 step 5, creating a status record for the id.
- Every other unknown-id case stays **404**. In particular C-6 uses state `installed` for the all-zero id, so it still returns 404.

This is a deliberate reading that reconciles §3.3 with §5 C-10. Record it in a code comment.

### 1.6 `GET /status` (§3.4)

- 200, `Content-Type: application/json`.
- Body `{"<deploymentId>": {"reports": int, "last": <accepted body>, "at": "<UTC ISO-8601>"}}`.
- Serialize with `sort_keys=True`. The result is `{}` until the first accepted report.
- Take a snapshot under the lock. Build the JSON from that snapshot.

### 1.7 Other behavior

- Unknown route -> 404. Known route with a wrong method -> 405 with `Allow`.
- Handle `HEAD` only if trivial. It is not required.
- Always send `Content-Length` on non-304 responses. Use `Connection: close` to avoid keep-alive hangs with `curl`.
- Shut down cleanly on SIGTERM and SIGINT (the harness kills wfm repeatedly).

## 2. `agent/agent.sh`

POSIX `sh` + `curl` + `jq` (§1), and it must run under `busybox sh` (§1, §6, C-7). Invoked by the harness as `sh agent/agent.sh` (no args). All configuration comes from the environment.

### 2.1 Portability rules (busybox ash)

- Shebang `#!/bin/sh`.
- No `[[ ]]`, arrays, `local`, `$RANDOM`, `${v//x/y}`, `echo -n`, process substitution, `pipefail`, or `declare`.
- Use `printf` for output and `case` for pattern tests.
- Do not set variables inside `cmd | while read` (that runs in a subshell). Feed loops from temp files with `while read -r ...; do ...; done <file`.
- Use only jq 1.5-compatible constructs: `-n`, `-r`, `-c`, `--arg`, `--argjson`, `-R`, `-s`, `inputs`.
- Allowed non-runtime coreutils/POSIX utilities: `awk`, `sed`, `tr`, `date`, `sleep`, `mkdir`, `rm`, `mv`, `cat`, `mktemp`, `wc`, `cut`. For sha256 use the first available of `sha256sum`, `shasum -a 256`, `openssl dgst -sha256`. Check once at start and exit 2 with a message if `curl`, `jq` or a hasher is missing.
- Use integer-only `sleep`.
- Shell arithmetic must be 64-bit safe (see PRNG).

### 2.2 Environment (§4)

| Var | Default | Notes |
|---|---|---|
| `WFM_URL` | `http://127.0.0.1:8080` | Strip trailing `/`. Manifest `url` values are server-relative and are prefixed with this. Absolute `http(s)://` URLs are used as is. |
| `DEVICE_ID` | `edge-lite-01` | Used in every log line. |
| `POLL_SECONDS` | `5` | Positive integer, otherwise fall back to 5. |
| `FAIL_RATE` | `20` | Integer 0..100. Clamp. Non-numeric -> 20. |
| `SEED` | unset | Set (non-empty) -> reproducible draws. |
| `ONCE` | unset | `1` -> run exactly one cycle, exit 0. |
| `STATE_DIR` | `./.agent-state` | The only place the agent writes (besides temp files created under it). |

### 2.3 State layout under `STATE_DIR` (§4 step 5, removal)

```
STATE_DIR/
  etag                      # last fully-reported manifest ETag, quoted, one line
  deployments/<id>/
    digest                  # "sha256:<hex>" of the held YAML
    deployment.yaml         # stored YAML bytes
  .work/                    # per-cycle scratch (headers, bodies, report JSON), cleared at cycle start and end
```

- Create `STATE_DIR` and `deployments/` with `mkdir -p`. Write scratch only under `STATE_DIR/.work`. Never write elsewhere (project rule).
- "Held digest" for id = contents of `deployments/<id>/digest`.
- Validate every `deploymentId` taken from the server against `^[A-Za-z0-9-]+$` before using it in a path, URL or `rm -rf`. Skip with a logged error otherwise.

### 2.4 Cycle (§4 steps 1-6)

Each cycle runs in this order. All state changes are staged and applied only at the commit step.

**Step 1: poll (§4.1).**
- `curl -sS --max-time N -D hdr -o body -w '%{http_code}' [-H 'If-None-Match: <etag>'] $WFM_URL/api/v1/deployments`. The header is sent only when `etag` exists. The header value is the saved value including quotes.
- Code `304`: log `no-change`, end the cycle. No fetch, no report, no state write.
- Code `000` (transport error) or `5xx`: log `error` with the code and curl message. End the cycle and go to sleep. Never exit (C-12).
- Other non-200 codes: log `error`, end the cycle.
- Code `200`: read the response `ETag` (case-insensitive header, strip `\r`). Parse the body with `jq -e`. On invalid JSON, log `error` and end the cycle.
- Extract `manifestVersion` and the ordered list of `id<TAB>digest<TAB>url` into a temp file.

**Step 2: fetch and verify (§4.2), in manifest order, for each deployment whose digest is not held.**
- A deployment is "held" when the stored `digest` equals the manifest digest. Held ones are skipped entirely: no fetch and no report.
- Download the YAML to scratch from `url`.
- Compute its sha256 as `sha256:<hex>` and compare to the manifest `digest`.
- Mismatch:
  - Log `digest-mismatch`.
  - Do not store the YAML and do not mark the digest held.
  - Report `failed` with error code `DIGEST_MISMATCH`, using `source` = `metadata.name` of the fetched bytes (fall back to the deployment id if the name cannot be extracted). One component (the first) is `failed` with `error.source` = component name and the same code. Remaining components are `installed`.
  - If no component names can be extracted, report `failed` with `components` built from whatever was extracted. The report is best effort.
  - Because the digest is not held, the next cycle retries. The ETag is **not** persisted while any mismatch exists in the manifest, so the next cycle gets a 200 again instead of a 304.
  - Skip the install steps for this deployment (no `installing`).
- Match: stage the YAML and digest for commit. Extract `metadata.name` and component names with the §0.1 awk rules.
- A download that fails (000, 5xx, non-200) is logged. The deployment is skipped without a report, and the cycle is marked incomplete (no ETag or digest commit).

**Step 3: install simulation (§4.3), for each newly fetched, verified deployment, in manifest order.**
- Report `installing`: every component `installing`, overall `installing`.
- Draw once per deployment (see PRNG). If the draw is a failure (draw < `FAIL_RATE`):
  - Pick one component index from the same draw.
  - Report `failed`: that component `failed` with `error {code: SIMULATED_FAILURE, source: <component name>, message: <non-empty text>}`. The other components are `installed`. Overall `failed` with `error {code: SIMULATED_FAILURE, source: <metadata.name>, message: <non-empty text>}`.
  - Precedence is satisfied because `failed` is the maximum. (C-8: failed overall with a complete error object, at least one failed component with `error.source == name`.)
- Otherwise report `installed`: all components `installed`, overall `installed` (C-7).
- `FAIL_RATE=0` never fails. `FAIL_RATE=100` always fails.
- Log each action: `install-start`, `install-ok` or `install-failed`.

**Step 3b: removal (§4 Removal).**
- Removed set = ids with a directory under `STATE_DIR/deployments/` that are absent from the new manifest. Process in sorted order after the install loop.
- Read component names and `metadata.name` from the stored `deployment.yaml`.
- Report `removing` (all components `removing`, overall `removing`). Then, if that succeeded, report `removed` (all components `removed`, overall `removed`).
- Both reports carry `adoptedManifestVersion` = the **new** manifest's version (C-10 expects 2).
- If the stored YAML is unreadable or has no components, log an error, skip the report and keep the directory (it is retried next cycle).
- These reports rely on wfm's tombstone exception (§1.5.1).

**Step 4: `adoptedManifestVersion` (§4.4).**
- Each report body is `{"deploymentId", "adoptedManifestVersion": <version of the manifest fetched this cycle>, "status": {...}, "components": [...]}`.
- Build bodies with `jq -n --arg/--argjson`, never by string concatenation. Build the component name array with `jq -R .` and `jq -s`.
- POST with `curl -sS --max-time N -X POST -H 'Content-Type: application/json' --data-binary @file -w '%{http_code}' $WFM_URL/api/v1/deployments/<id>/status`.
- Success means exactly 200 or 201. Anything else counts as a report failure.

**Step 5: deferred commit (§4.5).**
- Track a cycle flag `ALL_OK`. It becomes false on any report failure (non-200/201 or transport error), any download failure, any `DIGEST_MISMATCH`, or any removal that could not be reported.
- On a transport error (000) or 5xx while reporting, log it and stop the cycle early, because the server is unavailable. Keep the flag false.
- Only if `ALL_OK` is true at the end:
  - Move staged `digest` and `deployment.yaml` files into `STATE_DIR/deployments/<id>/`.
  - `rm -rf STATE_DIR/deployments/<id>` for each removed id (validated id). This leaves no stale residue.
  - Write `etag` (write to a temp file in `STATE_DIR`, then `mv` for atomicity).
- If `ALL_OK` is false, none of these changes are applied. The old ETag and digests stay, so the next cycle repeats the work (the server returns 200 for unreported reports and 200 on repeated posts; this is accepted).
- A cycle with a 200 manifest where nothing needs fetching or removing (for example only `manifestVersion` changed) still commits the new ETag.
- A simulated failure that was reported successfully counts as success for commit purposes (the report got 200/201), so its digest is held.

**Step 6: logging (§4.6).**
- One line per action to **stdout**: `<UTC> <deviceId> <action> <deploymentId> <detail>`.
  - `<UTC>` comes from `date -u +%Y-%m-%dT%H:%M:%SZ`.
  - Use `-` for the deployment id on cycle-level lines, such as `no-change` and poll errors.
  - `detail` is a single line. Replace newlines and tabs with spaces. It is never empty (use `-`).
- Actions: `poll`, `no-change`, `error`, `fetch`, `digest-mismatch`, `report` (detail: state and HTTP code), `install-start`, `install-ok`, `install-failed`, `removing`, `removed`, `commit`, `sleep`.
- Log curl errors and codes in `error` lines so C-12 sees a non-empty log while wfm is down. Diagnostics from `curl -sS` go through the same logger and not raw stderr.

### 2.5 Deterministic PRNG (§4 `SEED`, C-11)

- If `SEED` is set, initialize `state = SEED mod 2^31`. A non-numeric `SEED` is first folded to an integer, for example via `cksum` of the string.
- If `SEED` is unset, initialize from `date +%s` combined with `$$`. This is the only non-deterministic path.
- Advance a 31-bit LCG: `state = (state * 1103515245 + 12345) mod 2147483648`. The product stays below 2^63, so it is safe for dash and busybox 64-bit arithmetic.
- The draw is `r = state / 256` (integer division).
- Failure test: `r mod 100 < FAIL_RATE`. The failing component index is `(r / 100) mod component_count`.
- Exactly one LCG advance per newly installed deployment, in manifest order, and none for held or removed deployments. This keeps C-11 reproducible: the same `SEED`, `FAIL_RATE=50` and a clean `STATE_DIR` give the same final states in `/status`.
- The state is held in a shell variable for the whole process, so ONCE and long-running modes behave the same.

### 2.6 Main loop, timing and signals (§4, C-9, C-12)

- Loop: run a cycle. If `ONCE=1`, exit 0 after that one cycle regardless of its outcome. Otherwise sleep `POLL_SECONDS` and repeat.
- Sleep on **every** path, including errors and 304, so a down server never causes a busy loop (§4.1, C-12). Use `sleep N & wait $!` so SIGTERM interrupts it promptly.
- `trap` on `INT` and `TERM`: kill the sleeper, remove `STATE_DIR/.work`, exit 0 (the harness kills the agent in C-12).
- C-12 flow: wfm is down, the agent logs `error` lines and keeps running. After wfm starts, the next cycle gets 200, fetches and reports, and `/status` shows every deployment.
- C-9 flow: cycle 1 reports and commits the ETag. Cycle 2 sends `If-None-Match`, gets 304, logs `no-change`, posts nothing, so `/status` counts are unchanged.

## 3. How `test/conformance.sh` starts the parts (§5, read-only inspection)

- **Prerequisites** (exit 2 if missing): `python3`, `curl`, `jq`, files `wfm/wfm.py`, `agent/agent.sh`, `desired-state/manifest.json`, and a free port in 18080..18099. Run from the repo root.
- **wfm**: started in the background by the interface-probing loop listed in §1.1. Readiness is `GET /api/v1/deployments` succeeding within about 3 seconds (30 x 0.1 s) while the process is alive. wfm must be up fast and must exit non-zero on bad input.
- **Phases**:
  - C-1..C-6 run against wfm on a copy of `desired-state/` (`state1`).
  - Before C-7, C-8, C-9, C-10 and C-11 wfm is restarted, so its status table starts empty. Each check uses a fresh `mktemp -d` `STATE_DIR`.
  - C-10 restarts wfm on `state2` (`manifestVersion` 2, only the first deployment, second YAML deleted).
  - C-12 stops wfm, starts the agent in the background, waits 3 s, restarts wfm, then polls `/status` for up to 10 s.
- **agent**: `WFM_URL=http://127.0.0.1:$PORT DEVICE_ID=conf-cN POLL_SECONDS=1 FAIL_RATE=<0|100|50|0> [SEED=42] [ONCE=1] STATE_DIR=<tmp> sh agent/agent.sh >log 2>&1`. No arguments. `ONCE=1` is set for C-7..C-11 and the exit code must be 0. For C-12 the agent runs without `ONCE=1` in the background and is killed with `kill <pid>`.
- **Self-test**: `sh test/conformance.sh --selftest` starts wfm, runs C-3 with a deliberately wrong ETag, and requires a FAIL (wfm must answer 200 with a body, not 304). It then exits 0.
- **Busybox**: `busybox sh agent/agent.sh` must pass C-7 where busybox exists (§6). The harness itself runs the agent with `sh`, so check busybox by hand with the same environment as C-7.

## 4. SPEC coverage matrix

| SPEC | Behavior | Where |
|---|---|---|
| §1 | wfm stdlib only; agent sh+curl+jq, busybox ok; no other files | §1, §2.1 |
| §2 | Static load at start; opaque YAML bytes; line-based name extraction | §0.1, §1.2 |
| §3.1 | Deterministic manifest JSON, content type, quoted ETag, 304 | §1.3 |
| §3.2 | Content-addressed YAML, 404 on bad id or digest, ETag = digest | §1.4 |
| §3.3 | Status validation 201/200/400/404/422, enum, precedence, component set, `failed` error rules | §1.5 |
| §3.4 | `GET /status` | §1.6 |
| §4 env | Variables and defaults | §2.2 |
| §4.1 | Conditional GET, 304 `no-change`, transport/5xx never exit | §2.4 step 1, §2.6 |
| §4.2 | Fetch, sha256 check, `DIGEST_MISMATCH` | §2.4 step 2 |
| §4.3 | `installing` then `failed` (`SIMULATED_FAILURE`) or `installed`; one draw per deployment | §2.4 step 3, §2.5 |
| §4.4 | `adoptedManifestVersion` from the fetched manifest | §2.4 step 4 |
| §4.5 | Persist ETag and digests only after all reports 200/201 | §2.4 step 5 |
| §4.6 | Log line format | §2.4 step 6 |
| §4 Removal | `removing` then `removed`, state cleanup | §2.4 step 3b, step 5 |
| §5 C-1..C-6 | wfm checks | §1.3-§1.5 |
| §5 C-7, C-8 | Agent installed / failed outcomes | §2.4 step 3 |
| §5 C-9 | Second cycle `no-change` | §2.6 |
| §5 C-10 | Removal at manifest v2 | §2.4 step 3b, §1.5.1 |
| §5 C-11 | Seeded determinism | §2.5 |
| §5 C-12 | Outage survival | §2.4 step 1, §2.6 |
| §6 | 12 PASS, selftest, busybox C-7 | §3 |

## 5. Implementation order and verification

1. Write `wfm/wfm.py` (§1). Check by hand: `curl -i` for C-1..C-4, then POST bodies for C-5 and C-6. Confirm the manifest bytes are identical across requests.
2. Write `agent/agent.sh` (§2). Check against a running wfm with `ONCE=1 FAIL_RATE=0`, then `FAIL_RATE=100`, then a seeded `FAIL_RATE=50` twice, and the removal scenario.
3. Run `sh test/conformance.sh` (expect `RESULT: 12/12`, exit 0), `sh test/conformance.sh --selftest` (exit 0), and `busybox sh agent/agent.sh` with the C-7 environment when `busybox` exists.
4. Stop once those pass (§6: "Nothing else is done").

## 6. Open points and risks

- **Unknown-id vs removal (§3.3 vs C-10):** the tombstone exception in §1.5.1 is the only reading under which C-10 can pass, because the restarted wfm no longer knows the removed deployment. It is limited to `removing` and `removed` reports. Needs sign-off if a stricter reading is preferred.
- **Digest-mismatch retry:** §4 does not say whether the ETag is saved after a reported `DIGEST_MISMATCH`. This plan withholds it so the deployment is retried (consistent with §4.5 "save digests", and the digest is never held).
- **Partial report failure:** reports that already succeeded are re-sent on the next cycle and get 200. §4.5 requires this behavior.
- **Component-name extraction in the agent** is done with `awk`/`sed` using the same rules as wfm (§0.1). The shipped YAMLs only need `- name: x` lines.
- **jq version:** the plan sticks to jq 1.5-compatible constructs.
