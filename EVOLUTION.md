# The four steps

Every step in this repository targets the same two files from the same contract and is checked by
the same black-box conformance test. The oracle (the contract, the conformance test and the
fixtures, fixed within a version) is defined in the [root README](README.md). What changes from
step to step is **which part of the plan becomes an artefact a person can read**: first the
context (G1), then the requirements, design and tasks (G2), then the control flow (G3), then the
division of labour and who may write what (G5). The order is the author's, chosen by what each step
puts into an artefact; it is not a history of the field. Each step buys something and costs
something; none is an upgrade of the last. On a toy this small, every recorded run that finished
passed all twelve checks, so pass rate cannot tell the steps apart. This page records what each
step adds and what it costs here; it does not rank them.

The labels are G1, G2, G3 and G5. G4 was a Kiro Crew configuration that could not run on the
account used; it is not part of the series.

Each "Reason" says what kind of reason it is:

- **design**: the author's reasoning, decided before the runs (G1 to G3 were designed together;
  G5 was added afterwards, motivated by the author's own published blueprint, not by a G3 result);
- **observed (tag)**: something a recorded run showed, with the tag where its files sit;
- **external (link)**: a published source on what the practice is.

Figures are each step's own, from single runs (Kiro CLI 3.7.0, model selection `auto`, one host,
28 November 2026). They are not compared, summed or differenced across steps.

## The steps

| Step | Plan artefact a person can read | Builds on; changes; reason | Its own recorded figures |
|---|---|---|---|
| G0 `reference/` | (not a step) a non-Kiro reference build | Shows the contract is buildable and the test can pass | 12/12 on macOS, Fedora and BusyBox |
| 1. G1 `generations/g1-prompt-only/` | one prompt plus `AGENTS.md`; the plan itself stays in the model's turn | First step, builds on nothing. Reason (design): low ceremony. | v1 `run-g1-2026-11-28`: 12/12, 104 s, 2.24 credits; v2 `run-g1-2026-11-28-v2`: 12/12, 90 s, 2.04 credits |
| 2. G2 `generations/g2-spec-driven/` | human EARS requirements; Kiro-written `design.md` and `tasks.md` | Builds on G1; changes: the requirements, design and tasks become files. Reason (design, external): [Kiro Specs](https://kiro.dev/docs/specs/) describes reviewing requirements and design before code. | v1 r2 `run-g2-2026-11-28-r2`: 12/12, 288 s, 8.43 credits; v2 `run-g2-2026-11-28-v2`: 12/12, 257 s, 7.72 credits |
| 3. G3 `generations/g3-workflow/` | a Workflows recipe: plan, a build loop with two craft reviewers, validation | Builds on G2; changes: the control flow becomes code. Reason (design, external): [Kiro Workflows](https://kiro.dev/docs/workflows/) describes graphs of agent steps, sequences, loops and parallel branches. | v1 `run-g3-2026-11-28`: 12/12, 410 s, 8.01 credits; v2 `run-g3-2026-11-28-v2`: 12/12, 403 s, 8.02 credits |
| 4. G5 `generations/g5-subagent-team/` | role definitions and permissions per role; a manifest the lead agent writes at run time | Builds on G3; changes: the division of labour and who may write what become files, while the work split itself is written by a model at run time. Reason (design): G5 follows the team pattern of the author's own [AWS Kiro Engineering Blueprint](https://javatask.dev/blueprints/aws-kiro-engineering-blueprint/) (the author's own page, linked for orientation, not as evidence): the Builder, Validator and Documenter roles and the fan-out/fan-in shape. It differs where that blueprint keeps the validator without a write tool and uses fan-out for audits rather than builds. | v2 r2 `run-g5-2026-11-28-v2-r2`: 12/12, 118 s, 4.12 credits; v2 r1 `run-g5-2026-11-28-v2-r1`: terminated at 93 s, 3.27 credits recorded before termination |
| G4 `generations/g4-crew/` | dropped | Not part of the series. Observed outside the recorded runs, so no tag: on the account used, an administrator-managed MCP registry dropped Crew's own MCP servers, and an unattended run made no changes (the requested file was not created) while printing "2/2 tasks passed" with "0/2 verified". | none |

G3 and G5 share a plan-build-validate shape but not the work inside it (G3's recipe runs a build
loop with two reviewers; G5's validator ran the test and a syntax check): their rows are not a
measurement of one mechanism against the other.

## What the runs did show

Each item is one run, or one set of probes:

1. **The contract moved, once.** In their final reports, three of the four oracle v1 runs flagged
   that check C-10 needs `wfm` to accept removal reports for a deployment it has just dropped,
   which `SPEC.md` §3.3 forbade: G2 run 1 (`run-g2-2026-11-28`, which ran with `--agent` and so
   not in spec mode), G2 run 2 (`run-g2-2026-11-28-r2`) and G3 (`run-g3-2026-11-28`). G1's v1
   final report did not mention it (`run-g1-2026-11-28`). The final reports are kept in the
   author's session records, not in the tags. The author amended §3.3 (oracle v2); no v2 run
   flagged it. This is reported per run, not attributed to any step or feature.
2. **A flag can be ignored.** G2 run 1 passed `--agent` with `--mode spec`; Kiro CLI ignored spec
   mode with a warning (`run-g2-2026-11-28`). The G2 command dropped `--agent`.
3. **A cleanup line can stop the run.** G5 run 1 (`run-g5-2026-11-28-v2-r1`) was terminated right
   after its validator ran `pkill -f` on the two file names; the pattern most likely matched the
   run's own processes, because the prompt text was on the command line. Run 2 passed a pointer to
   `PROMPT.md` instead, and the agents were changed to stop processes only by PID.
4. **The write tool was blocked; the shell was not.** Observed outside any recorded run, so no
   tag: in permission probes on Kiro CLI 3.7.0 (one probe per case, in a scratch copy with probe
   agents), deny rules and the oracle hook blocked write-tool calls to the paths they list inside
   subagents, and a parent agent's deny rules also bound its subagents; shell redirections were not
   restricted. G5's write tool is blocked by rule and hook for listed paths; its shell is held back
   by instruction only. Whether a run changed the oracle is reported from its sha256 check: by
   `tools/measure.sh` for G5 run 2, and by the runner journal's oracle hash before and after for
   G5 run 1, whose wrapper was terminated. Neither changed it.

## What this toy cannot show

What the later steps are for (traceability of a design, review before code, parallel work on a
large change) needs a larger change than two files and twelve checks. This repository records that
each step ran and what it produced; whether the added structure pays for itself is a question for a
bigger build.

## Oracle versions

| Oracle | sha256 (first 12) | Change | Runs |
|---|---|---|---|
| v1 | `6b23559d49d3` | first contract, reviewed line by line by the author | `run-g1-2026-11-28`, `run-g2-2026-11-28`, `run-g2-2026-11-28-r2`, `run-g3-2026-11-28` |
| v2 | `a0c528001629` | `SPEC.md` §3.3 accepts removal reports for a dropped deployment; `tools/measure.sh` stops counting Python bytecode | `run-g1-2026-11-28-v2`, `run-g2-2026-11-28-v2`, `run-g3-2026-11-28-v2`, `run-g5-2026-11-28-v2-r1`, `run-g5-2026-11-28-v2-r2` |
