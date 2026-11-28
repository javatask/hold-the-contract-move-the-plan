---
inclusion: always
---

# Product Context: margo-lite

## What margo-lite Is

`margo-lite` is a small teaching program that implements a device-to-fleet-manager reconciliation loop shaped after the Margo Workload Fleet Management (WFM) API (`workload-management-api-1.0.0-rc.3.yaml` and `deployment-status.md`, upstream `github.com/margo/specification`, branch `pre-draft`, commit `cd8039c8b3d3cc5089d28387775cafc3d94913c7`).

Its purpose is comparison across generations of the AWS Kiro coding tool: every generation builds the same two components from the same contract (`SPEC.md`) and is verified by the same black-box test (`test/conformance.sh`).

## What margo-lite Is Not

`margo-lite` is not a production Margo implementation. It does not:

- Install or run real workloads or containers.
- Verify cryptographic signatures.
- Perform device onboarding or manage device identity.
- Use TLS.
- Implement Margo bundle objects or `Accept` header content negotiation.

## Deliverables and Boundaries

- Kiro builds `wfm/wfm.py` and `agent/agent.sh` (plus `.kiro/specs/margo-lite/design.md` and `.kiro/specs/margo-lite/tasks.md` in spec mode), and nothing else.
- `SPEC.md`, `test/**`, and `desired-state/**` are fixed human-authored inputs and must never be edited.
- Done means `sh test/conformance.sh` prints 12 `PASS` lines and `RESULT: 12/12` and exits `0`, `sh test/conformance.sh --selftest` exits `0`, and `busybox sh agent/agent.sh` passes C-7 where `busybox` is available.
