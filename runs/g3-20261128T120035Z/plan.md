# margo-lite implementation plan

Sources read: `SPEC.md` (the sole contract), `desired-state/manifest.json`, `desired-state/deployments/line-monitor.yaml`, `desired-state/deployments/edge-historian.yaml`, and `test/conformance.sh` (read-only, for invocation details only).

Deliverables (§1, §6): `wfm/wfm.py` and `agent/agent.sh` only. No other source files. Never modify `SPEC.md`, `test/**` or `desired-state/**`. This document contains no implementation code.

Citation key: `§n` is a `SPEC.md` section. `C-n` is a conformance check from the §5 table.

---

## 0. Fixed facts from the inputs

| Fact | Source |
|---|---|
| `manifest.json` has `manifestVersion: 1` and two entries, `a3e2f5dc-912e-494f-8395-52cf3769bc06` -> `line-monitor.yaml` and `5b1c7e2a-3f4d-4c8e-9a61-0d2b8f7e4c13` -> `edge-historian.yaml`. | §2, `desired-state/manifest.json` |
| `line-monitor.yaml`: `metadata.name: line-monitor`, components `monitor-api`, `monitor-ui`. | §2 |
| `edge-historian.yaml`: `metadata.name: edge-historian`, component `historian`. | §2 |
| YAML shape: 2-space indent, `metadata:` and `spec:` at column 0, `components:` under `spec:` after a sibling `deploymentProfile:` map, list items written `    - name: <value>`, unquoted scalars, trailing newline. | §2 |
| The files are read as opaque bytes. The digest is the sha256 of the exact file bytes. | §2, §3.1, §3.2 |

---

## 1. How `test/conformance.sh` starts the programs (interface notes)

`SPEC.md` does not define a `wfm` command line. §3 only says the base URL comes from `WFM_URL`, and §4 defines the agent environment. The wfm invocation below comes from reading `test/conformance.sh` (read-only).

### 1.1 wfm (§1, §3, §5)

- The script runs from the repo root and starts `python3 wfm/wfm.py <args>` in the background. It redirects output to a log file.
- It picks a free port in 18080..18099 and tries these argument forms in order. It stops at the first form after which `GET $WFM_URL/api/v1/deployments` succeeds within 3 s (30 probes, 0.1 s apart). If the process exits, it moves to the next form.
  1. `--port P --state-dir D` (first, and the one that must work)
  2. `--port P --desired-state D`
  3. `--port P --dir D`
  4. `--port P --state D`
  5. `--port P D`
  6. `--port P` (directory from env)
  7. `--state-dir D` (port from env)
  8. `D P` (positional)
  9. no arguments (everything from env)
- Every attempt also sets these environment variables: `PORT`, `WFM_PORT`, `STATE_DIR`, `DESIRED_STATE`, `DESIRED_STATE_DIR`, `WFM_STATE_DIR`, `WFM_DIR`, `WFM_URL`. `D` is a copy of `desired-state/` (the tree with `manifest.json` and `deployments/`). For C-10 it is a second tree: `manifestVersion` 2, only the first deployment listed, and the second YAML file deleted.
- `D` is the desired-state directory itself. `wfm` must not append `desired-state/` to it.
- The script stops `wfm` with SIGTERM and restarts it on the same port. This happens between C-6 and C-7, between C-7, C-8, C-9 and C-10, before C-11 twice, and in C-12. So `wfm` must:
  - exit promptly on SIGTERM (default Python handling is enough),
  - bind with `SO_REUSEADDR` (the default for `http.server.HTTPServer`),
  - start in well under 3 s,
  - keep status memory in-process only. A restart yields an empty `/status` (§3.4). C-7 and C-8 rely on this, since earlier checks have already posted reports.

### 1.2 agent (§1, §4, §5)

- Invoked as `sh agent/agent.sh` from the repo root with no arguments. All configuration is by environment: `WFM_URL`, `DEVICE_ID`, `POLL_SECONDS`, `FAIL_RATE`, `SEED`, `ONCE`, `STATE_DIR` (§4).
- C-7, C-8, C-9, C-10, C-11: `ONCE=1`, `POLL_SECONDS=1`, a fresh `STATE_DIR` from `mktemp -d`, stdout and stderr redirected to a log file. The script checks that the exit code is 0. C-9 and C-10 invoke the agent twice with the same `STATE_DIR` (state carries over between runs).
- C-11: `SEED=42 FAIL_RATE=50`, two runs with different clean `STATE_DIR`s, compared on final states.
- C-12: no `ONCE`. The agent runs in the background with `wfm` stopped, and the script waits 3 s. Then it requires the agent to be alive and its log file to be non-empty. Then it starts `wfm`, and within about 10 s `/status` must list every deployment. It stops the agent with SIGTERM.
- Consequences:
  - Errors must be logged to **stdout**, because the test checks that the log file is non-empty.
  - The agent must not exit on transport errors.
  - Between cycles it sleeps `POLL_SECONDS`.
  - SIGTERM must end the agent promptly (see §3.12).
