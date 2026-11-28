# margo-lite — Generation 5 (G5): Plan, Execute, Validate Subagent Team on Kiro CLI 3.x

G5 is the fourth step in [EVOLUTION.md](../../EVOLUTION.md). It is labelled G5, not G4, because G4 was a Kiro Crew configuration that could not run on the account used and is not part of the series.

## What this generation is

G5 configures a team of four roles that run in five phases, under `.kiro/agents/` plus shared steering under `.kiro/steering/`:

1. **Plan (`margo-lead`)**: reads `SPEC.md`, `desired-state/` and `test/conformance.sh`, records the sha256 digests of `SPEC.md` and `test/conformance.sh`, and writes `.kiro/team/manifest.md`, splitting delivery into two units: `U1` (`wfm/wfm.py`) and `U2` (`agent/agent.sh`). The lead writes this split at run time.
2. **Execute (`margo-builder`, fan-out)**: the lead dispatches two `margo-builder` subagents, one per unit, each with its own context. Each builder is instructed to read its unit's manifest section and `SPEC.md`, is instructed to write only its own deliverable, and may run `sh test/conformance.sh` to check its work.
3. **Validate (`margo-validator`)**: a validator in a separate context, given no builder summaries or reasoning, reads `SPEC.md` and `.kiro/team/manifest.md`, runs `sh test/conformance.sh`, `sh test/conformance.sh --selftest`, `busybox sh -n agent/agent.sh` (when `busybox` is present) and `sha256sum SPEC.md test/conformance.sh`, then writes `.kiro/team/validation.md` starting with `VERDICT: PASS` or `VERDICT: FAIL`. It reads the lead's manifest and runs the same conformance test the builders used, so it is separate in context, not in plan or oracle.
4. **Consolidate (`margo-lead`)**: reads `.kiro/team/validation.md`. On `VERDICT: FAIL`, the lead re-dispatches `margo-builder` only for the failing units and re-runs `margo-validator`, up to 2 re-dispatch rounds. The lead is instructed never to edit `wfm/` or `agent/` itself.
5. **Document (`margo-documenter`)**: reads `.kiro/team/manifest.md` and `.kiro/team/validation.md` (and `.kiro/team/journal.md` for round counts) and writes `.kiro/team/REPORT.md`.

The lead logs one UTC-timestamped line per phase to `.kiro/team/journal.md` via `date -u` and stops when documentation finishes, which happens after `VERDICT: PASS` or after round 2.

## Target Kiro version

- Kiro CLI 3.x V3 harness with subagents; the recorded runs used Kiro CLI 3.7.0 (see the root README).

## Prerequisites

- Kiro CLI installed and authenticated.
- Python 3.9 or later (`python3`, standard library only).
- POSIX `sh`, `curl`, and `jq`.
- `busybox` (optional; used for `busybox sh -n agent/agent.sh` when installed).

## Files in this generation

- `.kiro/agents/margo-lead.md`: lead orchestrator implementing the five phases, the two-round re-dispatch cap and the phase journal; its `fs_write` deny rules cover the oracle and the `.kiro` configuration.
- `.kiro/agents/margo-builder.md`: builder subagent, instructed to write only its assigned unit (`U1` or `U2`); its `fs_write` deny rules block the oracle, `tools/` and `.kiro/`; other paths are not blocked.
- `.kiro/agents/margo-validator.md`: validator subagent, instructed to write only `.kiro/team/validation.md` and to use the shell only for its checks; its `fs_write` deny rules block the oracle, `wfm/`, `agent/` and the `.kiro` configuration; other paths are not blocked.
- `.kiro/agents/margo-documenter.md`: documenter subagent, instructed to write only `.kiro/team/REPORT.md`; its `fs_write` deny rules block the same paths as the validator's.
- `.kiro/steering/margo-lite.md`: always-included steering file summarising the contract, read-only paths, deliverables, runtime constraints, completion condition and the `date -u` timestamp rule.
- `.kiro/hooks/protect-oracle.json`, `.kiro/hooks/protect-oracle.sh`: a `PreToolUse` hook on the write tool that blocks writes to `SPEC.md`, `test/**` and `desired-state/**`; the write-boundary statements under the run command depend on it.
- `PROMPT.md`: single-paragraph prompt that `margo-lead` reads.
- `README.md`: documentation for this generation.
- `.gitignore`: ignore rules for local state, run logs, Python bytecode and macOS metadata files.

