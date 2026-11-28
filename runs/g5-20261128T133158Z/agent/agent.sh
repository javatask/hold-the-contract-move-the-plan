#!/bin/sh
# margo-lite device agent: poll, fetch, pretend to apply, report.
# POSIX sh + curl + jq (plus coreutils sha256sum/awk/date/sleep). Runs under busybox sh.

WFM_URL=${WFM_URL:-http://127.0.0.1:8080}
DEVICE_ID=${DEVICE_ID:-edge-lite-01}
POLL_SECONDS=${POLL_SECONDS:-5}
FAIL_RATE=${FAIL_RATE:-20}
STATE_DIR=${STATE_DIR:-./.agent-state}
ONCE=${ONCE:-0}
WFM_URL=${WFM_URL%/}

mkdir -p "$STATE_DIR/yaml" || exit 1
TMP="$STATE_DIR/tmp.$$"
mkdir -p "$TMP" || exit 1
HELD="$STATE_DIR/held.txt"      # lines: <deploymentId> <digest>
ETAGF="$STATE_DIR/etag"
[ -f "$HELD" ] || : >"$HELD"

trap 'rm -rf "$TMP"; exit 143' TERM
trap 'rm -rf "$TMP"; exit 130' INT

# ---- RNG: LCG, deterministic when SEED is set ----
if [ -n "${SEED:-}" ]; then
    RNG=$(printf '%s' "$SEED" | cksum | cut -d' ' -f1)
    RNG=$(( RNG % 2147483648 ))
else
    RNG=$(od -An -N4 -tu4 /dev/urandom 2>/dev/null | tr -d ' ')
    RNG=${RNG:-$$}
fi
RAND=0
rand_next() { # sets RAND to 0..32767
    RNG=$(( (RNG * 1103515245 + 12345) % 2147483648 ))
    RAND=$(( (RNG / 65536) % 32768 ))
}

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() { # action deploymentId detail
    printf '%s %s %s %s %s\n' "$(now)" "$DEVICE_ID" "$1" "$2" "$3"
}

# names extraction from YAML (opaque bytes; line-based)
dep_name() {
    tr -d '\r' <"$1" | awk '
        /^metadata:[ \t]*$/ { m = 1; next }
        m && /^[^ \t#]/ { m = 0 }
        m && /^[ \t]+name:/ {
            v = $0; sub(/^[ \t]+name:[ \t]*/, "", v); gsub(/^["\047]|["\047]$/, "", v)
            sub(/[ \t]+#.*$/, "", v); print v; exit }'
}
comp_names() {
    tr -d '\r' <"$1" | awk '
        /^[ \t]*components:[ \t]*$/ { c = 1; next }
        c && /^[^ \t#-]/ { c = 0 }
        c && /^[ \t]*-[ \t]+name:/ {
            v = $0; sub(/^[ \t]*-[ \t]+name:[ \t]*/, "", v); sub(/[ \t]+#.*$/, "", v)
            gsub(/^["\047]|["\047]$/, "", v); print v }'
}

# report <id> <manifestVersion> <depName> <names> <overall> <compState> <failIdx> <code> <message>
# Returns 0 if wfm answered 200/201.
report() {
    _code=$(jq -n --arg id "$1" --argjson v "$2" --arg dn "$3" --arg names "$4" \
        --arg st "$5" --arg cs "$6" --argjson fi "$7" --arg ec "$8" --arg em "$9" '
        ($names | split("\n") | map(select(length > 0))) as $n
        | {deploymentId: $id, adoptedManifestVersion: $v,
           status: ({state: $st} + (if $fi >= 0 then {error: {code: $ec, source: $dn, message: $em}} else {} end)),
           components: ($n | to_entries | map(
               if .key == $fi
               then {name: .value, state: "failed", error: {code: $ec, source: .value, message: $em}}
               else {name: .value, state: $cs} end))}' |
        curl -sS -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
            --data-binary @- "$WFM_URL/api/v1/deployments/$1/status" 2>/dev/null) || _code=000
    case "$_code" in
        200|201) return 0 ;;
    esac
    log report-error "$1" "http=$_code state=$5"
    return 1
}

sha_of() { sha256sum "$1" | cut -d' ' -f1; }

held_set() { # id digest
    { grep -v "^$1 " "$HELD"; printf '%s %s\n' "$1" "$2"; } >"$HELD.new" 2>/dev/null
    mv "$HELD.new" "$HELD"
}
held_del() {
    grep -v "^$1 " "$HELD" >"$HELD.new" 2>/dev/null
    mv "$HELD.new" "$HELD"
}

# apply one deployment; returns 0 when all reports accepted
process_dep() { # id digest url ver
    _id=$1; _dg=$2; _url=$3; _ver=$4
    case "$_url" in
        http://*|https://*) _full=$_url ;;
        *) _full=$WFM_URL$_url ;;
    esac
    _f="$TMP/dep.yaml"
    _code=$(curl -sS -o "$_f" -w '%{http_code}' "$_full" 2>/dev/null) || _code=000
    if [ "$_code" != "200" ]; then
        log fetch-error "$_id" "http=$_code"
        return 1
    fi
    _names=$(comp_names "$_f")
    _dn=$(dep_name "$_f")
    [ -n "$_dn" ] || _dn=$_id
    _got="sha256:$(sha_of "$_f")"
    if [ "$_got" != "$_dg" ]; then
        log digest-mismatch "$_id" "want=$_dg got=$_got"
        report "$_id" "$_ver" "$_dn" "$_names" failed installed 0 DIGEST_MISMATCH \
            "digest of fetched YAML does not match manifest" || return 1
        log report "$_id" "failed DIGEST_MISMATCH"
        return 0
    fi
    cp "$_f" "$STATE_DIR/yaml/$_id.yaml"
    log fetched "$_id" "$_dg"
    report "$_id" "$_ver" "$_dn" "$_names" installing installing -1 "" "" || return 1
    log report "$_id" installing
    rand_next
    _draw=$(( RAND % 100 ))
    if [ "$_draw" -lt "$FAIL_RATE" ]; then
        _cnt=$(printf '%s\n' "$_names" | grep -c .)
        [ "$_cnt" -gt 0 ] || _cnt=1
        rand_next
        _idx=$(( RAND % _cnt ))
        report "$_id" "$_ver" "$_dn" "$_names" failed installed "$_idx" SIMULATED_FAILURE \
            "simulated install failure" || return 1
        log report "$_id" "failed SIMULATED_FAILURE draw=$_draw"
    else
        report "$_id" "$_ver" "$_dn" "$_names" installed installed -1 "" "" || return 1
        log report "$_id" "installed draw=$_draw"
    fi
    held_set "$_id" "$_dg"
    return 0
}

process_removed() { # id ver
    _id=$1; _ver=$2
    _y="$STATE_DIR/yaml/$_id.yaml"
    if [ -f "$_y" ]; then
        _names=$(comp_names "$_y"); _dn=$(dep_name "$_y")
    else
        _names=""; _dn=""
    fi
    [ -n "$_dn" ] || _dn=$_id
    [ -n "$_names" ] || _names=$_dn
    report "$_id" "$_ver" "$_dn" "$_names" removing removing -1 "" "" || return 1
    log report "$_id" removing
    report "$_id" "$_ver" "$_dn" "$_names" removed removed -1 "" "" || return 1
    log report "$_id" removed
    held_del "$_id"
    rm -f "$_y"
    return 0
}

cycle() {
    _inm=""
    [ -s "$ETAGF" ] && _inm=$(cat "$ETAGF")
    rm -f "$TMP/hdr" "$TMP/body"
    if [ -n "$_inm" ]; then
        _code=$(curl -sS -D "$TMP/hdr" -o "$TMP/body" -w '%{http_code}' \
            -H "If-None-Match: $_inm" "$WFM_URL/api/v1/deployments" 2>"$TMP/err") || _code=000
    else
        _code=$(curl -sS -D "$TMP/hdr" -o "$TMP/body" -w '%{http_code}' \
            "$WFM_URL/api/v1/deployments" 2>"$TMP/err") || _code=000
    fi
    case "$_code" in
        304) log no-change - "etag=$_inm"; return 0 ;;
        200) ;;
        000) log error - "transport error: $(tr '\n' ' ' <"$TMP/err")"; return 1 ;;
        *) log error - "http=$_code"; return 1 ;;
    esac
    _ver=$(jq -r '.manifestVersion' "$TMP/body" 2>/dev/null)
    case "$_ver" in
        ''|null|*[!0-9]*) log error - "invalid manifest"; return 1 ;;
    esac
    _etag=$(tr -d '\r' <"$TMP/hdr" | awk -F: 'tolower($1)=="etag"{sub(/^[^:]*:[ \t]*/,""); v=$0} END{print v}')
    jq -r '.deployments[] | "\(.deploymentId) \(.digest) \(.url)"' "$TMP/body" >"$TMP/list" 2>/dev/null
    jq -r '.deployments[].deploymentId' "$TMP/body" >"$TMP/ids" 2>/dev/null
    _ok=0
    while read -r _did _ddg _durl; do
        [ -n "$_did" ] || continue
        if grep -qx "$_did $_ddg" "$HELD"; then continue; fi
        process_dep "$_did" "$_ddg" "$_durl" "$_ver" || _ok=1
    done <"$TMP/list"
    cut -d' ' -f1 "$HELD" >"$TMP/heldids"
    while read -r _hid; do
        [ -n "$_hid" ] || continue
        if grep -Fxq "$_hid" "$TMP/ids"; then continue; fi
        process_removed "$_hid" "$_ver" || _ok=1
    done <"$TMP/heldids"
    if [ "$_ok" -eq 0 ] && [ -n "$_etag" ]; then
        printf '%s\n' "$_etag" >"$ETAGF"
        log synced - "manifestVersion=$_ver etag=$_etag"
    fi
    return "$_ok"
}

while :; do
    cycle
    if [ "$ONCE" = "1" ]; then
        rm -rf "$TMP"
        exit 0
    fi
    sleep "$POLL_SECONDS" &
    wait $!
done
