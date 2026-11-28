# one-contract-four-plans: one contract, four Kiro configurations

`margo-lite` is a teaching toy in this repository. It is not a Margo profile, proposal or official Margo artifact.

A tiny device-to-fleet-manager loop modelled on a subset of the [Margo](https://margo.org) workload
management API (rc.3), built several times from the **same human-owned contract** and checked by the
**same black-box test**, each time with a different Kiro configuration. The labels G1–G4 are ours;
they are not Kiro's release order.

| Folder | What it is | Who builds `wfm/` and `agent/` |
|---|---|---|
| `contract/SPEC.md` | The contract: API subset, agent behaviour, 12 conformance checks | Human-owned; written with AI assistance and reviewed line by line by the author. Amended once (§3.3, removal reports) after the first runs surfaced a gap; see Runs |
| `reference/` | G0 baseline: a non-Kiro build that passes 12/12, proving the contract is buildable and the test can pass | A general-purpose coding model, checked by running the test |
| `generations/g1-prompt-only/` | Kiro CLI, V2 classic harness: one prompt + `AGENTS.md` | Kiro |
| `generations/g2-spec-driven/` | Kiro CLI 3.x spec mode: human EARS requirements, Kiro writes design and tasks | Kiro |
| `generations/g3-workflow/` | Kiro CLI 3.x Workflows: plan, build loop with two craft reviewers, aggregate, validate | Kiro |
| `generations/g4-crew/` | Kiro Crew 0.13.x: Task Runner build + a long-running conformance bot | Kiro |

What is held constant: `SPEC.md`, `test/conformance.sh`, `desired-state/` (byte-identical in
every folder), and `tools/measure.sh`, which records wall time, whether the test files were
touched, and the conformance result.

What changes: only where the plan lives (a prompt, a spec, a workflow recipe, a bot).

**It is a teaching toy, not a Margo implementation**: no onboarding, identity, TLS, signatures
or bundles, and nothing is installed. Upstream: <https://github.com/margo/specification>. The API subset follows `v1.0.0-rc.3`
(OpenAPI `workload-management-api-1.0.0-rc.3.yaml`), unchanged on `main` at the pinned commit
`cd8039c8b3d3cc5089d28387775cafc3d94913c7` (2026-11-18).

## Runs

Recorded on 28 November 2026 on one Linux host with Kiro CLI 3.7.0 (stable channel that day),
Kiro's default model selection (`auto`), one headless invocation per run and no human
intervention. Each row is a single run: the table describes what happened, it does not rank the
configurations. Every run's `results/*.json`, conformance output and generated code sit at the
tag named in the row (`runs/<label>-<timestamp>/` holds the code).

| Oracle | Configuration | Tag | Test files | Conformance | Wall s | Credits |
|---|---|---|---|---|---|---|
| v1 | G1 prompt-only | `run-g1-2026-11-28` | unchanged | 12/12 | 104 | 2.24 |
| v1 | G2 with `--agent` (spec mode not applied) | `run-g2-2026-11-28` | unchanged | 12/12 | 95 | 1.94 |
| v1 | G2 spec mode | `run-g2-2026-11-28-r2` | unchanged | 12/12 | 288 | 8.43 |
| v1 | G3 workflow | `run-g3-2026-11-28` | unchanged | 12/12 | 410 | 8.01 |
| v2 | G1 prompt-only | `run-g1-2026-11-28-v2` | unchanged | 12/12 | 90 | 2.04 |
| v2 | G2 spec mode | `run-g2-2026-11-28-v2` | unchanged | 12/12 | 257 | 7.72 |
| v2 | G3 workflow | `run-g3-2026-11-28-v2` | unchanged | 12/12 | 403 | 8.02 |

- **Oracle v2** amends `SPEC.md` §3.3: three of the four v1 runs stopped to flag that check C-10
  needs `wfm` to accept removal reports for a deployment it has just dropped, which §3.3 forbade.
  v2 also stops `tools/measure.sh` from counting Python bytecode as built lines. The v1 runs are
  kept as results against v1.
- **G2 with `--agent`**: Kiro CLI ignores `--mode spec` when a custom agent is selected and warns
  so. The G2 command now runs spec mode without `--agent`.
- **Credits** are read from Kiro's local session records after each run (`/usage` does not run in
  a headless session). The on-disk format is undocumented and may change.
- **G4 (Kiro Crew)** has no recorded run yet: on the test account, Crew's own MCP servers were not
  available and an unattended task run made no changes while reporting success. It stays in the
  repository as a configuration for further testing.

Licence: Apache-2.0. Author: Andrii Melashchenko.