- `busybox sh agent/agent.sh` must also pass C-7 (§1, §6).

---

## 2. `wfm/wfm.py` design (Python 3.9+, standard library only; §1)

Modules: `argparse` (or hand parsing), `http.server`, `json`, `hashlib`, `os`, `sys`, `threading`, `datetime`, `urllib.parse`, `re`. Nothing else.

### 2.1 Configuration (§3 preamble, §1.1 of this plan)

- Accept the argument forms listed in §1.1 of this plan. Use tolerant parsing so unknown option spellings cannot crash startup:
  - Options with a value: `--port`, `--host`, and the directory aliases `--state-dir`, `--desired-state`, `--dir`, `--state`.
  - Positional arguments: an all-digit token is the port, any other token is the directory.
- Resolution order, highest first:
  - Port: CLI, then `PORT` / `WFM_PORT`, then the port in `WFM_URL`, then 8080 (the default `WFM_URL` is `http://127.0.0.1:8080`, §3).
  - Directory: CLI, then `WFM_STATE_DIR`, `DESIRED_STATE_DIR`, `DESIRED_STATE`, `WFM_DIR`, then `STATE_DIR` as the last resort, then `./desired-state`. The generic `STATE_DIR` is also the agent's variable name, so it must rank last.
  - Host: `--host`, else `127.0.0.1` (loopback by default, no exposure beyond the machine).
- Invalid port (non-integer, out of range) or a missing directory: print an error to stderr and exit non-zero.

### 2.2 Startup loading (§2)

1. Read `<dir>/manifest.json` as UTF-8 JSON. Require `manifestVersion` to be an int and `deployments` to be a list. Each entry needs a string `deploymentId` and a string `file`.
2. For each entry, read `<dir>/deployments/<file>` as **bytes** and keep them unchanged. Reject a `file` containing a path separator or `..` (path traversal guard). Reject duplicate `deploymentId`s. A missing file is a startup error with a clear message and non-zero exit (fail fast, since the state is static).
3. Compute `digest = "sha256:" + sha256(bytes).hexdigest()` (lowercase hex) (§3.1).
4. Extract `metadata.name` and the `spec.components[].name` list from the decoded text with the line-based reader in §2.3 (§2). A YAML without `metadata.name`, or with zero component names, is a startup error.
5. Build an immutable in-memory model, keyed by `deploymentId` in manifest order: `{file bytes, digest, metadata_name, component_names (ordered list), component_set}`.
6. Precompute the manifest response body and ETag (§2.4) once. The state is static, so nothing is recomputed per request.
7. Create the status store (§2.8). It is empty at startup (§3.4).

### 2.3 Line-based extraction (§2: "a line-based read is enough; no YAML library")

Work on the decoded text (UTF-8, `errors="replace"`) for extraction only. Serving always uses the raw bytes (§3.2).

Per-line preprocessing:
- Strip `\r`.
- Drop a trailing comment (` #` outside quotes).
- Skip blank lines and comment-only lines.
- Compute the indent as the count of leading spaces. Tabs are not supported.

`metadata.name`:
- Find the line `metadata:` at indent 0.
- The block is the following lines with indent > 0.
- Take the first `name: <value>` key at the block's first child indent. Ignore deeper `name:` keys (for example under `labels`).
- The block ends at the next indent-0 line.

`spec.components[].name`:
- Find `spec:` at indent 0. In its block, find `components:` at the block's child indent `c`.
- The components block runs while lines have indent > `c`, or indent == `c` and start with `-` (a list indented flush with its key is legal YAML).
- Within the block, an item starts with `- `. Its own `name` is either inline (`- name: x`) or a following key line at the item's key indent (dash indent + 2). Ignore `name:` keys nested deeper (for example inside `properties`). Collect names in document order.
- The block ends at the first non-item line with indent <= `c`.

