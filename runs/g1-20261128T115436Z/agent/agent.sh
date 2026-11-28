#!/bin/sh
# margo-lite agent: poll, fetch, pretend to apply, report. POSIX sh + curl + jq.

WFM_URL=${WFM_URL:-http://127.0.0.1:8080}
DEVICE_ID=${DEVICE_ID:-edge-lite-01}
POLL_SECONDS=${POLL_SECONDS:-5}
FAIL_RATE=${FAIL_RATE:-20}
SEED=${SEED:-}
ONCE=${ONCE:-0}
STATE_DIR=${STATE_DIR:-./.agent-state}

mkdir -p "$STATE_DIR/held" "$STATE_DIR/yaml" "$STATE_DIR/tmp" || exit 1
TMP="$STATE_DIR/tmp"

log() { # action id detail
    printf '%s %s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$DEVICE_ID" "$1" "${2:--}" "$3"
}

sha_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

# yaml_name FILE: metadata.name
yaml_name() {
    sed -n '/^metadata:/,/^[^ #]/{s/^[[:space:]][[:space:]]*name:[[:space:]]*//p;}' "$1" | head -n 1 |
        tr -d '\r' | sed "s/[[:space:]]*\$//; s/^[\"']//; s/[\"']\$//"
}

# yaml_components FILE: JSON array of component names
yaml_components() {
    sed -n '/^[[:space:]]*components:/,$p' "$1" | tr -d '\r' |
        sed -n "s/^[[:space:]]*-[[:space:]]*name:[[:space:]]*//p" |
        sed "s/[[:space:]]*\$//; s/^[\"']//; s/[\"']\$//" | jq -R . | jq -s -c .
}

# draw ID: integer 0..99
draw() {
    if [ -n "$SEED" ]; then
        _n=$(printf '%s:%s' "$SEED" "$1" | cksum | cut -d' ' -f1)
    else
        _n=$(od -An -N4 -tu4 /dev/urandom | tr -d ' \n')
    fi
    echo $((_n % 100))
}

# report ID VERSION STATE NAMES_JSON FAILIDX CODE MESSAGE SOURCE
report() {
    _body=$(jq -n -c --arg id "$1" --argjson ver "$2" --arg mode "$3" --argjson names "$4" \
        --argjson fidx "$5" --arg code "$6" --arg msg "$7" --arg src "$8" '
        def err(s): {code: $code, source: s, message: $msg};
        {deploymentId: $id, adoptedManifestVersion: $ver,
         status: (if $mode == "failed" then {state: "failed", error: err($src)} else {state: $mode} end),
         components: ($names | to_entries | map(
            if $mode == "failed" then
                (if .key == $fidx then {name: .value, state: "failed", error: err(.value)}
                 else {name: .value, state: "installed"} end)
            else {name: .value, state: $mode} end))}')
    _code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
        --data-binary "$_body" "$WFM_URL/api/v1/deployments/$1/status" 2>/dev/null) || true
    log "report-$3" "$1" "http=${_code:-000}"
    case "$_code" in 200|201) return 0 ;; *) return 1 ;; esac
}