## Headless run command

Copy this folder out as its own Git repository, as the recorded runs did, and run the command from its root:

```sh
sh tools/measure.sh g5 -- kiro-cli chat --v3 --no-interactive --trust-all-tools --agent margo-lead "Read PROMPT.md and follow it exactly."
```

Flag notes:

- No `--mode` flag is passed; the agent selects its mode.
- The command line carries a short instruction that points at `PROMPT.md` instead of the prompt text. Observed in run 1 (`run-g5-2026-11-28-v2-r1`): the whole prompt was on the command line, and the run was terminated right after the validator ran its cleanup step (`pkill -f wfm/wfm.py; pkill -f agent/agent.sh`, since removed from the agents); the pattern most likely matched the run's own processes (no process snapshot was taken). The agents now stop processes only by PID.
- `--trust-all-tools` auto-approves tool calls that the agents' rules do not deny. A parent agent's deny rules also bind its subagents, as Kiro's [permissions documentation](https://kiro.dev/docs/permissions/) describes ("the stricter result wins") and as permission probes on Kiro CLI 3.7.0 showed. In those probes (one probe per case, in a scratch copy with probe agents, outside the recorded runs), the `fs_write` deny rules and the `protect-oracle` hook blocked write-tool calls to the paths they list inside subagents; Kiro's documentation says only that hook triggers are isolated per sub-agent and does not describe hook blocking inside subagents, so that part is observed only. Shell commands were not restricted: a shell redirection into `SPEC.md` succeeded. The write tool is therefore blocked by rule and hook for the listed paths, and shell writes are held back by instruction only; `tools/measure.sh` reports whether a run changed the oracle. In the recorded runs no write to a listed path was attempted, so the hook did not fire.
- No model is set in the command or in the agent definitions.

## What is measured

- Wall time and process exit code recorded by `tools/measure.sh`.
- Conformance against `sh test/conformance.sh` (12 checks `C-1`..`C-12`, a pass is `RESULT: 12/12` with exit code `0`) and `sh test/conformance.sh --selftest`.
- Oracle integrity via sha256 digests of `SPEC.md`, `test/` and `desired-state/` recorded before and after the run by `tools/measure.sh` (and checked for `SPEC.md` and `test/conformance.sh` by `margo-validator`).
- The team artefacts in `.kiro/team/`: `manifest.md`, `journal.md`, `validation.md` and `REPORT.md`.
- Credits read after the run from the lead session's record, which Kiro states as the lead's own credits plus those delegated to its subagents.

## This step

Builds on G3; changes: the division of labour and who may write what become files (role definitions and per-role permissions), while the work split itself is written by the lead at run time. Reason (design): G5 follows the team pattern of the author's own [AWS Kiro Engineering Blueprint](https://javatask.dev/blueprints/aws-kiro-engineering-blueprint/) (the author's own page, linked for orientation, not as evidence): it uses the Builder, Validator and Documenter roles and the fan-out/fan-in shape, and differs where that blueprint keeps the validator without a write tool and uses fan-out for audits rather than builds. One passing run does not validate the pattern. Observed: run 1 was terminated at 93 s (`run-g5-2026-11-28-v2-r1`); run 2 passed with the two builders running concurrently and 0 re-dispatch rounds (`run-g5-2026-11-28-v2-r2`).

## Recorded results

Recorded results for this configuration are in the root README, section Runs.

## What stays human

- **The contract**: `SPEC.md` and the `desired-state/` fixtures.
- **The test**: `test/conformance.sh` and the measurement wrapper (`tools/measure.sh`).
- **The merge decision**: after reviewing `wfm/wfm.py`, `agent/agent.sh` and `.kiro/team/`.

## Sources

Kiro documentation pages the statements above rest on (checked 2026-11-28). Hook behaviour inside subagents and the shell result come from the author's probes, not from these pages; the concurrency of the builders comes from the run's session timestamps.

- <https://kiro.dev/docs/custom-agents/subagents/>
- <https://kiro.dev/docs/permissions/>
- <https://kiro.dev/docs/cli/headless/>
- <https://kiro.dev/docs/cli/v3/>
- <https://kiro.dev/docs/hooks/>

## Author and licence

- Author: Andrii Melashchenko
- Licence: Apache-2.0