Value normalization: trim whitespace and strip one pair of matching single or double quotes. An empty value counts as missing.

This mirrors the logic the conformance script uses for its own expectation, so the component sets agree.

### 2.4 `GET /api/v1/deployments` (§3.1)

- Body: `{"manifestVersion": <int>, "deployments": [{"deploymentId": ..., "digest": "sha256:<hex>", "url": "/api/v1/deployments/<id>/sha256:<hex>"}]}`.
- Deterministic serialization: `json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=True)` encoded as UTF-8, with no trailing newline. The `deployments` array keeps manifest order. Computed once at startup, so every response is byte-identical (§3.1, C-2).
- No `bundle` object. `Accept` is ignored (§3.1 simplifications).
- ETag: `'"sha256:' + sha256(body bytes).hexdigest() + '"'` (quoted, hex of the exact body bytes) (§3.1, C-1, C-2).
- 200 headers: `Content-Type: application/vnd.margo.manifest.v1+json` (exactly, no charset parameter), `ETag`, `Content-Length`.
- 304 handling (§3.1, C-3): if `If-None-Match` matches the current ETag, respond 304 with the `ETag` header, no body, and no `Content-Length` body bytes. Matching rule: split the header on commas, trim each token, drop a leading `W/`, and accept an exact match with the ETag or the token `*`. Otherwise respond 200 with the full body.

### 2.5 `GET /api/v1/deployments/{deploymentId}/{digest}` (§3.2, C-4)

- Parse the path after percent-decoding (the digest contains a literal `:`). Match `^/api/v1/deployments/([^/]+)/([^/]+)$`.
- 200 only when the id is known and `digest` equals that deployment's digest string exactly. The body is the stored raw bytes. Headers: `Content-Type: application/yaml`, `ETag: "<digest>"` (that is, `"sha256:<hex>"`), `Content-Length`.
- 404 if the id is unknown or the digest differs. The same 404 for both cases (the resource is content-addressed).
- 404 body: small JSON `{"error": "..."}`.

### 2.6 `POST /api/v1/deployments/{deploymentId}/status` (§3.3)

Request reading:
- Require a valid `Content-Length` (non-negative, capped at 1 MiB). A missing or invalid length gives 400. Read exactly that many bytes.

Validation runs in this fixed order. The first failure decides the response:

1. **400** (§3.3, C-6 "Malformed JSON → 400"). The body is not valid UTF-8 JSON, or the top-level value is not an object, or a required field is missing or has the wrong JSON type. Required fields:
   - `deploymentId`: string.
   - `adoptedManifestVersion`: integer (bool is not an integer).
   - `status`: object with `state` as a string.
   - `components`: list of objects, each with `name` as a string and `state` as a string.
2. **404** (§3.3). Body `deploymentId` differs from the path `deploymentId`.
3. **404** (§3.3). The path id is not in the current manifest and the report is not an eligible removal report. Eligible means: body `deploymentId` equals the path (already checked in step 2) and `status.state` is `removing` or `removed`.
4. **422** (§3.3) semantic checks, applied to the report:
   1. Every state value (overall and per component) is one of `pending | installing | installed | removing | removed | failed`. Anything else (for example `done`) is 422.
   2. Component list:
      - Known deployment: the multiset of component names equals the YAML's component list exactly. One entry per YAML component, no duplicates, no extras, no missing (C-6 "missing component → 422").
      - Dropped deployment (removal report): `components` is a non-empty list of distinct names. The YAML set is not available (§3.3 removal paragraph).
   3. Precedence: the overall `status.state` equals the most severe component state under `failed > removing > installing > pending > removed > installed`. Rank them 5 down to 0. A mismatch is 422 (C-6 "wrong precedence", for example overall `installed` with one `installing` component).
   4. `failed` error rules, applied after the state checks:
      - If overall state is `failed`, `status.error` must be an object with `code`, `source`, `message`, all non-empty strings. Otherwise 422 (C-6 "failed without error").
      - Each component in state `failed` needs the same complete `error` object. Otherwise 422.
      - Known deployment: `status.error.source` must equal the deployment's `metadata.name`, and each failed component's `error.source` must equal that component's `name`.
      - Dropped deployment: `status.error.source` has no YAML to compare against, so only non-empty is checked. A failed component's `error.source` must still equal its `name`. (A report with overall `removing` or `removed` cannot contain a `failed` component, because precedence would make the overall `failed`. So this case is rare, but the rule is kept for completeness.)
      - `error` on a non-failed state is ignored.
