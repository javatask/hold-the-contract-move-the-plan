# one-contract-four-plans: one contract, four Kiro configurations

`margo-lite` is a teaching toy in this repository. It is not a Margo profile, proposal or official Margo artifact.

A tiny device-to-fleet-manager loop modelled on a subset of the [Margo](https://margo.org) workload
management API (rc.3), built several times from the **same human-owned contract** and checked by the
**same black-box test**, each time with a different Kiro configuration. The labels G1–G4 are ours;
they are not Kiro's release order.

| Folder | What it is | Who builds `wfm/` and `agent/` |
|---|---|---|
| `contract/SPEC.md` | The contract: API subset, agent behaviour, 12 conformance checks | Human-owned; drafted with AI assistance and fixed before any Kiro run |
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
or bundles, and nothing is installed. Upstream: <https://github.com/margo/specification>, pinned
at `cd8039c8b3d3cc5089d28387775cafc3d94913c7`.

Licence: Apache-2.0. Author: Andrii Melashchenko.
