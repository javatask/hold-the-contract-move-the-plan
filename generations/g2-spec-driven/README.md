# margo-lite — Generation 2 (G2): Spec Mode on Kiro CLI 3.x

## What this generation is

Generation G2 configures Kiro CLI for spec-driven development in spec mode (`--mode spec`) on the V3 agent harness.

Humans pre-write:

- the contract (`SPEC.md`);
- the black-box conformance test (`test/conformance.sh`);
- the static fixture data (`desired-state/`);
- the steering files (`.kiro/steering/`);
- the custom agent (`.kiro/agents/margo-builder.md`), kept for interactive use;
- the EARS requirements (`.kiro/specs/margo-lite/requirements.md`).

Kiro generates `design.md` and `tasks.md` (both under `.kiro/specs/margo-lite/`) from `requirements.md`, then executes the tasks to build `wfm/wfm.py` and `agent/agent.sh`.

`design.md` and `tasks.md` are not committed in advance because the `tasks.md` line syntax is not documented in Kiro's primary documentation (verify on your Kiro version).

## Target Kiro version

- Kiro CLI 3.5.0 or later (V3 harness with `--mode spec`).
- Configuration formats were verified against primary Kiro documentation on 2026-11-28 (latest changelog entry that day: Kiro CLI 3.6.2). The recorded runs used Kiro CLI 3.7.0, the stable-channel build that day.

## Prerequisites

- Kiro CLI 3.5.0+ installed locally and authenticated (`kiro-cli login` or `KIRO_API_KEY`). `--mode spec` runs locally only and exits with code 4 if combined with `--cloud`.
- Python 3.9 or later (`python3`, standard library only).
- POSIX `sh`, `curl`, and `jq`.
- `busybox` (optional; used to verify `busybox sh agent/agent.sh` against check C-7).
- A free local TCP port for `test/conformance.sh`.
- The shared repository files already in place: `SPEC.md`, `test/conformance.sh`, `desired-state/`, and `tools/measure.sh`.

## Files in this generation

- `.kiro/specs/margo-lite/requirements.md`: EARS requirements derived from `SPEC.md` (§3.1–§4) and tagged with conformance IDs `C-1` through `C-12`.
- `.kiro/steering/product.md`: always-included steering describing what `margo-lite` is and is not.
- `.kiro/steering/tech.md`: always-included steering defining the Python 3.9+ stdlib and POSIX `sh` / `busybox sh` constraints.
- `.kiro/steering/structure.md`: always-included steering describing the repository layout and file ownership.
- `.kiro/agents/margo-builder.md`: V3 Markdown custom agent with `read`, `write`, and `shell` tools, explicit steering and spec resources, shell allow rules, and `fs_write` deny rules on `SPEC.md`, `test/**`, and `desired-state/**`. Not used by the headless command below.
- `.gitignore`: ignores local agent state, Python bytecode, and Kiro backup files.

Kiro is asked to build `wfm/wfm.py` and `agent/agent.sh` plus `.kiro/specs/margo-lite/design.md` and `.kiro/specs/margo-lite/tasks.md`. In one recorded run Kiro also wrote its own spec metadata file, `.kiro/specs/margo-lite/.config.kiro`.

## Headless run command

Copy this folder out as its own Git repository, as the recorded runs did, and run the command from its root:

```sh
sh tools/measure.sh g2 -- kiro-cli chat --v3 --no-interactive --trust-all-tools --mode spec "Use the spec in .kiro/specs/margo-lite: write design.md and tasks.md from requirements.md, then execute every task. Done when sh test/conformance.sh prints RESULT: 12/12."
```

Flag notes:

- `--v3` selects the V3 harness explicitly. Without an engine flag or setting, Kiro CLI 3.7.0's help says a headless run uses "v2 with --no-interactive or piped stdin (v3 with --trust-all-tools)"; passing `--v3` removes the dependency on that rule.
- `--no-interactive` runs without an interactive prompt.
- `--trust-all-tools` auto-approves tool calls in non-interactive mode.
- No `--agent` flag. Observed on Kiro CLI 3.7.0, as the headless documentation describes: with `--agent margo-builder` the CLI warns `--mode spec is ignored: the session's agent "margo-builder" selects its mode` and the session runs in that agent's mode, not spec mode.
- Without `--agent`, the session uses the default agent, which loads the `.kiro/steering/` files itself (seen in the session record of a recorded run). The custom agent's `fs_write` deny rules therefore do not apply to this command. `tools/measure.sh` records the oracle's sha256 before and after the run, so it detects a change to `SPEC.md`, `test/**` or `desired-state/**`; it does not prevent one.
- `--mode spec` starts the session in spec mode.
- No model is set; Kiro uses its default model selection.