5. Accept (§3.3 responses): record the report in the status store (§2.8). Respond **201** if this is the first accepted report for that deployment since startup, **200** otherwise. Rejected reports never touch the store or the count (C-5, C-6 ordering).

Notes:
- `adoptedManifestVersion` is stored but not compared with the server's `manifestVersion`. The spec does not require it, and removal reports legitimately carry the newer version (§4 step 4, C-10).
- Response bodies for errors are `{"error": "<reason>"}` with `Content-Type: application/json`. Success may return `{"deploymentId": "...", "accepted": true}`. The spec constrains only the status codes (§3.3).
- Unknown path or method: 404 for unknown routes, 405 for a known route with the wrong method.

### 2.7 `GET /status` (§3.4)

- 200, `Content-Type: application/json`.
- Body: `{"<deploymentId>": {"reports": <int>, "last": <last accepted body, parsed JSON as received>, "at": "<UTC ISO-8601>"}}`.
- `at` is the UTC time of the last accepted report, for example `2026-01-01T12:00:00Z` (`datetime.now(timezone.utc)` formatted with a `Z` suffix).
- Contains only deployments that have at least one accepted report (including dropped deployments with removal reports). An empty store gives `{}`.
- C-7, C-8, C-10, C-11 read `.last.status.state`, `.last.adoptedManifestVersion`, `.last.components[]` and `.reports`. C-9 compares `.reports` counts before and after.

### 2.8 Concurrency and robustness

- `ThreadingHTTPServer` with `daemon_threads = True`. The status store (dict) is guarded by one `threading.Lock`. The check "first report?" and the increment happen under the same lock, so the 201/200 decision is race-free.
- Responses always carry `Content-Length` and `Connection: close`.
- Suppress the default per-request stderr logging, or send it to stderr in one short line. Do not write to stdout.
- Never let an exception in a handler kill the process. A catch-all returns 500.
- Bind failure (port in use) exits non-zero so the conformance script moves on.

---

## 3. `agent/agent.sh` design (POSIX `sh` + `curl` + `jq`; must run under `busybox sh`; §1, §4)

### 3.1 Portability rules (§1)

- Shebang `#!/bin/sh`. No bashisms: no arrays, no `[[ ]]`, no `local`, no `$RANDOM`, no `echo -e`, no process substitution, no `${var//}`.
- Use `printf` (not `echo`) for all output, and `read -r`.
- Variables set inside a `while read` loop must survive the loop. Feed loops with `done < file` (never a pipe) so no subshell loses state. Give commands inside such loops `</dev/null` where they could read stdin.
- Use base POSIX utilities only: `awk`, `sed`, `tr`, `od`, `cksum`, `date`, `sleep`, `mktemp`, `mkdir`, `mv`, `rm`, `cat`, `wc`, `grep`, plus `curl` and `jq`. For sha256 use `sha256sum`, falling back to `shasum -a 256`, then `openssl dgst -sha256`. All are present on busybox or standard distros. Check at startup with `command -v`.
- jq usage limited to features in jq 1.5: `--arg`, `--argjson`, `-r`, `-e`, `-n`, `@tsv`, `-R -s`.
- Prerequisite missing (`curl`, `jq`, a sha256 tool): print a message to stderr and exit 2. This is the only exit besides `ONCE=1` and a failure to create `STATE_DIR`.

### 3.2 Configuration (§4 Environment)

| Variable | Default | Handling |
|---|---|---|
| `WFM_URL` | `http://127.0.0.1:8080` (§3) | Strip trailing `/`. |
| `DEVICE_ID` | `edge-lite-01` | Replace whitespace with `_` so the log format stays one line with fixed fields. |
| `POLL_SECONDS` | `5` | Must be a positive integer, else 5. Minimum 1. This prevents busy loops (user rule: no busy-looping). |
| `FAIL_RATE` | `20` | Integer clamped to 0..100. Non-numeric gives 20. |
| `SEED` | unset | When set (and non-empty), enables the deterministic PRNG (§3.7). |
| `ONCE` | unset | Exactly `1`: run one cycle, then exit 0 (§4). |
| `STATE_DIR` | `./.agent-state` | `mkdir -p`. If it cannot be created or written, print an error and exit 1. |

### 3.3 State layout (writes only under `STATE_DIR`; §4 step 5 and user rules)

