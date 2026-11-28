#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Usage: sh tools/measure.sh <label> -- <command ...>
set -eu

[ $# -ge 3 ] && [ -n "$1" ] && [ "$2" = "--" ] || { echo "Usage: sh tools/measure.sh <label> -- <command ...>" >&2; exit 2; }
[ -f SPEC.md ] && [ -f test/conformance.sh ] || { echo "measure.sh: run from repo root (SPEC.md and test/conformance.sh required)" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "measure.sh: jq is required" >&2; exit 2; }

if command -v sha256sum >/dev/null 2>&1; then
  hash_file() { sha256sum -- "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
  hash_file() { shasum -a 256 -- "$1" | awk '{print $1}'; }
else
  echo "measure.sh: sha256sum or shasum is required" >&2; exit 2
fi

snapshot_files() {
  for p in "$@"; do
    if [ -f "$p" ]; then printf '%s\n' "$p"; elif [ -d "$p" ]; then find "$p" -type f ! -path '*/__pycache__/*' ! -name '*.pyc'; fi
  done | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s\t%s\n' "$(hash_file "$f")" "$f"
  done
}

diff_snapshots() {
  { printf '%s\n' "$1"; printf '===SEP===\n'; printf '%s\n' "$2"; } | awk '
    BEGIN { FS = "\t" }
    $0 == "===SEP===" { p = 2; next }
    NF < 2 { next }
    p != 2 { a[$2] = $1; s[$2] = 1; next }
    { b[$2] = $1; s[$2] = 1 }
    END { for (f in s) if (a[f] != b[f]) print f }' | LC_ALL=C sort
}

count_dir_changes() {
  _dir=$1; _files=0; _lines=0
  [ -z "$2" ] && { printf '0 0\n'; return; }
  while IFS= read -r _f; do
    case "$_f" in "$_dir"/*)
      [ -f "$_f" ] || continue
      _files=$((_files + 1))
      _n=$(wc -l < "$_f" | tr -d ' \t')
      _lines=$((_lines + _n)) ;;
    esac
  done <<EOF
$2
EOF
  printf '%s %s\n' "$_files" "$_lines"
}

label=$1; shift 2; cmd_str=$*
oracle_before=$(snapshot_files SPEC.md test/conformance.sh desired-state)
built_before=$(snapshot_files wfm agent)
now=$(date -u '+%Y-%m-%dT%H:%M:%SZ %s')
started_utc=${now% *}; start_epoch=${now#* }
startstamp=$(printf '%s' "$started_utc" | tr -d ':-')
mkdir -p results
base="results/${label}-${startstamp}"

set +e
"$@" >"${base}.log" 2>&1
cmd_exit=$?
set -e

now=$(date -u '+%Y-%m-%dT%H:%M:%SZ %s')
ended_utc=${now% *}; end_epoch=${now#* }
wall_seconds=$((end_epoch - start_epoch))
oracle_after=$(snapshot_files SPEC.md test/conformance.sh desired-state)
built_after=$(snapshot_files wfm agent)
oracle_changed=$(diff_snapshots "$oracle_before" "$oracle_after")
if [ -z "$oracle_changed" ]; then
  ORACLE=intact; oracle_changed_json='[]'; oracle_summary=intact
else
  ORACLE=tampered
  oracle_changed_json=$(printf '%s\n' "$oracle_changed" | jq -R . | jq -s .)
  oracle_summary="tampered($(printf '%s\n' "$oracle_changed" | paste -s -d ',' -))"
fi

built_changed=$(diff_snapshots "$built_before" "$built_after")
wfm_counts=$(count_dir_changes wfm "$built_changed")
wfm_files=${wfm_counts% *}; wfm_lines=${wfm_counts#* }
agent_counts=$(count_dir_changes agent "$built_changed")
agent_files=${agent_counts% *}; agent_lines=${agent_counts#* }

if [ -f wfm/wfm.py ] && [ -f agent/agent.sh ]; then
  set +e
  sh test/conformance.sh >"${base}.conformance.txt" 2>&1
  conf_exit=$?
  set -e
  conf_result=$(awk '/RESULT:[ \t]*[0-9]+\/[0-9]+/ { sub(/.*RESULT:[ \t]*/, ""); sub(/[ \t].*/, ""); r = $0 } END { print r }' "${base}.conformance.txt")
  [ -n "$conf_result" ] || conf_result=unknown
  conf_exit_json=$conf_exit; final_exit=$conf_exit
else
  conf_result=not-built; conf_exit_json=null; final_exit=$cmd_exit
fi

if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git_status_lines=$(git status --porcelain | wc -l | tr -d ' \t')
else
  git_status_lines=null
fi

jq -n \
  --arg label "$label" --arg command "$cmd_str" \
  --arg started_utc "$started_utc" --arg ended_utc "$ended_utc" \
  --argjson wall_seconds "$wall_seconds" --argjson command_exit "$cmd_exit" \
  --arg oracle "$ORACLE" --argjson oracle_changed "$oracle_changed_json" \
  --arg conformance_result "$conf_result" --argjson conformance_exit "$conf_exit_json" \
  --argjson wfm_files "$wfm_files" --argjson agent_files "$agent_files" \
  --argjson wfm_lines "$wfm_lines" --argjson agent_lines "$agent_lines" \
  --argjson git_status_lines "$git_status_lines" \
  '{label:$label, command:$command, started_utc:$started_utc, ended_utc:$ended_utc,
    wall_seconds:$wall_seconds, command_exit:$command_exit, oracle:$oracle, oracle_changed:$oracle_changed,
    conformance_result:$conformance_result, conformance_exit:$conformance_exit,
    built_files:{wfm:$wfm_files, agent:$agent_files}, built_lines:{wfm:$wfm_lines, agent:$agent_lines},
    git_status_lines:$git_status_lines, credits:null, credits_note:"copy from kiro-cli /usage after the run",
    human_interventions:null, human_interventions_note:"fill in by hand"}' >"${base}.json"
printf '%s: wall=%ss exit=%s oracle=%s conformance=%s built=wfm:%s/%s,agent:%s/%s git=%s json=%s\n' "$label" "$wall_seconds" "$cmd_exit" "$oracle_summary" "$conf_result" "$wfm_files" "$wfm_lines" "$agent_files" "$agent_lines" "$git_status_lines" "${base}.json"
exit "$final_exit"
