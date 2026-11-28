# margo-lite — Generation 3 (G3): Kiro CLI 3.x Workflows

- Author: Andrii Melashchenko
- Licence: Apache-2.0

## What this generation is

Generation 3 (`g3`) builds `margo-lite` using Kiro Workflows on the Kiro CLI 3.x V3 agent harness. Instead of a single session, work is declared in `.kiro/workflows/margo-lite.workflow.json` and executed across five V3 Markdown custom agents under `.kiro/agents/`, backed by always-on steering in `.kiro/steering/margo-lite.md` and standalone hooks in `.kiro/hooks/`.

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

- Kiro CLI 3.x with the V3 agent harness (`--v3`), documented against CLI 3.6.x. The recorded runs used Kiro CLI 3.7.0 (see the root README).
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
- Always pass `--v3`. Without an engine flag or setting, Kiro CLI 3.7.0's help says a headless run uses "v2 with --no-interactive or piped stdin (v3 with --trust-all-tools)"; the explicit flag removes the dependency on that rule.

Optional: before launching a recipe for the first time, you can ask Kiro interactively to run `validate_workflow` on `.kiro/workflows/margo-lite.workflow.json`.

## Headless run command

Copy this folder out as its own Git repository, as the recorded runs did, and run the workflow through the measurement wrapper from its root:

```sh
KIRO_HEADLESS_WORKFLOW_TIMEOUT_SECS=3600 sh tools/measure.sh g3 -- kiro-cli chat --v3 --no-interactive --trust-all-tools "Run the margo-lite workflow"
```

### Plan approval, credits, and version verification notes

- **Plan approval**: Kiro displays a workflow plan-approval prompt before running steps. With `--trust-all-tools`, Kiro CLI 2.33+ answers this prompt with a one-time Allow and saves no persistent rule. If you omit `--trust-all-tools` in headless mode, approval requests are denied; verify on your Kiro version.
- **Headless workflow trigger**: There is no documented CLI flag dedicated to starting a workflow recipe directly; the natural-language instruction above is the documented headless form. Verify on your Kiro version that the instruction resolves `.kiro/workflows/margo-lite.workflow.json` as expected.
- **Credits and `/usage`**: In interactive sessions, the status line shows credits per step. Headless `stream-json` credit reporting is not documented. In one headless attempt, `/usage` (sent as `kiro-cli chat --v3 --no-interactive --resume "/usage"`) reached the model as plain text. For the recorded runs, credits were read from Kiro's local session records, one per workflow step session, in an undocumented format; see the root README, section Runs.
- **Hook stdin JSON shapes**: `.kiro/hooks/protect-oracle.sh` (`PreToolUse`) and `.kiro/hooks/record-subagent.json` (`SubagentStop`) parse tool path and agent name fields from hook stdin JSON with safe fallbacks. Observed on Kiro CLI 3.7.0 in a probe outside the recorded runs: a `PreToolUse` hook for a file write received `tool_name: "fs_write"` and `tool_input.path`, and `protect-oracle.sh` blocked a planted write to `test/conformance.sh`. In one recorded run the `SubagentStop` hook wrote no `subagents.log`; workflow steps may not be the subagent dispatches that hook fires for. Verify both on your Kiro version.

## What is measured

- Wall-clock run duration and exit code recorded by `tools/measure.sh g3`.
- Conformance outcome from `sh test/conformance.sh` (`RESULT: 12/12` and exit 0) and `sh test/conformance.sh --selftest` (exit 0).
- Optional `busybox sh` check on `agent/agent.sh` (C-7) when `busybox` is present.
- Generated deliverables (`wfm/wfm.py`, `agent/agent.sh`) and oracle integrity: `SPEC.md`, `test/**`, and `desired-state/**` keep their sha256.
- Workflow artifacts in `.kiro/workflow-output/` (`test.txt`, `status.json`, and `subagents.log` if the `SubagentStop` hook fires).
- Credits, read after the run from Kiro's local session records.

Recorded results for this configuration are in the root README, section Runs.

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

## This step

Step 3. Builds on G2; changes: the control flow becomes code (this folder's Workflows recipe of fixed stages, tool-scoped agents and a build loop with a stop condition). Reason (design, external): [Kiro Workflows](https://kiro.dev/docs/workflows/) describes graphs of agent steps, sequences, loops and parallel branches. Observed: on oracle v1 its run flagged the §3.3 / C-10 conflict (check C-10 needs removal reports that `SPEC.md` §3.3 forbade) in its final report (`run-g3-2026-11-28`; the report is kept in the author's session records, not in the tag). See [EVOLUTION.md](../../EVOLUTION.md).

## What stays human

- **The contract (`SPEC.md` and `desired-state/`)**: Humans define the protocol subset, constraints, and sample desired state. Every custom agent denies `fs_write` on these paths, and `.kiro/hooks/protect-oracle.json` reinforces the block at tool-call time.
- **The test (`test/conformance.sh`)**: Humans author and maintain the black-box conformance test and its `--selftest`. Kiro runs the test as an oracle and is prohibited from modifying it.
- **The merge decision**: A passing `RESULT: 12/12` and an approved `.kiro/workflow-output/status.json` are inputs to review, not a merge. A human inspects `wfm/wfm.py`, `agent/agent.sh`, the `validate` output, and the git diff before merging.

## Sources

Kiro documentation pages the statements above rest on (checked 2026-11-28):

- <https://kiro.dev/docs/workflows/>
- <https://kiro.dev/docs/hooks/>
- <https://kiro.dev/docs/cli/headless/>
