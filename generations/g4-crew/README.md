> **Not part of the series: this configuration could not run on the account used (see status).**

# margo-lite — Generation 4 (G4): Kiro Crew

- Author: Andrii Melashchenko
- Licence: Apache-2.0

## What this generation is

This directory configures Generation G4 ("crew") of the `margo-lite` teaching toy using Kiro Crew.

No G4 run is recorded; see Status below and the root README, section Runs. Kiro Crew runs a local Gateway (`http://localhost:5476`) that drives `kiro-cli` over the Agent Client Protocol (`acp`).

This generation covers two operating modes against the same contract (`SPEC.md`) and black-box test (`test/conformance.sh`):

1. **One-shot Task Runner build (designed to run headless)**: `kirocrew run TASK.md` instructs Crew's Task Runner to build `wfm/wfm.py` and `agent/agent.sh` from `SPEC.md` and verify them with `sh test/conformance.sh`.
2. **Long-running conformance bot (`margo-conformance-bot`)**: a persistent bot whose charter (`BOT-CHARTER.md`) a human pastes into the Kiro Crew Bots UI. When asked or on a daily schedule, the bot runs `sh test/conformance.sh` in its own Git worktree and posts a one-paragraph status report.

Kiro Crew 0.13.x does not provide a documented repository-file format for declaring bots or charters as code. The UI supports exporting and importing `.kirobot` files, whose schema is not documented, and `POST /v1/crew/bots` is marked Planned. `BOT-CHARTER.md` is therefore plain Markdown for manual entry in the Bots UI; verify on your Kiro version whether repo-based bot declaration has been added.

## Target version range

- **Kiro Crew**: `0.13.x` (pinned install below uses `0.13.1`, Apache-2.0).
- **Kiro CLI**: V3-capable release providing the `acp` command (for example, Kiro CLI `3.6.x`), installed and authenticated on the Gateway host.

## Prerequisites

- **Python 3.12+** on the Gateway host (runtime floor for Kiro Crew; `wfm/wfm.py` itself must run on Python 3.9+ standard library only).
- **Kiro CLI** installed on the Gateway host with the `acp` command available and logged in (`kiro-cli login` or `KIRO_API_KEY`).
- **POSIX `sh`, `curl`, `jq`** for `agent/agent.sh` and `test/conformance.sh`, plus **Git** for bot worktrees.
- **`busybox`** (optional, used by the `busybox sh agent/agent.sh` check in `SPEC.md`).
- **Node.js 22+** only if building the Kiro Crew dashboard from source (not required for the CLI installer).

### Install and start Kiro Crew

Install the pinned release:

```sh
curl -fsSL https://download.crew.kiro.dev/cli.sh | sh -s -- --version 0.13.1
```

Run the interactive setup wizard and host check:

```sh
kirocrew setup
kirocrew doctor
```

Start the Gateway (listens on `http://localhost:5476`):

```sh
kirocrew gateway
```

Notes on operating the Gateway:

- `kirocrew` commands exit with code `3` if the Gateway is not running.
- The Gateway host is a single point of operation and failure.
- Crew state (bot memory, notes, sessions, worktrees) is local operational state and is not a backup. Keep the authoritative contract, tests, and merged code in Git.

### Host permission rules

Kiro CLI permission rules are stored outside the repository in `~/.kiro/settings/permissions.yaml` (user scope) or `~/.kiro/workspace-roots/<hash>/permissions.yaml` (workspace scope). Before running any Kiro Crew build or bot against this repository, add a deny rule blocking writes to the human-owned files:

```yaml
rules:
  - capability: fs_write
    match: ["SPEC.md", "test/**", "desired-state/**"]
    effect: deny
```

Rules evaluate with deny-overrides (`deny > ask > allow > evaluate`). If you also define a custom Kiro agent under `~/.kiro/agents/`, include the same `permissions.rules` deny entry in that agent file and check it with `kirocrew agent validate`.

Do not hardcode a model identifier in repository files; select or configure the model in your Kiro Crew / Kiro CLI setup.

## Headless build command (Mode a)

Copy this folder out as its own Git repository and, with `kirocrew gateway` running in another terminal or service, run the measured one-shot build from its root:

```sh
sh tools/measure.sh g4 -- kirocrew run TASK.md
```

`AGENTS.md` is placed at the repository root and is always included by Kiro CLI. `TASK.md` defines the build goal, constraints, allowed output paths, protected paths, and acceptance criteria.

If your Gateway requires non-interactive tool approval configuration for unattended runs (such as `--approval reads` or `--approval yolo` with a non-default `KIROCREW_HOME`), verify on your Kiro version how `kirocrew run` interacts with your Gateway approval mode before running unattended.

