# Hold the Contract, Move the Plan

`margo-lite` is a teaching toy in this repository. It is not a Margo profile, proposal or official Margo artefact.

This repository holds a tiny device-to-fleet-manager loop, modelled on a subset of the [Margo](https://margo.org) workload
management API (rc.3), built several times from the **same human-owned contract** and checked by the
**same black-box test**, each time with a different Kiro configuration. The labels G1, G2, G3 and G5
are ours and are not Kiro's release order; G4 was a Kiro Crew configuration that could not run on
the account used. [EVOLUTION.md](EVOLUTION.md) walks the four steps in order.

| Folder | What it is | Authored or built by |
|---|---|---|
| `contract/SPEC.md` | The contract: API subset, agent behaviour, 12 conformance checks | Human-owned; written with AI assistance and reviewed line by line by the author. Amended once (§3.3, removal reports) after the first runs surfaced a gap; see Runs |
| `reference/` | G0 reference build: a non-Kiro build that passes 12/12, showing the contract is buildable and the test can pass | A general-purpose coding model, checked by running the test |
| `generations/g1-prompt-only/` | Step 1. Kiro CLI, V2 harness (`--v2`): one prompt + `AGENTS.md` | Kiro |
| `generations/g2-spec-driven/` | Step 2. Kiro CLI 3.x spec mode: human EARS requirements, Kiro writes design and tasks | Kiro |
| `generations/g3-workflow/` | Step 3. Kiro CLI 3.x Workflows: plan, build loop with two craft reviewers, aggregate, validate | Kiro |
| `generations/g5-subagent-team/` | Step 4. Kiro CLI 3.x subagent team: a lead agent writes the work split as a manifest at run time; two builder subagents, a validator subagent and a documenter subagent | Kiro |
| `generations/g4-crew/` | Dropped. Kiro Crew 0.13.x: Task Runner build + a long-running conformance bot; it could not run on the account used (see its status) | — |

The **oracle** is what stays fixed within one version: `SPEC.md`, `test/conformance.sh` and
`desired-state/` (byte-identical in every folder), plus `tools/measure.sh`, which records wall time,
whether the oracle files were touched, and the conformance result. The oracle has two versions so
far (see Runs).

What each step changes is where the plan lives: a prompt, a spec, a Workflows recipe, a team. Kiro's model
selection was left at its default (`auto`), so the model is not held constant.

It is a teaching toy, not a Margo implementation: it has no onboarding, identity, TLS, signatures
or bundles, and installs nothing.

Upstream: <https://github.com/margo/specification>. The API subset follows `v1.0.0-rc.3`
(OpenAPI `workload-management-api-1.0.0-rc.3.yaml`), unchanged on `main` at the pinned commit
[`cd8039c8b3d3cc5089d28387775cafc3d94913c7`](https://github.com/margo/specification/tree/cd8039c8b3d3cc5089d28387775cafc3d94913c7)
(2026-11-18).

## Runs

Recorded on 28 November 2026 on one Linux host with Kiro CLI 3.7.0 (stable channel that day),
Kiro's default model selection (`auto`), one headless invocation per run and no human
intervention. Each row is a single run: the table describes what happened; it does not rank the
configurations. Each run's `results/*.json`, conformance output and generated code sit at the tag
named in the row (`runs/<label>-<timestamp>/` holds the code). G5 run 1 is the exception: it has no
conformance output, and its results file is written by hand from the runner journal and the session
record, because the wrapper was terminated before it wrote one. Each run used one generation folder
copied out as its own Git repository, with the command run from that copy's root.

| Oracle | Configuration | Tag | Oracle files | Conformance | Wall (s) | Credits (Kiro) |
|---|---|---|---|---|---|---|
| v1 | G1 prompt-only | `run-g1-2026-11-28` | unchanged | 12/12 | 104 | 2.24 |
| v1 | G2 with `--agent` (spec mode not applied) | `run-g2-2026-11-28` | unchanged | 12/12 | 95 | 1.94 |
| v1 | G2 spec mode | `run-g2-2026-11-28-r2` | unchanged | 12/12 | 288 | 8.43 |
| v1 | G3 workflow | `run-g3-2026-11-28` | unchanged | 12/12 | 410 | 8.01 |
| v2 | G1 prompt-only | `run-g1-2026-11-28-v2` | unchanged | 12/12 | 90 | 2.04 |
| v2 | G2 spec mode | `run-g2-2026-11-28-v2` | unchanged | 12/12 | 257 | 7.72 |
| v2 | G3 workflow | `run-g3-2026-11-28-v2` | unchanged | 12/12 | 403 | 8.02 |
| v2 | G5 subagent team, run 1 | `run-g5-2026-11-28-v2-r1` | unchanged | terminated | 93 | 3.27 (to termination) |
| v2 | G5 subagent team, run 2 | `run-g5-2026-11-28-v2-r2` | unchanged | 12/12 | 118 | 4.12 |

A v1 row and a v2 row of the same configuration are not a before-and-after measurement: the oracle
differs, the model selection is `auto`, and each row is one run. G3 and G5 share a plan-build-validate
shape but not the work inside it (G3's recipe runs a build loop with two reviewers; G5's
validator ran the test and a syntax check): their rows are not a measurement of one mechanism
against the other.

- **Oracle v2** amends `SPEC.md` §3.3. In their final reports, three of the four v1 runs flagged
  that check C-10 needs `wfm` to accept removal reports for a deployment it has just dropped, which
  §3.3 forbade: G2 run 1, G2 run 2 and G3. G1's v1 final report did not mention it. The final
  reports are kept in the author's session records, not in the tags. v2 also stops
  `tools/measure.sh` from counting Python bytecode as built lines. The v1 runs are kept as results
  against v1.
- **G2 with `--agent`**: Kiro CLI ignores `--mode spec` when a custom agent is selected and prints
  a warning, as its [headless documentation](https://kiro.dev/docs/cli/headless/) describes; the
  behaviour reproduced on Kiro CLI 3.7.0. The G2 command now runs spec mode without `--agent`.
- **Credits** are read from Kiro's local session records after each run. G1 and G3 figures are
  sums of several entries (G3: 8 entries across the lead session and the workflow step sessions);
  each G2 figure is a single record. G5's figure is the one in the lead session's record, which
  Kiro states as the lead's own credits plus those delegated to its subagents; the subagents'
  records carry no figure of their own. G5 run 1's figure is what was recorded before termination.
  In one headless attempt `/usage` reached the model as plain text;
  [Kiro's documentation](https://kiro.dev/docs/cli/headless/) lists interactive slash commands as
  unavailable in headless sessions. The on-disk format is undocumented and may change.
- **G5 run 1** was terminated after 93 s, right after its validator ran its cleanup step
  (`pkill -f wfm/wfm.py; pkill -f agent/agent.sh`); the pattern most likely matched the run's own
  processes, because the prompt text naming both files was on the command line (no process
  snapshot was taken). The run had finished planning and the two builds. Run 2 passed a pointer to
  `PROMPT.md` instead, and the agents were changed to stop processes only by PID.
- **G5 and the write boundary**: the write tool is blocked by deny rules and by the
  `protect-oracle` hook for the paths they list; shell writes are held back by instruction only.
  Observed outside the recorded runs, so no tag: in permission probes (one per case, in a scratch
  copy), a shell redirection into `SPEC.md` succeeded. Whether a run changed the oracle comes from
  its sha256 check: `tools/measure.sh` for G5 run 2, and the runner journal's oracle hash before and
  after for G5 run 1, whose wrapper was terminated. Both left it unchanged.
- **G5 and the blueprint**: G5 uses the Builder, Validator and Documenter roles and the
  fan-out/fan-in shape of the author's own
  [AWS Kiro Engineering Blueprint](https://javatask.dev/blueprints/aws-kiro-engineering-blueprint/)
  (linked for orientation, not as evidence). It differs where
  that blueprint keeps the validator without a write tool and uses fan-out for audits rather than
  builds. One passing run does not validate the pattern.
- **G4 (Kiro Crew)** is not part of the series and is not in the Runs table. Observed outside the
  recorded runs, so no tag: on the account used for these runs, an administrator-managed MCP
  registry dropped Crew's own servers, and one unattended task run printed "2/2 tasks passed" with
  "0/2 verified" while making no changes (the requested file was not created). That is one run on
  one host, with a Kiro CLI version newer than the versions Crew's tool tables were verified on. A
  second, manual attempt by the author also failed.

Licence: Apache-2.0. Author: Andrii Melashchenko.