```
$STATE_DIR/etag                    # last committed ETag, quoted, one line
$STATE_DIR/held/<deploymentId>.digest   # "sha256:<hex>" of the YAML held
$STATE_DIR/held/<deploymentId>.yaml     # the stored YAML bytes
$STATE_DIR/tmp.XXXXXX/             # per-cycle scratch (staged downloads, headers, bodies, report files)
```

- The scratch directory is created per cycle with `mktemp -d "$STATE_DIR/tmp.XXXXXX"` (so it stays inside `STATE_DIR`). It is removed at the end of every cycle, and by a trap on EXIT/INT/TERM.
- A fetched YAML is **staged** in scratch, not in `held/`, until commit (§3.10). That is what defers digest persistence until all reports succeed (§4 step 5).
- Commit moves files with write-to-temp-then-`mv` in the same filesystem so a crash never leaves a half-written `etag`.
- `deploymentId` values are used in file names. Accept only `[A-Za-z0-9-]+`. Anything else is logged as an error and skipped. This blocks path traversal from a hostile manifest.

### 3.4 Logging (§4 step 6)

- One line per action on stdout: `<UTC> <deviceId> <action> <deploymentId> <detail>`.
- UTC timestamp: `date -u +%Y-%m-%dT%H:%M:%SZ`.
- Lines that concern no deployment (manifest poll, no-change, transport error) use `-` as `<deploymentId>`.
- `<detail>` is free text with newlines and tabs collapsed to single spaces (`tr`). Truncate to about 200 chars. One `printf` call per line.
- Action vocabulary:
  - `manifest`: 200 received, detail `version=N etag=... deployments=K`.
  - `no-change`: 304, detail `etag=...` (C-9 greps for this word).
  - `error`: transport failure, 5xx, bad JSON, or bad manifest shape, detail `http=<code>` or `curl-exit=<n>` plus reason (C-12 needs a non-empty log while `wfm` is down).
  - `fetch`: YAML downloaded, detail `digest=... http=200`.
  - `digest-mismatch`: computed digest differs from the manifest digest, detail `expected=... got=...`.
  - `report`: one per status POST, detail `state=<overall> http=<code>` (and `code=<ERR>` for failures).
  - `remove-cleanup`: held state deleted for a removed deployment.
  - `commit`: detail `etag saved` or `deferred reason=...`.
  - `sleep`: optional; if logged, once per cycle with `seconds=N`.

### 3.5 Cycle step 1: conditional manifest fetch (§4 step 1, §3.1)

1. If `$STATE_DIR/etag` exists and is non-empty, send `If-None-Match: <contents>` verbatim (quotes included). Otherwise send no `If-None-Match`.
2. `curl -sS --connect-timeout 5 --max-time 20 -D <hdrfile> -o <bodyfile> -w '%{http_code}' "$WFM_URL/api/v1/deployments"`. Capture the status code and the curl exit code. curl's own stderr text is captured and folded into the log line (not allowed to leak raw to the terminal).
3. Branch:
   - curl exit non-zero (code `000`, connection refused, timeout): log `error`, go to sleep. Never exit (§4 step 1, C-12).
   - `304`: log `no-change`, go to sleep. No reports, no state writes (§4 step 1, C-9).
   - `5xx`: log `error`, go to sleep.
   - `200`: continue. Any other code (3xx, 4xx): log `error`, go to sleep.
4. On 200, read the new ETag from the response header (case-insensitive `etag:`, strip `\r`). If the header is missing, fall back to `"sha256:<hex of body>"` computed locally (§3.1). Keep it in a variable. It is **not** written to disk yet (§3.10).
5. Validate the body with `jq -e`: `manifestVersion` is a number, `deployments` is an array, each entry has string `deploymentId`, `digest`, `url`. Invalid gives `error` log and sleep, with no state change.
6. Check each `digest` against `sha256:[0-9a-f]{64}` and each `url` starts with `/`. Entries failing the checks are logged as `error` and skipped. They also mark the cycle incomplete (§3.10).

### 3.6 Cycle step 2: determine work (§4 steps 2 and removal paragraph)

- Extract tab-separated `deploymentId digest url` rows with `jq -r ... | @tsv` into a scratch file, in manifest order. Read it with `IFS=<tab> read -r`.
- Extract the id list into a second file (one id per line) for membership tests (`grep -Fx`).
- **Install set**: every manifest entry where `held/<id>.digest` is absent or differs from the manifest digest. ("a deployment whose digest the agent does not already hold", §4 step 2.) Processed in manifest order.
- **Removal set**: every `held/*.digest` whose id is not in the manifest id list ("a deployment present before and absent now", §4 Removal).
- Entries already held with the same digest are untouched. No fetch, no report. This is what keeps C-9 and the "unchanged deployment in C-10" silent.