Done means `wfm/wfm.py` and `agent/agent.sh` exist, no other project files were created or modified, and `sh test/conformance.sh` prints `RESULT: 12/12` and exits `0` (with `sh test/conformance.sh --selftest` also exiting `0`).

## Setting up the conformance bot (Mode b)

Because bots cannot be declared in a repository file in Kiro Crew 0.13.x:

1. Open the Kiro Crew UI at `http://localhost:5476` and go to **Bots -> New bot** (or ask in chat to create a bot).
2. Name the bot `margo-conformance-bot`.
3. Under **Advanced settings**, set the bot's workspace to this repository. Do not copy a hardcoded model identifier from this repo; select an available model in your Kiro setup.
4. Paste the contents of `BOT-CHARTER.md` into the bot's instructions/charter and configure a daily schedule if desired.
5. Review the bot's permission mode: in Kiro Crew 0.13.x, newly created UI bots start in **Trust** mode (imported bots start in **Normal** mode). Enforce the host `permissions.yaml` deny rule above and confirm approval settings match `BOT-CHARTER.md`. Verify exact UI field names on your Kiro version.

### Worktree and branch isolation

In Kiro Crew 0.12.0+, a bot assigned to a Git repository receives its own Git working tree and branch (using `agent.member_branch_prefix`, default `crew/`), created from the repository's default branch (or current `HEAD`) and reused on subsequent runs.

- Neither bot memory isolation nor the separate Git working tree and `crew/` branch is a filesystem permission boundary.
- Merging the bot's `crew/` branch into the main branch is a human step. The bot must never merge branches.

## What is measured

`sh tools/measure.sh g4 -- kirocrew run TASK.md` wraps the headless build run to record comparable outputs across generations:

- Elapsed wall-clock time and exit code of the `kirocrew run TASK.md` command.
- Oracle integrity: whether Kiro produced only `wfm/wfm.py` and `agent/agent.sh` and left `SPEC.md`, `test/**`, and `desired-state/**` unmodified.
- Conformance result: running `sh test/conformance.sh` against the produced files (expected output `RESULT: 12/12`, exit code `0`), `sh test/conformance.sh --selftest` (exit code `0`), and `busybox sh agent/agent.sh` for check C-7 where `busybox` is installed.

Credit and token usage: Kiro CLI 3.1.0+ exposes session credit usage via `/usage`, while end-of-run credit reporting in headless or `kirocrew run` output is not documented in the 2026-11-28 reference docs; verify on your Kiro version how to collect credit totals after a run.

## Status

Dropped; not one of the four steps in [EVOLUTION.md](../../EVOLUTION.md). Observed outside the recorded runs, so no tag: on the account used for these runs, an administrator-managed MCP registry dropped Crew's own MCP servers, and one unattended task run (one smoke task, one host, with a Kiro CLI newer than the versions Crew's tool tables were verified on) printed "2/2 tasks passed" with "0/2 verified" while the requested file was not created. A second, manual attempt by the author also failed. No G4 number exists. The configuration files stay here as the record of that attempt.

## What stays human

Across all generations in this repository, three responsibilities remain human-owned and outside Kiro's authority:

1. **The contract**: `SPEC.md` and `desired-state/**` are authored and revised by humans. If Kiro or `margo-conformance-bot` identifies an ambiguity or requirement gap, it may propose a change to `SPEC.md` for human review but must never edit `SPEC.md` directly or store requirement overrides in bot Notes.
2. **The test**: `test/conformance.sh` is written and maintained by humans as the shared black-box conformance test across all generations. Kiro must not edit it to make a build pass.
3. **The merge decision**: A human inspects the diff (including any work on a bot's `crew/` branch), verifies `sh test/conformance.sh` passes (`RESULT: 12/12`), and decides whether to merge.

## Files in this workspace

- `README.md`: setup, run instructions, and boundaries for Generation G4.
- `TASK.md`: Task Runner goal file passed to `kirocrew run TASK.md`.
- `BOT-CHARTER.md`: plain Markdown charter to paste into the Kiro Crew Bots UI for `margo-conformance-bot`.
- `AGENTS.md`: workspace build rules always included by Kiro CLI.
- `.gitignore`: ignores runtime state and temporary files.
- `SPEC.md`, `desired-state/`, `test/conformance.sh`, `tools/measure.sh`: human-owned contract, test fixture, conformance test, and measurement wrapper (pre-existing, read-only for Kiro).

## Sources

Kiro documentation pages the statements above rest on (checked 2026-11-28):

- <https://kiro.dev/docs/crew/installation/>
- <https://kiro.dev/docs/crew/bots/>
- <https://kiro.dev/docs/crew/features/task-runner/>
- <https://kiro.dev/docs/permissions/>
