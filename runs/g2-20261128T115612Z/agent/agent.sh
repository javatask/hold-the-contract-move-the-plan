#!/bin/sh
# margo-lite device agent: poll, fetch, pretend to apply, report.
# POSIX sh + curl + jq only. No set -e: every result is checked explicitly.

WFM_URL=${WFM_URL:-http://127.0.0.1:8080}
DEVICE_ID=${DEVICE_ID:-edge-lite-01}
POLL_SECONDS=${POLL_SECONDS:-5}
FAIL_RATE=${FAIL_RATE:-20}
STATE_DIR=${STATE_DIR:-./.agent-state}
ONCE=${ONCE:-}

for _c in curl jq; do
    if ! command -v "$_c" >/dev/null 2>&1; then
        printf 'agent: missing prerequisite: %s\n' "$_c" >&2
        exit 2
    fi
done

case "$POLL_SECONDS" in ''|*[!0-9]*) POLL_SECONDS=5 ;; esac
case "$FAIL_RATE" in ''|*[!0-9]*) FAIL_RATE=20 ;; esac

mkdir -p "$STATE_DIR/deployments" "$STATE_DIR/tmp" || {
    printf 'agent: cannot create %s\n' "$STATE_DIR" >&2
    exit 2
}
T="$STATE_DIR/tmp"

log() {
    # log action dep detail
    printf '%s %s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$DEVICE_ID" "$1" "${2:--}" "${3:--}"
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# --- reproducible random draws (LCG, state < 2^31 so products fit in 63 bits)
if [ -n "${SEED:-}" ]; then
    case "$SEED" in
        *[!0-9]*) rng_state=$(printf '%s' "$SEED" | cksum | awk '{print $1}') ;;
        *) rng_state=$SEED ;;
    esac
else
    rng_state=$(( $(date +%s) + $$ ))
fi
rng_state=$(( rng_state % 2147483648 ))
DRAW=0
rand100() {
    rng_state=$(( (rng_state * 1103515245 + 12345) % 2147483648 ))
    DRAW=$(( (rng_state / 65536) % 100 ))
}