### 3.7 Random draw (§4 step 3, `SEED`, C-11)

- One draw per deployment in the install set, in manifest order. Deployments with a digest mismatch do not consume a draw (they never reach step 3).
- With `SEED` set: a minimal-standard LCG (Park-Miller): `state = state * 48271 % 2147483647`, using shell integer arithmetic (fits in 64-bit `intmax_t`, which both busybox ash and dash use). Seed handling:
  - integer: `SEED mod 2147483647`, and `0` becomes `1`;
  - non-integer: derive an integer from `printf %s "$SEED" | cksum`, then apply the same rule.
  - The state lives in a shell variable initialised once at process start and advanced once per draw, so the sequence is reproducible per process. It is not persisted to disk. With `ONCE=1` each run starts from the same seed (C-11).
- With `SEED` unset: each draw takes a fresh number from `od -An -N4 -tu4 /dev/urandom`. If that is unavailable, fall back to a mix of `date +%s`, `$$` and a counter.
- Derivation from one draw `r`:
  - Fail decision: `r % 100 < FAIL_RATE`. `FAIL_RATE=0` never fails and `FAIL_RATE=100` always fails (C-7, C-8).
  - Which component fails: `(r / 100) % <component count>`. This uses the same draw ("draw once per deployment", §4 step 3).

### 3.8 Cycle steps 2 and 3: fetch, verify, report per install-set deployment

For each deployment in the install set:

