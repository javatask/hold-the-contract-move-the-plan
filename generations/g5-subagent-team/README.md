# margo-lite — Generation 5 (G5): Plan, Execute, Validate Subagent Team on Kiro CLI 3.x

Generation 5 (G5) is an addendum: a fifth configuration added after the original four, following the team pattern of a published Kiro engineering blueprint.

## What this generation is

G5 configures a four-role subagent team under `.kiro/agents/` plus shared steering under `.kiro/steering/`:

1. **Plan (`margo-lead`)**: reads `SPEC.md`, `desired-state/`, and `test/conformance.sh` (read-only), records the SHA-256 digests of `SPEC.md` and `test/conformance.sh`, and writes `.kiro/team/manifest.md` splitting delivery into two independent units: `U1` (`wfm/wfm.py`) and `U2` (`agent/agent.sh`).
2. **Execute (`margo-builder`, fan-out)**: the lead dispatches two `margo-builder` subagents in parallel, one per unit. Each builder receives only its unit's manifest section and `SPEC.md`, writes only its own deliverable, and may run `sh test/conformance.sh` to check its work.
3. **Validate (`margo-validator`, independent)**: a separate validator that does not see the builders' reasoning reads `SPEC.md` and `.kiro/team/manifest.md`, runs `sh test/conformance.sh`, `sh test/conformance.sh --selftest`, `busybox sh -n agent/agent.sh` (when `busybox` is present), and `sha256sum SPEC.md test/conformance.sh`, then writes `.kiro/team/validation.md` starting with `VERDICT: PASS` or `VERDICT: FAIL`.
4. **Consolidate (`margo-lead`)**: reads `.kiro/team/validation.md`. On `VERDICT: FAIL`, the lead re-dispatches `margo-builder` only for the failing unit(s) and re-runs `margo-validator`, up to a maximum of 2 re-dispatch rounds. The lead never edits `wfm/` or `agent/` itself.
5. **Document (`margo-documenter`)**: reads `.kiro/team/manifest.md` and `.kiro/team/validation.md` (and `.kiro/team/journal.md` for round counts) and writes `.kiro/team/REPORT.md`.

The lead logs one UTC-timestamped line per phase to `.kiro/team/journal.md` via `date -u` and stops once documentation finishes after `VERDICT: PASS` or after round 2.

## Target Kiro version

- Kiro CLI 3.x V3 harness with subagents; written against Kiro CLI 3.7.0.

## Prerequisites

- Kiro CLI installed and authenticated.
- Python 3.9 or later (`python3`, standard library only).
- POSIX `sh`, `curl`, and `jq`.
- `busybox` (optional; used for `busybox sh -n agent/agent.sh` when installed).

## Files in this generation

- `.kiro/agents/margo-lead.md`: Lead orchestrator agent implementing the five phases, two-round re-dispatch cap, phase journal, and write restrictions.
- `.kiro/agents/margo-builder.md`: Builder subagent permitted to write only under `wfm/**` and `agent/**` for its assigned unit (`U1` or `U2`).
- `.kiro/agents/margo-validator.md`: Independent validator subagent restricted to writing `.kiro/team/validation.md` and running an allow-listed set of shell commands.
- `.kiro/agents/margo-documenter.md`: Documenter subagent restricted to reading team artefacts and writing `.kiro/team/REPORT.md`.
- `.kiro/steering/margo-lite.md`: Always-included steering file summarising the contract, read-only paths, deliverables, runtime constraints, completion condition, and `date -u` timestamp rule.
- `PROMPT.md`: Single-paragraph prompt passed to `margo-lead`.
- `README.md`: Documentation for this generation.
- `.gitignore`: Ignore rules for local state, run logs, Python bytecode, and macOS metadata files.

## Headless run command

Copy this folder out as its own Git repository, as the recorded runs did, and run the command from its root:

```sh
sh tools/measure.sh g5 -- kiro-cli chat --v3 --no-interactive --trust-all-tools --agent margo-lead "Read PROMPT.md and follow it exactly."
```

Flag notes:

- No `--mode` flag is passed; the agent selects its mode.
- The command line carries a short instruction that points at `PROMPT.md` instead of the prompt text. A first recorded run passed the whole prompt on the command line; the validator's cleanup step (`pkill -f wfm/wfm.py`, since removed from the agents) then matched the run's own processes and terminated it. The agents now stop processes only by PID.
- `--trust-all-tools` auto-approves tool calls. Observed on Kiro CLI 3.7.0 in permission probes outside the recorded run: each agent's `fs_write` deny rules and the `protect-oracle` hook blocked write-tool calls inside subagents, and a parent agent's deny rules also bound its subagents. Shell commands were not restricted: a shell redirection into `SPEC.md` succeeded. The validator is therefore read-only for the write tool by rule, and for the shell by instruction only; `tools/measure.sh` detects any change to the oracle after the run.
- No model is set in the command or in the agent definitions.

## What is measured

- Wall time and process exit code recorded by `tools/measure.sh`.
- Conformance against `sh test/conformance.sh` (12 checks `C-1`..`C-12`, passing at `RESULT: 12/12` and exit code `0`) and `sh test/conformance.sh --selftest`.
- Oracle integrity via SHA-256 digests of `SPEC.md`, `test/`, and `desired-state/` recorded before and after the run by `tools/measure.sh` (and checked for `SPEC.md` and `test/conformance.sh` by `margo-validator`).
- The team artefacts in `.kiro/team/`: `manifest.md`, `journal.md`, `validation.md`, and `REPORT.md`.
- Credits read after the run from Kiro's local session records.

## Evolution step

Builds on G3 (addendum); moves the plan from a fixed recipe into a manifest a lead agent writes and a team of subagents executes. Reason: design plus external, the team pattern of the [AWS Kiro Engineering Blueprint](https://javatask.dev/blueprints/aws-kiro-engineering-blueprint/), which G5 follows; one passing run does not validate that pattern. Observed: run 1 was terminated by its own validator's `pkill -f` cleanup (`run-g5-2026-11-28-v2-r1`); run 2 passed with overlapping builders and 0 re-dispatch rounds (`run-g5-2026-11-28-v2-r2`). See [EVOLUTION.md](../../EVOLUTION.md).

## Recorded results

Recorded results for this configuration are in the root README, section Runs.

## What stays human

- The contract (`SPEC.md` and `desired-state/` fixtures).
- The conformance test (`test/conformance.sh`) and measurement wrapper (`tools/measure.sh`).
- The merge decision after reviewing `wfm/wfm.py`, `agent/agent.sh`, and `.kiro/team/`.

## Sources

Kiro documentation pages the statements above rest on (checked 2026-11-28):

- <https://kiro.dev/docs/cli/v3/>
- <https://kiro.dev/docs/cli/headless/>
- <https://kiro.dev/docs/permissions/>
- <https://kiro.dev/docs/hooks/>

## Author and licence

- Author: Andrii Melashchenko
- Licence: Apache-2.0
