# one-contract-four-plans: one contract, four Kiro configurations plus one addendum

`margo-lite` is a teaching toy in this repository. It is not a Margo profile, proposal or official Margo artifact.

A tiny device-to-fleet-manager loop modelled on a subset of the [Margo](https://margo.org) workload
management API (rc.3), built several times from the **same human-owned contract** and checked by the
**same black-box test**, each time with a different Kiro configuration. The labels G1–G5 are ours;
they are not Kiro's release order. G5 is an addendum: a fifth configuration added after the
original four. [EVOLUTION.md](EVOLUTION.md) walks the configurations step by step: what each one
moves out of the model's turn, and what each cost on this toy.

| Folder | What it is | Authored or built by |
|---|---|---|
| `contract/SPEC.md` | The contract: API subset, agent behaviour, 12 conformance checks | Human-owned; written with AI assistance and reviewed line by line by the author. Amended once (§3.3, removal reports) after the first runs surfaced a gap; see Runs |
| `reference/` | G0 baseline: a non-Kiro build that passes 12/12, showing the contract is buildable and the test can pass | A general-purpose coding model, checked by running the test |
| `generations/g1-prompt-only/` | Kiro CLI, V2 classic harness: one prompt + `AGENTS.md` | Kiro |
| `generations/g2-spec-driven/` | Kiro CLI 3.x spec mode: human EARS requirements, Kiro writes design and tasks | Kiro |
| `generations/g3-workflow/` | Kiro CLI 3.x Workflows: plan, build loop with two craft reviewers, aggregate, validate | Kiro |
| `generations/g4-crew/` | Kiro Crew 0.13.x: Task Runner build + a long-running conformance bot | Kiro |
| `generations/g5-subagent-team/` | Addendum. Kiro CLI 3.x subagent team: a lead writes the plan as a manifest, two builders run in parallel, an independent validator, a documenter | Kiro |

The **oracle** is what stays fixed within one version: `SPEC.md`, `test/conformance.sh` and
`desired-state/` (byte-identical in every folder), plus `tools/measure.sh`, which records wall time,
whether the oracle files were touched, and the conformance result. The oracle has two versions so
far (see Runs).

What each configuration changes is where the plan lives: a prompt, a spec, a workflow recipe, a
bot, a team manifest. Kiro's model selection was left at its default (`auto`), so the model is not held constant.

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
configurations. Every run's `results/*.json`, conformance output and generated code sit at the
tag named in the row (`runs/<label>-<timestamp>/` holds the code). Each run used one generation
folder copied out as its own Git repository, with the command run from that copy's root.

| Oracle | Configuration | Tag | Oracle files | Conformance | Wall (s) | Credits (Kiro) |
|---|---|---|---|---|---|---|
| v1 | G1 prompt-only | `run-g1-2026-11-28` | unchanged | 12/12 | 104 | 2.24 |
| v1 | G2 with `--agent` (spec mode not applied) | `run-g2-2026-11-28` | unchanged | 12/12 | 95 | 1.94 |
| v1 | G2 spec mode | `run-g2-2026-11-28-r2` | unchanged | 12/12 | 288 | 8.43 |
| v1 | G3 workflow | `run-g3-2026-11-28` | unchanged | 12/12 | 410 | 8.01 |
| v2 | G1 prompt-only | `run-g1-2026-11-28-v2` | unchanged | 12/12 | 90 | 2.04 |
| v2 | G2 spec mode | `run-g2-2026-11-28-v2` | unchanged | 12/12 | 257 | 7.72 |
| v2 | G3 workflow | `run-g3-2026-11-28-v2` | unchanged | 12/12 | 403 | 8.02 |
| v2 | G5 subagent team, run 1 | `run-g5-2026-11-28-v2-r1` | unchanged | terminated | 93 | 3.27 |
| v2 | G5 subagent team, run 2 | `run-g5-2026-11-28-v2-r2` | unchanged | 12/12 | 118 | 4.12 |

A v1 row and a v2 row of the same configuration are not a before-and-after measurement: the oracle
differs, the model selection is `auto`, and each row is one run.

- **Oracle v2** amends `SPEC.md` §3.3. In their final reports, three of the four v1 runs flagged
  that check C-10 needs `wfm` to accept removal reports for a deployment it has just dropped, which
  §3.3 forbade. v2 also stops `tools/measure.sh` from counting Python bytecode as built lines. The
  v1 runs are kept as results against v1.
- **G2 with `--agent`**: Kiro CLI ignores `--mode spec` when a custom agent is selected and prints
  a warning, as its [headless documentation](https://kiro.dev/docs/cli/headless/) describes;
  reproduced on 3.7.0. The G2 command now runs
  spec mode without `--agent`.
- **Credits** are read from Kiro's local session records after each run. G1 and G3 figures are
  sums of several entries (G3: 8 entries across the lead session and the workflow step sessions);
  each G2 figure is a single record. In one headless attempt `/usage` reached the model as plain
  text; [Kiro's documentation](https://kiro.dev/docs/cli/headless/) lists interactive slash
  commands as unavailable in headless sessions. The on-disk format is
  undocumented and may change.
- **G4 (Kiro Crew)** has no recorded run. On the test account, Crew's own MCP servers were dropped
  (registry mode), and one unattended task run printed "2/2 tasks passed" with "0/2 verified"
  while making no changes: one run, one host, with a Kiro CLI newer than the versions Crew's tool
  tables were verified on. G4 stays in the repository as a configuration for further testing.
- **G5 run 1** was terminated after 93 s by its own validator's cleanup step (`pkill -f`), which
  matched the run's processes because the prompt text was on the command line; it had finished
  planning and the two parallel builds. Run 2 passes a pointer to `PROMPT.md` instead, and the
  agents stop processes only by PID. G5's credits are the lead session's figure; its subagents'
  records carry no separate figure. G5 follows the team pattern of a published Kiro engineering
  blueprint; one passing run does not validate that pattern.

Licence: Apache-2.0. Author: Andrii Melashchenko.
