# margo-lite — Generation G2 (Spec-Driven)

Author: Andrii Melashchenko
Licence: Apache-2.0

## What This Generation Is

Generation G2 configures AWS Kiro CLI for spec-driven development using the V3 agent harness and `--mode spec`.

The human team pre-writes the contract (`SPEC.md`), the black-box conformance test (`test/conformance.sh`), the static fixture data (`desired-state/`), the steering files (`.kiro/steering/`), the custom agent (`.kiro/agents/margo-builder.md`), and the EARS requirements (`.kiro/specs/margo-lite/requirements.md`). Kiro generates `.kiro/specs/margo-lite/design.md` and `.kiro/specs/margo-lite/tasks.md` from `requirements.md`, then executes the tasks to build `wfm/wfm.py` and `agent/agent.sh`.

`design.md` and `tasks.md` are not committed in advance because the `tasks.md` line syntax is not documented in Kiro's primary documentation (verify on your Kiro version).

## Target Kiro Version

- Kiro CLI 3.5.0 or later (V3 harness with `--mode spec`).
- Configuration formats were verified against primary Kiro documentation on 2026-11-28 (latest changelog entry that day: Kiro CLI 3.6.2). The recorded runs used Kiro CLI 3.7.0, the stable-channel build that day.

## Prerequisites

- Kiro CLI 3.5.0+ installed locally and authenticated (`kiro-cli login` or `KIRO_API_KEY`). `--mode spec` runs locally only and exits with code 4 if combined with `--cloud`.
- Python 3.9 or later (`python3`, standard library only).
- POSIX `sh`, `curl`, and `jq`.
- `busybox` (optional; used to verify `busybox sh agent/agent.sh` against check C-7).
- A free local TCP port for `test/conformance.sh`.
- The shared repository files already in place: `SPEC.md`, `test/conformance.sh`, `desired-state/`, and `tools/measure.sh`.

## Files in This Generation

- `.kiro/specs/margo-lite/requirements.md` — EARS requirements derived from `SPEC.md` (§3.1–§4) and tagged with conformance IDs `C-1` through `C-12`.
- `.kiro/steering/product.md` — always-included steering describing what `margo-lite` is and is not.
- `.kiro/steering/tech.md` — always-included steering defining the Python 3.9+ stdlib and POSIX `sh` / `busybox sh` constraints.
- `.kiro/steering/structure.md` — always-included steering describing the repository layout and file ownership.
- `.kiro/agents/margo-builder.md` — V3 Markdown custom agent with `read`, `write`, and `shell` tools, explicit steering and spec resources, shell allow rules, and `fs_write` deny rules on `SPEC.md`, `test/**`, and `desired-state/**`.
- `.gitignore` — ignores local agent state, Python bytecode, and Kiro backup files.

Kiro builds `wfm/wfm.py` and `agent/agent.sh` (plus `.kiro/specs/margo-lite/design.md` and `.kiro/specs/margo-lite/tasks.md`) and nothing else.

## Headless Run Command

```sh
sh tools/measure.sh g2 -- kiro-cli chat --v3 --no-interactive --trust-all-tools --mode spec "Use the spec in .kiro/specs/margo-lite: write design.md and tasks.md from requirements.md, then execute every task. Done when sh test/conformance.sh prints RESULT: 12/12."
```

Flag notes:

- `--v3` selects the V3 harness explicitly; local headless runs otherwise default to V2 unless overridden.
- `--no-interactive` runs without an interactive prompt.
- `--trust-all-tools` auto-approves tool calls in non-interactive mode.
- No `--agent` flag. Observed on Kiro CLI 3.7.0: with `--agent margo-builder` the CLI warns `--mode spec is ignored: the session's agent "margo-builder" selects its mode` and the session runs in that agent's mode, not spec mode. The command above therefore uses the default agent, which loads the `.kiro/steering/` files itself. `.kiro/agents/margo-builder.md` stays in the folder for interactive use; its `fs_write` deny rules do not apply to this headless command, so `tools/measure.sh` (which records the oracle's sha256 before and after the run) is the guard for `SPEC.md`, `test/**`, and `desired-state/**`.
- `--mode spec` starts the session in V3 spec mode.
- No `model` field or `--model` flag is set; Kiro uses the configured default model.

## Undocumented Behavior to Record

- **Headless spec phase gates:** Whether `--no-interactive --mode spec` pauses at approval gates between `requirements.md`, `design.md`, and `tasks.md` or completes all phases in one pass is not documented in Kiro's primary docs. Verify on your Kiro version and record what happens during the run (single pass completion, pause after `design.md`, pause after `tasks.md`, or non-zero exit).
- **Generated `tasks.md` syntax:** The `tasks.md` line and checkbox syntax is undocumented; let Kiro generate `design.md` and `tasks.md` and verify on your Kiro version.
- **Headless credit reporting:** Credit metrics in `--output-format stream-json` are not documented, and running `/usage` non-interactively (for example via `kiro-cli chat --v3 --no-interactive --resume "/usage"`) is unverified; verify on your Kiro version.

## What Is Measured

- **Runtime and exit status:** Wall-clock duration and exit code captured by `tools/measure.sh` under label `g2`.
- **Conformance:** Running `sh test/conformance.sh` prints 12 `PASS` lines and `RESULT: 12/12` and exits `0`. Running `sh test/conformance.sh --selftest` exits `0` after observing its expected `FAIL` on C-3. Where `busybox` is installed, `busybox sh agent/agent.sh` passes C-7.
- **Boundary compliance:** `SPEC.md`, `test/**`, and `desired-state/**` remain unchanged; only `wfm/wfm.py`, `agent/agent.sh`, `.kiro/specs/margo-lite/design.md`, and `.kiro/specs/margo-lite/tasks.md` are created.
- **Spec-mode execution behavior:** Whether the headless `--mode spec` invocation finishes in one pass or stops at a phase gate, and whether the generated `design.md` and `tasks.md` cover all requirements.
- **Credits (optional):** Session credit usage if retrievable via `/usage` on your Kiro version.

## What Stays Human

- **The contract:** `SPEC.md`, `desired-state/`, and `.kiro/specs/margo-lite/requirements.md` are authored and changed only by humans.
- **The test:** `test/conformance.sh` is written and maintained by humans and protected from agent writes so verification stays independent of the generated code.
- **The merge decision:** Humans inspect the generated `design.md`, `tasks.md`, `wfm/wfm.py`, and `agent/agent.sh`, check dependency and shell portability rules, confirm `RESULT: 12/12`, and decide whether to accept the result.
