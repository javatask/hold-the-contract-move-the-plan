#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# margo-lite device agent: poll, fetch, pretend to apply, report. POSIX sh + curl + jq.

WFM_URL=${WFM_URL:-http://127.0.0.1:8080}
DEVICE_ID=${DEVICE_ID:-edge-lite-01}
POLL_SECONDS=${POLL_SECONDS:-5}
FAIL_RATE=${FAIL_RATE:-20}
STATE_DIR=${STATE_DIR:-./.agent-state}
ONCE=${ONCE:-0}
SEED=${SEED:-}

mkdir -p "$STATE_DIR/yaml" || exit 1
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

DRAW_N=0

log() { # action deploymentId detail
    printf '%s %s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$DEVICE_ID" "$1" "${2:--}" "${3:-}"
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

# draw: succeeds (returns 0) when this deployment should fail
draw_fail() {
    DRAW_N=$((DRAW_N + 1))
    if [ -n "$SEED" ]; then
        _s=$((SEED * 1000 + DRAW_N))
    else
        _s=$(($(date +%s) + $$ + DRAW_N))
    fi
    _r=$(awk -v s="$_s" 'BEGIN { srand(s); print int(rand() * 100) }')
    [ "$_r" -lt "$FAIL_RATE" ]
}

# yaml_components FILE -> one component name per line
yaml_components() {
    awk '
        { sub(/#.*/, ""); if ($0 ~ /^[ \t]*$/) next
          match($0, /^ */); ind = RLENGTH; s = $0; sub(/^ +/, "", s); sub(/[ \t]+$/, "", s) }
        s == "components:" { inc = 1; cind = ind; next }
        inc {
            if (ind < cind || (ind == cind && s !~ /^-/)) { inc = 0; next }
            if (s ~ /^- +name *:/) {
                sub(/^- +name *: */, "", s); gsub(/^["\047]|["\047]$/, "", s); print s
            }
        }' "$1"
}

# yaml_name FILE -> metadata.name
yaml_name() {
    awk '
        { sub(/#.*/, ""); if ($0 ~ /^[ \t]*$/) next }
        /^metadata:/ { m = 1; next }
        /^[^ ]/ { m = 0 }
        m && /^[ ]+name *:/ { s = $0; sub(/^[ ]+name *: */, "", s); sub(/[ \t]+$/, "", s)
            gsub(/^["\047]|["\047]$/, "", s); print s; exit }' "$1"
}

# post_report ID VERSION OVERALL NAMEFILE FAILED_COMP CODE SOURCE MESSAGE
# NAMEFILE lists component names; every component gets state per the args:
#   failed comp -> failed, others -> OTHER (global REPORT_OTHER)
post_report() {
    _id=$1 _ver=$2 _state=$3 _names=$4 _fc=$5 _code=$6 _src=$7 _msg=$8
    jq -Rn --arg id "$_id" --argjson ver "$_ver" --arg st "$_state" --arg other "$REPORT_OTHER" \
        --arg fc "$_fc" --arg code "$_code" --arg src "$_src" --arg msg "$_msg" '
        [inputs | select(length > 0)] as $names
        | ($names | map(. as $n
            | if $n == $fc then {name: $n, state: "failed", error: {code: $code, source: $n, message: $msg}}
              else {name: $n, state: (if $st == "failed" then $other else $st end)} end)) as $comps
        | {deploymentId: $id, adoptedManifestVersion: $ver,
           status: (if $st == "failed" then {state: "failed", error: {code: $code, source: $src, message: $msg}}
                    else {state: $st} end),
           components: $comps}' <"$_names" >"$TMP/report.json" || return 1
    _http=$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json' --data-binary "@$TMP/report.json" \
        "$WFM_URL/api/v1/deployments/$_id/status" 2>/dev/null) || _http=000
    log "report-$_state" "$_id" "http=$_http"
    case "$_http" in 200|201) return 0 ;; *) return 1 ;; esac
}

cycle() {
    : >"$TMP/hdr"
    set -- -sS --max-time 10 -D "$TMP/hdr" -o "$TMP/manifest.json" -w '%{http_code}'
    if [ -s "$STATE_DIR/etag" ]; then
        set -- "$@" -H "If-None-Match: $(cat "$STATE_DIR/etag")"
    fi
    code=$(curl "$@" "$WFM_URL/api/v1/deployments" 2>"$TMP/curl.err") || code=000
    case "$code" in
        304) log no-change - "manifest unchanged"; return 0 ;;
        200) ;;
        000) log error - "transport error: $(tr '\n' ' ' <"$TMP/curl.err")"; return 1 ;;
        *) log error - "manifest fetch returned http $code"; return 1 ;;
    esac
    etag=$(tr -d '\r' <"$TMP/hdr" | sed -n 's/^[Ee][Tt][Aa][Gg]: *//p' | tail -n 1)
    ver=$(jq -r '.manifestVersion' "$TMP/manifest.json") || { log error - "bad manifest"; return 1; }
    ok=1
    : >"$TMP/newheld"
    : >"$TMP/ids"

    # --- desired deployments
    jq -r '.deployments[] | [.deploymentId, .digest, .url] | @tsv' "$TMP/manifest.json" >"$TMP/list"
    tab=$(printf '\t')
    while IFS="$tab" read -r id digest url; do
        [ -n "$id" ] || continue
        printf '%s\n' "$id" >>"$TMP/ids"
        yfile="$STATE_DIR/yaml/$id.yaml"
        if grep -q "^$id $digest\$" "$STATE_DIR/held" 2>/dev/null && [ -f "$yfile" ]; then
            printf '%s %s\n' "$id" "$digest" >>"$TMP/newheld"
            continue
        fi
        log fetch "$id" "$digest"
        case "$url" in http://*|https://*) full=$url ;; *) full=$WFM_URL$url ;; esac
        if ! curl -sS --max-time 10 -f -o "$TMP/fetched.yaml" "$full" 2>/dev/null; then
            log error "$id" "fetch failed"; ok=0; continue
        fi
        yaml_components "$TMP/fetched.yaml" >"$TMP/names"
        dname=$(yaml_name "$TMP/fetched.yaml")
        first=$(sed -n 1p "$TMP/names")
        got="sha256:$(sha256_of "$TMP/fetched.yaml")"
        if [ "$got" != "$digest" ]; then
            log digest-mismatch "$id" "expected $digest got $got"
            REPORT_OTHER=pending
            post_report "$id" "$ver" failed "$TMP/names" "$first" DIGEST_MISMATCH "${dname:-$id}" \
                "digest of fetched deployment does not match manifest" || ok=0
            ok=0
            continue
        fi
        cp "$TMP/fetched.yaml" "$yfile"
        REPORT_OTHER=installing
        post_report "$id" "$ver" installing "$TMP/names" "" "" "" "" || ok=0
        if draw_fail; then
            REPORT_OTHER=installed
            post_report "$id" "$ver" failed "$TMP/names" "$first" SIMULATED_FAILURE "${dname:-$id}" \
                "simulated install failure of component $first" || ok=0
        else
            post_report "$id" "$ver" installed "$TMP/names" "" "" "" "" || ok=0
        fi
        printf '%s %s\n' "$id" "$digest" >>"$TMP/newheld"
    done <"$TMP/list"

    # --- removals: held before, absent now
    if [ -f "$STATE_DIR/held" ]; then
        while read -r oid odigest; do
            [ -n "$oid" ] || continue
            grep -qx "$oid" "$TMP/ids" && continue
            oy="$STATE_DIR/yaml/$oid.yaml"
            [ -f "$oy" ] || continue
            yaml_components "$oy" >"$TMP/names"
            REPORT_OTHER=removing
            if post_report "$oid" "$ver" removing "$TMP/names" "" "" "" "" \
                && post_report "$oid" "$ver" removed "$TMP/names" "" "" "" ""; then
                rm -f "$oy"
            else
                ok=0
                printf '%s %s\n' "$oid" "$odigest" >>"$TMP/newheld"
            fi
        done <"$STATE_DIR/held"
    fi

    if [ "$ok" -eq 1 ]; then
        cp "$TMP/newheld" "$STATE_DIR/held"
        printf '%s\n' "$etag" >"$STATE_DIR/etag"
        log synced - "manifestVersion=$ver"
    else
        log error - "some reports were not accepted; will retry next cycle"
        return 1
    fi
}

while :; do
    cycle || true
    [ "$ONCE" = "1" ] && exit 0
    sleep "$POLL_SECONDS" &
    wait $!
done
