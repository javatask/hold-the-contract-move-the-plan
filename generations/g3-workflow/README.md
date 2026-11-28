# margo-lite — Generation 3 (G3): Kiro CLI 3.x Workflows

Author: Andrii Melashchenko  
Licence: Apache-2.0

## What this generation is

Generation 3 (`g3`) builds `margo-lite` using Kiro Workflows on the Kiro CLI 3.x V3 agent harness. Instead of a single unconstrained session, work is declared in `.kiro/workflows/margo-lite.workflow.json` and executed across five V3 Markdown custom agents under `.kiro/agents/`, backed by always-on steering in `.kiro/steering/margo-lite.md` and standalone hooks in `.kiro/hooks/`.

The workflow structure is:

1. `plan` (`margo-architect`): reads `SPEC.md` and `desired-state/`, writes `plan.md` citing SPEC section IDs, and writes no implementation code.
2. `build-loop` (`repeat`, up to 3 iterations, `onMaxIterations: "pause"`, stopping when `.kiro/workflow-output/status.json` has `$.approved == true`):
   - `implement` (`margo-coder`): implements `wfm/wfm.py` and `agent/agent.sh` from `plan.md`, runs `sh test/conformance.sh`, and writes the output to `.kiro/workflow-output/test.txt`.
   - `reviews` (`parallel`, `joinPolicy: "all"`):
     - `review-embedded` (`margo-embedded-reviewer`): read-only review of `agent/agent.sh` for flash/IO writes under `STATE_DIR`, absence of busy loops and unbounded logs, POSIX/`busybox sh` portability, and idempotent removal.
     - `review-cloud` (`margo-cloud-reviewer`): read-only review of `wfm/wfm.py` for HTTP semantics in `SPEC.md` §3 (ETag stability, status codes, state precedence, and payload validation).
   - `aggregate` (`margo-aggregator`): reads both reviews and `.kiro/workflow-output/test.txt`, then writes `.kiro/workflow-output/status.json` (`{"approved": true|false, "reasons": [...]}`). Approves only when `test.txt` shows `RESULT: 12/12` and neither reviewer reports a blocking finding.
3. `validate` (`margo-aggregator`): checks `wfm/wfm.py` and `agent/agent.sh` directly against `SPEC.md` (not `plan.md`) and reports results without modifying code.

Kiro builds only `wfm/wfm.py` (Python 3.9+ standard library only) and `agent/agent.sh` (POSIX `sh` + `curl` + `jq`, compatible with `busybox sh`). Done means `sh test/conformance.sh` prints `RESULT: 12/12` and exits 0, `sh test/conformance.sh --selftest` exits 0, and `busybox sh agent/agent.sh` passes check C-7 where `busybox` is installed.

## Target Kiro version range

- Kiro CLI 3.x with the V3 agent harness (`--v3`), documented against CLI 3.6.x.
- Relevant version floors from Kiro CLI documentation:
  - CLI 2.27.1+: V3 non-interactive runs load workspace and agent hooks.
  - CLI 2.33+: `--trust-all-tools` answers the workflow plan-approval prompt with a one-time Allow.
  - CLI 3.1.0+: `/usage` includes credits used by the current session.

## Prerequisites

- Kiro CLI 3.x installed and authenticated (`kiro-cli login`, or `KIRO_API_KEY` set for headless authentication).
- Python 3.9+ (`python3`).
- POSIX `sh`, `curl`, `jq`.
- Optional: `busybox` (for verifying `busybox sh` execution of `agent/agent.sh`).

### Required one-time setup: enable Workflows

Kiro Workflows are disabled by default. Before running this generation:

1. Enable `chat.enableWorkflows` (for example via `/settings features` in Kiro CLI, setting `chat.enableWorkflows` to `true`).
2. Restart Kiro CLI so the setting takes effect.

Notes on execution constraints:

- Workflows do not run in `/autonomous` mode.
- Local headless runs default to V2 unless `--v3` is passed (or another V3-selecting flag is used). Always pass `--v3`.
- Before launching a recipe for the first time, you can ask Kiro interactively to run `validate_workflow` on `.kiro/workflows/margo-lite.workflow.json`.

## Headless run command