yaml_name() {
    awk '
        { sub(/#.*/, ""); sub(/[ \t]+$/, "") }
        $0 ~ /^[ \t]*$/ { next }
        {
            s = $0; sub(/^ +/, "", s); ind = length($0) - length(s)
            if (ind == 0) { meta = (s == "metadata:"); next }
            if (meta && s ~ /^name[ \t]*:/) {
                sub(/^name[ \t]*:[ \t]*/, "", s); gsub(/^["\047]|["\047]$/, "", s)
                print s; exit
            }
        }' "$1"
}

yaml_components() {
    awk '
        { sub(/#.*/, ""); sub(/[ \t]+$/, "") }
        $0 ~ /^[ \t]*$/ { next }
        {
            s = $0; sub(/^ +/, "", s); ind = length($0) - length(s)
            if (inc) {
                if (ind < ci || (ind == ci && s !~ /^-/)) inc = 0
                else if (s ~ /^-[ \t]+name[ \t]*:/) {
                    sub(/^-[ \t]+name[ \t]*:[ \t]*/, "", s); gsub(/^["\047]|["\047]$/, "", s)
                    print s
                }
            }
            if (s == "components:") { inc = 1; ci = ind }
        }' "$1"
}

# build_report dep ver overall failname other_state code src names_file out_file
#   failname "*" fails every component, "" fails none.
build_report() {
    jq -n --arg id "$1" --argjson v "$2" --arg ov "$3" --arg fail "$4" --arg oth "$5" \
        --arg code "$6" --arg src "$7" --rawfile names "$8" '
        ($names | split("\n") | map(select(length > 0))) as $c
        | {deploymentId: $id, adoptedManifestVersion: $v,
           status: ({state: $ov} + (if $ov == "failed"
               then {error: {code: $code, source: $src, message: ($code + " reported by " + $src)}}
               else {} end)),
           components: ($c | map(
               if ($fail == "*" or . == $fail)
               then {name: ., state: "failed",
                     error: {code: $code, source: ., message: ($code + " on component " + .)}}
               else {name: ., state: $oth} end))}' >"$9"
}

# post_report dep file -> prints HTTP code
post_report() {
    _pc=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
        --data-binary "@$2" "$WFM_URL/api/v1/deployments/$1/status" 2>/dev/null </dev/null) || _pc=000
    [ -n "$_pc" ] || _pc=000
    printf '%s' "$_pc"
}

REPORT_OK=1
# send dep ver overall failname other code src names out
send() {
    build_report "$@" "$T/report.json"
    _code=$(post_report "$1" "$T/report.json")
    log report "$1" "$3 http=$_code"
    case "$_code" in
        200|201) : ;;
        *) REPORT_OK=0 ;;
    esac
}

poll_once() {
    rm -f "$T"/* 2>/dev/null
    _etag=""
    [ -f "$STATE_DIR/etag" ] && _etag=$(cat "$STATE_DIR/etag")
    if [ -n "$_etag" ]; then
        _code=$(curl -s -D "$T/hdr" -o "$T/manifest.json" -w '%{http_code}' \
            -H "If-None-Match: $_etag" "$WFM_URL/api/v1/deployments" 2>/dev/null </dev/null) || _code=000
    else
        _code=$(curl -s -D "$T/hdr" -o "$T/manifest.json" -w '%{http_code}' \
            "$WFM_URL/api/v1/deployments" 2>/dev/null </dev/null) || _code=000
    fi
    case "$_code" in
        304) log no-change - 304; return 0 ;;
        200) : ;;
        000) log error - "curl-failed (wfm unreachable)"; return 0 ;;
        5*) log error - "http-$_code"; return 0 ;;
        *) log error - "unexpected-http-$_code"; return 0 ;;
    esac

    _newetag=$(tr -d '\r' <"$T/hdr" | awk -F: 'tolower($1) == "etag" { sub(/^[^:]*:[ \t]*/, ""); v = $0 } END { print v }')
    _ver=$(jq -r '.manifestVersion // empty' "$T/manifest.json" 2>/dev/null)
    case "$_ver" in ''|*[!0-9]*) log error - "bad-manifest"; return 0 ;; esac
    if ! jq -r '.deployments[] | "\(.deploymentId) \(.digest) \(.url)"' "$T/manifest.json" >"$T/entries" 2>/dev/null; then
        log error - "bad-manifest"
        return 0
    fi
    log poll - "etag=$_newetag version=$_ver"

    REPORT_OK=1
    _mismatch=0
    : >"$T/newheld"
    : >"$T/ids"

    while read -r _id _digest _url; do
        [ -n "$_id" ] || continue
        printf '%s\n' "$_id" >>"$T/ids"
        if [ -f "$STATE_DIR/held" ] && grep -Fxq "$_id $_digest" "$STATE_DIR/held"; then
            printf '%s %s\n' "$_id" "$_digest" >>"$T/newheld"
            continue
        fi
        case "$_url" in http://*|https://*) _full=$_url ;; *) _full="$WFM_URL$_url" ;; esac
        _fc=$(curl -s -o "$T/$_id.yaml" -w '%{http_code}' "$_full" 2>/dev/null </dev/null) || _fc=000
        if [ "$_fc" != "200" ]; then
            log error "$_id" "fetch-failed http=$_fc"
            REPORT_OK=0
            continue
        fi
        log fetch "$_id" "$_digest"
        _got="sha256:$(sha256_of "$T/$_id.yaml")"
        _name=$(yaml_name "$T/$_id.yaml")
        yaml_components "$T/$_id.yaml" >"$T/$_id.names"
        if [ "$_got" != "$_digest" ]; then
            log digest-mismatch "$_id" "expected=$_digest got=$_got"
            _mismatch=1
            send "$_id" "$_ver" failed '*' failed DIGEST_MISMATCH "$_name" "$T/$_id.names"
            continue
        fi
        send "$_id" "$_ver" installing "" installing "" "" "$T/$_id.names"
        rand100
        if [ "$DRAW" -lt "$FAIL_RATE" ]; then
            _n=$(wc -l <"$T/$_id.names" | tr -d ' ')
            rand100
            _idx=$(( DRAW % _n + 1 ))
            _fail=$(sed -n "${_idx}p" "$T/$_id.names")
            send "$_id" "$_ver" failed "$_fail" installed SIMULATED_FAILURE "$_name" "$T/$_id.names"
        else
            send "$_id" "$_ver" installed "" installed "" "" "$T/$_id.names"
        fi
        printf '%s %s\n' "$_id" "$_digest" >>"$T/newheld"
    done <"$T/entries"

    # removals: held before, absent now
    if [ -f "$STATE_DIR/held" ]; then
        while read -r _id _digest; do
            [ -n "$_id" ] || continue
            grep -Fxq "$_id" "$T/ids" && continue
            if [ ! -f "$STATE_DIR/deployments/$_id.yaml" ]; then
                log error "$_id" "stored-yaml-missing"
                REPORT_OK=0
                continue
            fi
            yaml_components "$STATE_DIR/deployments/$_id.yaml" >"$T/$_id.names"
            send "$_id" "$_ver" removing "" removing "" "" "$T/$_id.names"
            send "$_id" "$_ver" removed "" removed "" "" "$T/$_id.names"
            printf '%s\n' "$_id" >>"$T/removed"
        done <"$STATE_DIR/held"
    fi

    if [ "$REPORT_OK" -ne 1 ] || [ "$_mismatch" -ne 0 ]; then
        log error - "cycle incomplete; state not saved"
        return 0
    fi

    # persist: yaml files first, then held, version, and etag last
    while read -r _id _digest; do
        [ -n "$_id" ] || continue
        [ -f "$T/$_id.yaml" ] && cp "$T/$_id.yaml" "$STATE_DIR/deployments/$_id.yaml"
    done <"$T/newheld"
    if [ -f "$T/removed" ]; then
        while read -r _id; do
            rm -f "$STATE_DIR/deployments/$_id.yaml"
        done <"$T/removed"
    fi
    cp "$T/newheld" "$STATE_DIR/held.new" && mv "$STATE_DIR/held.new" "$STATE_DIR/held"
    printf '%s\n' "$_ver" >"$STATE_DIR/manifest_version.new" && mv "$STATE_DIR/manifest_version.new" "$STATE_DIR/manifest_version"
    printf '%s' "$_newetag" >"$STATE_DIR/etag.new" && mv "$STATE_DIR/etag.new" "$STATE_DIR/etag"
    log saved - "version=$_ver"
    return 0
}

main() {
    while :; do
        poll_once
        if [ "$ONCE" = "1" ]; then
            exit 0
        fi
        sleep "$POLL_SECONDS"
    done
}

main
