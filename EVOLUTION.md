# Evolution: where the plan lives, step by step

Every configuration in this repository builds the same two files from the same contract and is
judged by the same black-box test. What changes from step to step is **where the plan lives**.
Each step moves more of the plan out of the model's turn and into an artefact a human can read:
a prompt, then a spec, then a workflow recipe, then a team manifest; a bot would hold it beyond
the session. None of these steps is presented as an upgrade of the one before. On a toy this
small every recorded step passed, so this page records what each step adds and what it costs on
this toy, not which step is best.

Each "Reason" below says what kind of reason it is:

- **design**: the author's reasoning, decided before any run;
- **observed (tag)**: something a recorded run showed, with the tag where its files sit;
- **external (link)**: a published source.

Figures are each configuration's own, from single runs (Kiro CLI 3.7.0, model selection `auto`,
one host, 28 November 2026). They are not compared, summed or differenced across steps.

## The steps

| Step | Where the plan lives | Adds | Reason | Its own recorded figures |
|---|---|---|---|---|
| G0 `reference/` | (not a step) a non-Kiro build | Shows the contract is buildable and the test can pass | design | 12/12 on macOS, Fedora and BusyBox |
| G1 `generations/g1-prompt-only/` | One prompt plus `AGENTS.md`, V2 classic harness | The baseline: no spec, no recipe, no team | design: the smallest place a plan can live | v1 `run-g1-2026-11-28`: 12/12, 104 s, 2.24 credits; v2 `run-g1-2026-11-28-v2`: 12/12, 90 s, 2.04 credits |
| G2 `generations/g2-spec-driven/` | Human EARS requirements; Kiro writes design and tasks (spec mode) | A reviewable design and task list before code | design: move the plan into files a reviewer can read before the build | v1 r2 `run-g2-2026-11-28-r2`: 12/12, 288 s, 8.43; v2 `run-g2-2026-11-28-v2`: 12/12, 257 s, 7.72 |
| G3 `generations/g3-workflow/` | A Workflows recipe: plan, a build loop with two reviewers, validate | The plan as code: fixed steps, tool-scoped agents, a loop with a stop condition | design: make the sequence itself an artefact | v1 `run-g3-2026-11-28`: 12/12, 410 s, 8.01; v2 `run-g3-2026-11-28-v2`: 12/12, 403 s, 8.02 |
| G5 `generations/g5-subagent-team/` (addendum) | A team manifest written by a lead agent, executed by builder, validator and documenter subagents | Parallel isolated builders, an independent validator, a written report | design + external: the team pattern of the [AWS Kiro Engineering Blueprint](https://javatask.dev/blueprints/aws-kiro-engineering-blueprint/), the pattern G5 follows | v2 r2 `run-g5-2026-11-28-v2-r2`: 12/12, 118 s, 4.12 credits; v2 r1 `run-g5-2026-11-28-v2-r1`: terminated at 93 s (see below) |
| G4 `generations/g4-crew/` (detour) | A long-running bot that outlives the session | Durability beyond one session | design | no passing run: on the test account Crew's own servers were dropped and an unattended run made no changes while printing "2/2 tasks passed" |

## What the runs did show

These are the observed changes, each from one run:

1. **The contract moved, once.** In their final reports, three of the four oracle v1 runs flagged
   that check C-10 needs `wfm` to accept removal reports for a deployment it has just dropped,
   which `SPEC.md` §3.3 forbade: G2 run 1 (`run-g2-2026-11-28`), G2 run 2 (`run-g2-2026-11-28-r2`)
   and G3 (`run-g3-2026-11-28`). The G1 run did not flag it. The author amended §3.3 (oracle v2);
   no v2 run flagged it. This is the one fully observed change in the repository. It is an
   observation at n=1, not evidence that structure finds contract gaps.
2. **A flag can be ignored silently.** G2 run 1 passed `--agent` with `--mode spec`; Kiro CLI
   ignored spec mode with a warning (`run-g2-2026-11-28`). The G2 command dropped `--agent`.
3. **A cleanup line can stop the run.** G5 run 1 (`run-g5-2026-11-28-v2-r1`) was terminated by its
   own validator's `pkill -f` cleanup, which matched the run's processes because the prompt text
   was on the command line. Run 2 points at `PROMPT.md` and the agents stop processes by PID only.
4. **A trust boundary held for one tool and not another.** In permission probes outside the
   recorded runs (Kiro CLI 3.7.0), deny rules and the oracle hook blocked write-tool calls inside
   subagents, while shell redirections were not restricted. G5's validator is read-only for the
   write tool by rule and for the shell by instruction; `tools/measure.sh` detects any oracle
   change after a run.
5. **Governance decides which setup runs at all.** G4 could not write on the test account
   (account MCP registry, unattended runs limited to read-only tools) and reported success anyway.

## What this toy cannot show

What the later steps are for (traceability of a design, review before code, parallel work on a
large change, durable checking after the session) needs a larger change than two files and twelve
checks. This repository records that each step ran and what it produced; whether the added
structure pays for itself is a question for a bigger build.

## Oracle versions

| Oracle | sha256 (first 12) | Change | Runs |
|---|---|---|---|
| v1 | `6b23559d49d3` | first contract, reviewed line by line by the author | `run-g1-2026-11-28`, `run-g2-2026-11-28`, `run-g2-2026-11-28-r2`, `run-g3-2026-11-28` |
| v2 | `a0c528001629` | `SPEC.md` §3.3 accepts removal reports for a dropped deployment; `tools/measure.sh` stops counting Python bytecode | `run-g1-2026-11-28-v2`, `run-g2-2026-11-28-v2`, `run-g3-2026-11-28-v2`, `run-g5-2026-11-28-v2-r1`, `run-g5-2026-11-28-v2-r2` |