## Undocumented behaviour to verify

- **Headless spec phase gates:** Kiro's primary docs do not say whether `--no-interactive --mode spec` pauses at approval gates between `requirements.md`, `design.md` and `tasks.md`. Observed on Kiro CLI 3.7.0, one run: the headless run wrote all three spec files and built the code without stopping. With no TTY this says nothing about gates when one is attached; verify on your Kiro version.
- **Generated `tasks.md` syntax:** The `tasks.md` line and checkbox syntax is undocumented; let Kiro generate `design.md` and `tasks.md` and verify on your Kiro version.
- **Headless credit reporting:** Credit metrics in `--output-format stream-json` are not documented. In one headless attempt, `/usage` (sent as `kiro-cli chat --v3 --no-interactive --resume "/usage"`) reached the model as plain text. For the recorded runs, credits were read from Kiro's local session record, whose format is undocumented; see the root README, section Runs.

## What is measured

- **Runtime and exit status:** Wall-clock duration and exit code captured by `tools/measure.sh` under label `g2`.
- **Conformance:** Running `sh test/conformance.sh` prints 12 `PASS` lines and `RESULT: 12/12` and exits `0`. Running `sh test/conformance.sh --selftest` exits `0` after observing its expected `FAIL` on C-3. Where `busybox` is installed, `busybox sh agent/agent.sh` passes C-7.
- **Oracle integrity:** `SPEC.md`, `test/**` and `desired-state/**` keep their sha256; the files Kiro creates are `wfm/wfm.py`, `agent/agent.sh` and the spec files listed above.
- **Spec-mode execution behaviour:** Whether the headless `--mode spec` invocation finishes in one pass or stops at a phase gate, and whether the generated `design.md` and `tasks.md` cover all requirements.
- **Credits:** read after the run from Kiro's local session record.

Recorded results for this configuration are in the root README, section Runs.

## This step

Step 2. Builds on G1; changes: the requirements, design and tasks become files (human EARS requirements; Kiro-written design and task list). Reason (design, external): [Kiro Specs](https://kiro.dev/docs/specs/) describes reviewing requirements and design before code. Observed: with `--agent` set, Kiro CLI ignored spec mode (`run-g2-2026-11-28`). Also observed: both G2 runs on oracle v1 flagged the §3.3 / C-10 conflict (check C-10 needs removal reports that `SPEC.md` §3.3 forbade) in their final reports (`run-g2-2026-11-28`, which ran with `--agent` and so not in spec mode, and `run-g2-2026-11-28-r2`); this is reported per run, not attributed to spec mode, and the reports are kept in the author's session records, not in the tags. See [EVOLUTION.md](../../EVOLUTION.md).

## What stays human

- **The contract:** `SPEC.md`, `desired-state/`, and `.kiro/specs/margo-lite/requirements.md` are authored and changed only by humans.
- **The test:** `test/conformance.sh` is written and maintained by humans so verification stays independent of the generated code. Interactive sessions with the custom agent protect it with `fs_write` deny rules; for the headless command, `tools/measure.sh` records whether it changed.
- **The merge decision:** Humans inspect the generated `design.md`, `tasks.md`, `wfm/wfm.py`, and `agent/agent.sh`, check dependency and shell portability rules, confirm `RESULT: 12/12`, and decide whether to accept the result.

## Sources

Kiro documentation pages the statements above rest on (checked 2026-11-28):

- <https://kiro.dev/docs/cli/headless/>
- <https://kiro.dev/docs/specs/>
- <https://kiro.dev/changelog/cli/>

## Author and licence

- Author: Andrii Melashchenko
- Licence: Apache-2.0