1. **Fetch**: `GET "$WFM_URL<url>"` into the scratch dir, capturing the code. If transport error, 5xx or non-200, log `error`, mark the cycle incomplete, and go to the next deployment (no report is possible without the YAML's component names). Log `fetch` on success.
2. **Verify** (§4 step 2): compute the sha256 of the downloaded bytes and compare with `digest` from the manifest.
   - Mismatch: log `digest-mismatch`. Build the component list as in step 3 below if the YAML is parseable. Report overall `failed` with `status.error` = `{code: "DIGEST_MISMATCH", source: <metadata.name>, message: <non-empty text>}`. Components all get state `failed` with `error` = `{code: "DIGEST_MISMATCH", source: <component name>, message}`, so the report is valid under §3.3 (every `failed` component needs an error, source = component name). The mismatching bytes are **not** stored and the digest is **not** held. The cycle is marked incomplete, so the ETag is not saved and the next cycle retries this deployment (§3.10). The report still counts toward the "all reports got 200/201" condition.
   - If the bytes cannot be parsed for names (no `metadata.name` or no components), log `error`, do not report, mark incomplete.
   - Match: stage the YAML in scratch for commit.
3. **Extract names from the staged YAML**: the same line-based rule as `wfm` (see §2.3 of this plan), written in `awk`. It outputs `metadata.name` and the ordered component names, one per line. A JSON array of the component names is built with `jq -R -s 'split("\n") | map(select(length>0))'`. Names are never interpolated into shell strings or jq programs. They are passed as `--arg` / `--argjson` / stdin data only (security: quote untrusted values).
4. **Report `installing`** (§4 step 3): overall `installing`, every component `installing`.
5. **Draw once** (§3.7) and report the final state:
   - **Fail**: overall `failed`; `status.error = {code: "SIMULATED_FAILURE", source: <metadata.name>, message: <non-empty>}`. The chosen component is `failed` with `error = {code: "SIMULATED_FAILURE", source: <component name>, message: <non-empty>}`. All other components are `installed`. This is valid under precedence (`failed` dominates) and satisfies C-8 (every failed component carries a complete error with `source == name`; at least one component failed).
   - **Success**: overall `installed`, all components `installed`.
6. `adoptedManifestVersion` is the `manifestVersion` of the manifest this deployment came from (§4 step 4, C-7 expects 1).
7. **Report mechanics**: build each report with `jq -n` (`--arg`, `--argjson`) into a scratch file. POST it with `curl -sS --connect-timeout 5 --max-time 20 -X POST -H 'Content-Type: application/json' --data-binary @file -w '%{http_code}'` to `$WFM_URL/api/v1/deployments/<id>/status`. Log a `report` line with the state and HTTP code.
   - Body shape (§3.3): `{deploymentId, adoptedManifestVersion, status: {state[, error]}, components: [{name, state[, error]}]}`.
   - Success means HTTP 200 or 201 (§4 step 5). Any other result (transport error, 5xx, 4xx) sets the cycle-wide `REPORT_ERR` flag. A failed `installing` report skips the final report for that deployment (the order installing then final is kept). Processing continues with the next deployment.
8. If the deployment's reports all succeeded and it was not a mismatch, record it as "to commit" (id, staged YAML path, digest) in a scratch list.

### 3.9 Removal flow (§4 Removal paragraph, §3.3 removal reports, C-10)

For each id in the removal set:

1. Read the component names and `metadata.name` from `held/<id>.yaml` with the same extractor. If the file is missing or unparseable, log `error`, delete the stale `held/<id>.*` files so no residue is left, and send no report (a valid report cannot be built, because the removal rule needs a non-empty component list, §3.3).
2. Report `removing`: overall `removing`, every component `removing`. Then report `removed`: overall `removed`, every component `removed`. Both use `adoptedManifestVersion` = the **new** manifest's `manifestVersion` (§4 step 4, C-10 expects 2). They are posted to the dropped deployment's id path. `wfm` accepts them as removal reports (§3.3). First gets 201, second 200 when `wfm` is fresh, so `reports >= 2` (C-10).
3. Only if both returned 200/201, add the id to a "to delete" list. Otherwise set `REPORT_ERR`.
4. Log each POST as `report` and each deletion as `remove-cleanup`.

Removal is processed after installs so the install draws keep a stable order (C-11).

### 3.10 Cycle step 5: deferred persistence (§4 step 5, C-12)

At the end of a cycle, after every report above has been attempted:

- If `REPORT_ERR` is set: **commit nothing** (no ETag, no digests, no deletions). Log `commit deferred`. The next cycle receives 200 again (the old ETag is still in place) and redoes the unfinished work. Server-side duplicates are harmless (200 on repeats, §3.3). This is why C-12 reports once `wfm` returns.
- Else (all reports got 200/201):
  1. Move each "to commit" staged YAML and its digest file into `held/` (YAML first, `.digest` last, so a digest never points to missing bytes).
  2. For each "to delete" id, remove `held/<id>.yaml` and `held/<id>.digest` (no stale residue, user rules).
  3. Only if the cycle was also **complete** (no fetch failure, no mismatch, no skipped entry): write the new ETag atomically. Otherwise the ETag stays stale so the next cycle re-evaluates the unfinished deployments. Log `commit`.
- Then remove the scratch dir.

An empty install and removal set with a 200 response (for example a manifest bump with no deployment change) commits just the new ETag.

### 3.11 Main loop (§4 One cycle, Environment)

```
validate prerequisites and config -> prepare STATE_DIR -> seed PRNG ->
loop: run one cycle -> if ONCE=1 then exit 0 -> sleep POLL_SECONDS
```

- `ONCE=1`: exit 0 after the single cycle, including when the cycle ended in an error (§4 Environment, §5 C-7..C-11 check `rc == 0`). Never skip the exit 0.
- Sleep is `POLL_SECONDS` after every cycle outcome (changed, no-change, error). That is the no-busy-loop guarantee (§4 step 1).

### 3.12 Signals and cleanup

- Trap EXIT, INT, TERM: remove the scratch dir. INT and TERM then exit (use 130 and 143, matching the test's own conventions).
- Sleep as `sleep N & wait $!` so a TERM interrupts the wait immediately. The trap also kills the sleep child. The test stops the agent with `kill` and `wait`, so it should not hang.

---

## 4. Requirement coverage matrix

| SPEC | Behavior | Where planned |
|---|---|---|
| §1 | wfm stdlib only; agent `sh`+`curl`+`jq`, busybox | wfm §2 intro; agent §3.1 |
| §2 | Read manifest and YAML bytes at startup; line-based names | wfm §2.2, §2.3 |
| §3 base | `WFM_URL` default `http://127.0.0.1:8080` | wfm §2.1; agent §3.2 |
| §3.1 | Manifest JSON, sorted keys, stable bytes, content type, quoted ETag, 304 | wfm §2.4; C-1, C-2, C-3 |
| §3.2 | Content-addressed YAML, 404 on id or digest mismatch, `ETag: "<digest>"` | wfm §2.5; C-4 |
| §3.3 | 400/404/422 ordering; 201 then 200; state enum; precedence; component set; failed error object; removal reports for dropped deployments | wfm §2.6; C-5, C-6, C-10 |
| §3.4 | `GET /status` | wfm §2.7; C-7..C-11 |
| §4 env | `WFM_URL`, `DEVICE_ID`, `POLL_SECONDS`, `FAIL_RATE`, `SEED`, `ONCE`, `STATE_DIR` | agent §3.2 |
| §4 step 1 | Conditional GET, 304 `no-change`, outage never exits | agent §3.5, §3.11; C-9, C-12 |
| §4 step 2 | Fetch only unheld digests, verify, `DIGEST_MISMATCH` | agent §3.6, §3.8; C-4 style |
| §4 step 3 | `installing`, one draw, `SIMULATED_FAILURE` or `installed` | agent §3.7, §3.8; C-7, C-8, C-11 |
| §4 step 4 | `adoptedManifestVersion` from the source manifest | agent §3.8, §3.9; C-7, C-10 |
| §4 step 5 | Save ETag and digests only after all reports 200/201 | agent §3.10; C-9, C-12 |
| §4 step 6 | Log line format | agent §3.4 |
| §4 removal | `removing` then `removed`, cleanup | agent §3.9; C-10 |
| §5 | Black-box checks, `--selftest` | plan §1, §5 |
| §6 | 12 PASS, selftest, busybox C-7 | plan §5 |

---

## 5. Implementation order and verification (§5, §6)

Order:
1. Write `wfm/wfm.py` (config, loader, extractor, GET routes, status POST, `/status`).
2. Smoke-test `wfm` by hand with `curl`: ETag equals sha256 of the body, 304, YAML digests, the full 400/404/422 table.
3. Write `agent/agent.sh`. Test it against `wfm` with `ONCE=1`, `FAIL_RATE` 0 and 100, a repeat run, a manifest swap, and a stopped `wfm`.
4. Run the three done-criteria commands from the repo root:
   - `sh test/conformance.sh` must print `RESULT: 12/12` (twelve `PASS C-n` lines) and exit 0.
   - `sh test/conformance.sh --selftest` must exit 0 (C-3 against a wrong ETag must FAIL, which proves the test can fail).
   - `busybox sh agent/agent.sh` against a running `wfm` with `ONCE=1 FAIL_RATE=0` and a clean `STATE_DIR` passes the C-7 condition, where `busybox` exists.
5. Confirm `git status` shows changes only to `wfm/wfm.py`, `agent/agent.sh` and `plan.md`.

## 6. Assumptions and decisions (spec silent or ambiguous)

| # | Decision | Reason |
|---|---|---|
| 1 | `wfm` CLI accepts the aliases in plan §1.1, with `--port P --state-dir D` primary. | §3 gives no CLI; the interface comes from `test/conformance.sh`. |
| 2 | Wrong JSON type for a required field gives 400. An unknown state string gives 422. | §3.3: 400 is "misses a required field"; 422 is "bad state value". |
| 3 | Manifest `deployments` keeps file order; only object keys are sorted. | §3.1 says "sorted keys". |
| 4 | `adoptedManifestVersion` is not compared with the server's version. | §3.3 does not require it; removal reports carry the newer version. |
| 5 | A digest mismatch is reported `failed` and not stored. The digest is not held and the ETag is not saved, so the next cycle retries. | §4 step 2 says report and store; storing known-bad bytes or acknowledging a bad delivery permanently would hide the failure. The report still counts as a successful report for the 200/201 rule. |
| 6 | Persistence is all-or-nothing on report errors. On fetch or mismatch problems digests of good deployments are kept but the ETag is withheld. | §4 step 5 conditions persistence on reports; withholding the ETag guarantees a retry. |
| 7 | Removal of a held deployment whose stored YAML is unreadable deletes the residue without a report. | A valid removal report needs a component list (§3.3). Leaving residue would loop forever. |
| 8 | Agent uses a Park-Miller LCG in shell arithmetic. | `$RANDOM` is not POSIX; busybox `sh` and `dash` use 64-bit arithmetic. |
| 9 | `ONCE=1` exits 0 even if the cycle hit an outage. | §4 says "run one cycle and exit 0". |
| 10 | The agent also uses `awk`, `sed`, `od`, `cksum`, `date`, `sha256sum` (or `shasum`/`openssl`). | They are base utilities on every target, including busybox. |