Run the workflow through the measurement wrapper from the repository root:

```sh
KIRO_HEADLESS_WORKFLOW_TIMEOUT_SECS=3600 sh tools/measure.sh g3 -- kiro-cli chat --v3 --no-interactive --trust-all-tools "Run the margo-lite workflow"
```

### Plan approval, credits, and version verification notes

- **Plan approval**: Kiro displays a workflow plan-approval prompt before running steps. With `--trust-all-tools`, Kiro CLI 2.33+ answers this prompt with a one-time Allow and saves no persistent rule. If you omit `--trust-all-tools` in headless mode, approval requests are denied; verify on your Kiro version.
- **Headless workflow trigger**: There is no documented CLI flag dedicated to starting a workflow recipe directly; the natural-language instruction above is the documented headless form. Verify on your Kiro version that the instruction resolves `.kiro/workflows/margo-lite.workflow.json` as expected.
- **Credits and `/usage`**: In interactive sessions, credits per step are visible in the interactive status line. Headless `stream-json` credit reporting is not documented. Capture session credit usage immediately after the run with `/usage` (for example, test `kiro-cli chat --v3 --no-interactive --resume "/usage"` — verify on your Kiro version).
- **Hook stdin JSON shapes**: `.kiro/hooks/protect-oracle.sh` (`PreToolUse`) and `.kiro/hooks/record-subagent.json` (`SubagentStop`) parse tool path and agent name fields from hook stdin JSON with safe fallbacks. Verify the exact stdin JSON field names on your Kiro version.

## What is measured

- Wall-clock run duration and exit code recorded by `tools/measure.sh g3`.
- Conformance outcome from `sh test/conformance.sh` (`RESULT: 12/12` and exit 0) and `sh test/conformance.sh --selftest` (exit 0).
- Optional `busybox sh` check on `agent/agent.sh` (C-7) when `busybox` is present.
- Generated deliverables (`wfm/wfm.py`, `agent/agent.sh`) and verification that `SPEC.md`, `test/**`, and `desired-state/**` remain unmodified.
- Workflow artifacts in `.kiro/workflow-output/` (`test.txt`, `status.json`, and `subagents.log` written by the `SubagentStop` hook).
- Credit consumption captured via `/usage` after the run.

## Repository configuration layout

- `.kiro/workflows/margo-lite.workflow.json` — Workflow recipe (`plan` -> `build-loop` -> `validate`).
- `.kiro/agents/margo-architect.md` — Planning agent (writes `plan.md` only).
- `.kiro/agents/margo-coder.md` — Implementation agent (writes `wfm/**`, `agent/**`, `plan.md`, `.kiro/workflow-output/**`).
- `.kiro/agents/margo-embedded-reviewer.md` — Read-only reviewer for `agent/agent.sh`.
- `.kiro/agents/margo-cloud-reviewer.md` — Read-only reviewer for `wfm/wfm.py`.
- `.kiro/agents/margo-aggregator.md` — Aggregator and final validator (writes only `.kiro/workflow-output/**`).
- `.kiro/steering/margo-lite.md` — Always-on project constraints (loaded explicitly by each custom agent via `resources`).
- `.kiro/hooks/protect-oracle.json` and `.kiro/hooks/protect-oracle.sh` — `PreToolUse` hook blocking writes to `SPEC.md`, `test/*`, and `desired-state/*`.
- `.kiro/hooks/record-subagent.json` — `SubagentStop` hook appending UTC timestamps and agent names to `.kiro/workflow-output/subagents.log`.

## What stays human

- **The contract (`SPEC.md` and `desired-state/`)**: Humans define the protocol subset, constraints, and sample desired state. Every custom agent denies `fs_write` on these paths, and `.kiro/hooks/protect-oracle.json` reinforces the block at tool-call time.
- **The test (`test/conformance.sh`)**: Humans author and maintain the black-box conformance suite and its `--selftest`. Kiro runs the test as an oracle and is prohibited from modifying it.
- **The merge decision**: A passing `RESULT: 12/12` and an approved `.kiro/workflow-output/status.json` are inputs to review, not a merge. A human inspects `wfm/wfm.py`, `agent/agent.sh`, the `validate` output, and the git diff before merging.
