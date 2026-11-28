#!/bin/sh
# PreToolUse hook guard for margo-lite.
# Exits 2 with a stderr message if a write targets SPEC.md, test/*, or desired-state/*.
# Note: Verify the exact PreToolUse stdin JSON payload shape on your installed Kiro CLI version.

if ! command -v jq >/dev/null 2>&1; then
  exit 0
fi

target=$(jq -r '.tool_input.path // .tool_input.file_path // .args.path // empty' 2>/dev/null) || exit 0

if [ -z "$target" ]; then
  exit 0
fi

rel="$target"
case "$rel" in
  "$PWD"/*) rel="${rel#"$PWD"/}" ;;
esac
while [ "${rel#./}" != "$rel" ]; do
  rel="${rel#./}"
done

case "$rel" in
  SPEC.md|test|test/*|desired-state|desired-state/*)
    printf 'Blocked by protect-oracle hook: writes to %s are forbidden (SPEC.md, test/**, and desired-state/** are read-only).\n' "$target" >&2
    exit 2
    ;;
esac

exit 0
