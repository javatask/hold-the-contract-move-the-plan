Read SPEC.md and inspect desired-state/ to understand the contract and input fixtures.

Build the two deliverables specified in SPEC.md and nothing else:
1. wfm/wfm.py using Python 3.9+ standard library only (no third-party packages).
2. agent/agent.sh using POSIX sh, curl, and jq only (no bash-specific syntax; must also run under busybox sh).

Do not edit SPEC.md, anything under test/, or anything under desired-state/.

After writing wfm/wfm.py and agent/agent.sh, run `sh test/conformance.sh`. If any check fails, diagnose the failure, fix wfm/wfm.py or agent/agent.sh, and re-run `sh test/conformance.sh` until it prints `RESULT: 12/12` and exits 0. If `busybox` is installed, also verify that `busybox sh -n agent/agent.sh` succeeds.

Once `sh test/conformance.sh` prints `RESULT: 12/12` and exits 0, confirm no background wfm or agent processes are left running, stop, and report the created files and the final test output.