cycle() {
    _etag=""
    [ -s "$STATE_DIR/etag" ] && _etag=$(cat "$STATE_DIR/etag")
    if [ -n "$_etag" ]; then
        _code=$(curl -sS -D "$TMP/hdr" -o "$TMP/manifest" -w '%{http_code}' \
            -H "If-None-Match: $_etag" "$WFM_URL/api/v1/deployments" 2>/dev/null) || true
    else
        _code=$(curl -sS -D "$TMP/hdr" -o "$TMP/manifest" -w '%{http_code}' \
            "$WFM_URL/api/v1/deployments" 2>/dev/null) || true
    fi
    case "$_code" in
        304) log no-change - "etag=$_etag"; return 0 ;;
        200) ;;
        *) log error - "manifest fetch failed http=${_code:-000}"; return 1 ;;
    esac
    jq -e '.manifestVersion != null and (.deployments | type == "array")' "$TMP/manifest" >/dev/null 2>&1 || {
        log error - "invalid manifest"; return 1; }
    _newetag=$(tr -d '\r' <"$TMP/hdr" | sed -n 's/^[Ee][Tt][Aa][Gg]:[[:space:]]*//p' | tail -n 1)
    _ver=$(jq -r '.manifestVersion' "$TMP/manifest")
    _ok=0

    jq -r '.deployments[] | "\(.deploymentId) \(.digest) \(.url)"' "$TMP/manifest" >"$TMP/list"
    : >"$TMP/newheld"
    while read -r _id _digest _url; do
        if [ -f "$STATE_DIR/held/$_id" ] && [ "$(cat "$STATE_DIR/held/$_id")" = "$_digest" ]; then
            continue
        fi
        case "$_url" in http://*|https://*) _full=$_url ;; *) _full="$WFM_URL$_url" ;; esac
        _c=$(curl -sS -o "$TMP/dep.yaml" -w '%{http_code}' "$_full" 2>/dev/null) || true
        if [ "$_c" != "200" ]; then
            log error "$_id" "fetch failed http=${_c:-000}"
            _ok=1
            continue
        fi
        _names=$(yaml_components "$TMP/dep.yaml")
        _src=$(yaml_name "$TMP/dep.yaml")
        [ -n "$_src" ] || _src=$_id
        _got="sha256:$(sha_of "$TMP/dep.yaml")"
        if [ "$_got" != "$_digest" ]; then
            log digest-mismatch "$_id" "expected=$_digest got=$_got"
            report "$_id" "$_ver" failed "$_names" 0 DIGEST_MISMATCH "digest of fetched YAML does not match manifest" "$_src" || _ok=1
            continue
        fi
        cp "$TMP/dep.yaml" "$STATE_DIR/yaml/$_id.yaml"
        log fetched "$_id" "$_digest"
        report "$_id" "$_ver" installing "$_names" -1 "" "" "" || { _ok=1; continue; }
        if [ "$(draw "$_id")" -lt "$FAIL_RATE" ]; then
            _n=$(printf '%s' "$_names" | jq 'length')
            _fidx=0
            [ "$_n" -gt 0 ] && _fidx=$(( $(draw "$_id:c") % _n ))
            report "$_id" "$_ver" failed "$_names" "$_fidx" SIMULATED_FAILURE "simulated install failure" "$_src" || _ok=1
        else
            report "$_id" "$_ver" installed "$_names" -1 "" "" "" || _ok=1
        fi
        printf '%s %s\n' "$_id" "$_digest" >>"$TMP/newheld"
    done <"$TMP/list"

    # removals: held before, absent now
    for _f in "$STATE_DIR"/held/*; do
        [ -f "$_f" ] || continue
        _id=$(basename "$_f")
        if jq -e --arg id "$_id" 'any(.deployments[]; .deploymentId == $id)' "$TMP/manifest" >/dev/null 2>&1; then
            continue
        fi
        _y="$STATE_DIR/yaml/$_id.yaml"
        [ -f "$_y" ] || { rm -f "$_f"; continue; }
        _names=$(yaml_components "$_y")
        _src=$(yaml_name "$_y")
        if report "$_id" "$_ver" removing "$_names" -1 "" "" "" &&
            report "$_id" "$_ver" removed "$_names" -1 "" "" ""; then
            echo "$_id" >>"$TMP/dropped"
        else
            _ok=1
        fi
    done

    if [ "$_ok" -ne 0 ]; then
        log error - "not all reports accepted; will retry"
        rm -f "$TMP/dropped"
        return 1
    fi
    while read -r _id _digest; do
        printf '%s' "$_digest" >"$STATE_DIR/held/$_id"
    done <"$TMP/newheld"
    if [ -f "$TMP/dropped" ]; then
        while read -r _id; do
            rm -f "$STATE_DIR/held/$_id" "$STATE_DIR/yaml/$_id.yaml"
        done <"$TMP/dropped"
        rm -f "$TMP/dropped"
    fi
    printf '%s' "$_newetag" >"$STATE_DIR/etag"
    log synced - "manifestVersion=$_ver"
    return 0
}

while :; do
    rm -f "$TMP/dropped"
    cycle
    [ "$ONCE" = "1" ] && exit 0
    sleep "$POLL_SECONDS"
done
