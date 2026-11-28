# margo-lite — Generation 1 (G1): Prompt-Only on Kiro CLI V2

## What this generation is

Generation 1 (G1) is the prompt-only configuration on the Kiro CLI V2 harness (`--v2`). The plan lives in a single prompt (`PROMPT.md`) paired with an always-included workspace rules file (`AGENTS.md`). This generation uses no specs, no Workflows, no custom agents, and no hooks.

Kiro reads `SPEC.md`, builds `wfm/wfm.py` and `agent/agent.sh`, and runs `sh test/conformance.sh` until all 12 checks pass.

## Target Kiro version range

- Kiro CLI 3.x (documented through 3.6.x) with `--v2` passed explicitly to select the V2 harness. The recorded runs used Kiro CLI 3.7.0 (see the root README).

Passing `--v2` is required on Kiro CLI 3.x because `--trust-all-tools` causes headless runs without an explicit harness flag to take the interactive default (V3 on machines that can run it).

## Prerequisites

- Kiro CLI (`kiro-cli`) installed and authenticated via a stored login or `KIRO_API_KEY` (a stored login takes precedence over `KIRO_API_KEY`).
- `python3` 3.9 or later (standard library only; no third-party packages).
- POSIX `sh`, `curl`, and `jq`.
- A free local TCP port for `test/conformance.sh`.
- Optional: `busybox` to check `busybox sh agent/agent.sh` against C-7.
- Existing repository inputs: `SPEC.md`, `desired-state/`, `test/conformance.sh`, and `tools/measure.sh`.

## Headless run command

Copy this folder out as its own Git repository, as the recorded runs did, and run the command from its root:

```sh
sh tools/measure.sh g1 -- kiro-cli chat --v2 --no-interactive --trust-all-tools "$(cat PROMPT.md)"
```

Flags:

- `--v2`: selects the Kiro CLI V2 harness.
- `--no-interactive`: runs a single non-interactive session using the provided prompt argument.
- `--trust-all-tools`: auto-approves tool calls in non-interactive mode.

No model is set; Kiro uses its default model selection.

### Contract and test protection on V2

Kiro CLI V2 has no `permissions` rules, so protection of `SPEC.md`, `test/**`, and `desired-state/**` is by instruction only (via `AGENTS.md` and `PROMPT.md`). After the run completes, `tools/measure.sh` compares the sha256 of the test and contract files to verify they were not modified.

## What is measured

`tools/measure.sh` executes the command under the label `g1`, writes logs under `results/`, and records:

- Wall-clock duration and process exit status.
- Oracle integrity: `SPEC.md`, `test/conformance.sh`, and `desired-state/` keep their sha256 (compared before and after the run).
- Files produced (`wfm/wfm.py` and `agent/agent.sh` only).
- Conformance outcome from `sh test/conformance.sh` (done means `RESULT: 12/12` and exit code 0).

The primary CLI documentation does not fully specify how to capture session credit output (such as `/usage` or structured run output) in non-interactive runs. For the recorded runs, credits were read from Kiro's local session record; recorded results for this configuration are in the root README, section Runs.

## Files in this generation

- `README.md`: overview, prerequisites, run command, measurement scope, and boundaries.
- `AGENTS.md`: always-included workspace rules (plain Markdown without front matter).
- `PROMPT.md`: the single instruction passed to `kiro-cli chat`.
- `.gitignore`: ignores `.agent-state/`, `results/*.log`, and `__pycache__/`.

## This step

Step 1, the first step; it builds on nothing, and G0 (`reference/`) is the reference build, not a step. The part of the plan that becomes an artefact is the context: one prompt plus `AGENTS.md`; the plan itself stays in the model's turn. Reason (design): low ceremony. Observed: G1's v1 final report did not mention the §3.3 / C-10 conflict (check C-10 needs removal reports that `SPEC.md` §3.3 forbade), which three other v1 runs flagged (`run-g1-2026-11-28`; the final reports are kept in the author's session records, not in the tags). See [EVOLUTION.md](../../EVOLUTION.md).

## What stays human

- **The contract**: `SPEC.md` and the static fixtures in `desired-state/` are authored and owned by humans.
- **The test**: `test/conformance.sh` (including `--selftest`) is authored and owned by humans.
- **The merge decision**: humans review the generated `wfm/wfm.py` and `agent/agent.sh`, inspect the conformance results and post-run sha256 checks, and decide whether to merge.

## Sources

Kiro documentation pages the statements above rest on (checked 2026-11-28):

- <https://kiro.dev/docs/cli/headless/>
- <https://kiro.dev/docs/cli/v3/>

## Author and licence

- Author: Andrii Melashchenko
- Licence: Apache-2.0
