#!/bin/sh
# margo-lite device agent: POSIX sh + curl + jq.

WFM_URL=${WFM_URL:-http://127.0.0.1:8080}
WFM_URL=${WFM_URL%/}
DEVICE_ID=${DEVICE_ID:-edge-lite-01}
POLL_SECONDS=${POLL_SECONDS:-5}
FAIL_RATE=${FAIL_RATE:-20}
STATE_DIR=${STATE_DIR:-./.agent-state}
ONCE=${ONCE:-0}
SEED=${SEED:-}

DEPS_DIR="$STATE_DIR/deployments"
TMP_DIR="$STATE_DIR/tmp"
mkdir -p "$DEPS_DIR" "$TMP_DIR" || { echo "cannot create STATE_DIR $STATE_DIR" >&2; exit 1; }

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# log ACTION DEPLOYMENT_ID DETAIL...
log() {
    _a=$1; _d=$2; shift 2
    printf '%s %s %s %s %s\n' "$(now)" "$DEVICE_ID" "$_a" "$_d" "$*"
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        openssl dgst -sha256 "$1" | awk '{print $NF}'
    fi
}

# Component names (one per line) from a deployment YAML.
yaml_components() {
    awk '
    {
        line = $0; sub(/\r$/, "", line); sub(/#.*/, "", line)
        if (line ~ /^[ \t]*$/) next
        match(line, /^ */); ind = RLENGTH; s = substr(line, ind + 1)
        if (inc && (ind < cind || (ind == cind && s !~ /^-/))) inc = 0
        if (inc) {
            if (s ~ /^-[ \t]+name[ \t]*:/) {
                v = s; sub(/^-[ \t]+name[ \t]*:[ \t]*/, "", v)
                gsub(/^["\047 \t]+|["\047 \t]+$/, "", v)
                print v
            }
        } else if (s ~ /^components:[ \t]*$/) { inc = 1; cind = ind }
    }' "$1"
}

# metadata.name from a deployment YAML.
yaml_name() {
    awk '
    { line = $0; sub(/\r$/, "", line) }
    line ~ /^metadata:/ { m = 1; next }
    m && line ~ /^[^ \t#]/ { m = 0 }
    m && line ~ /^[ \t]+name[ \t]*:/ {
        sub(/^[ \t]+name[ \t]*:[ \t]*/, "", line); sub(/[ \t]*#.*$/, "", line)
        gsub(/^["\047 \t]+|["\047 \t]+$/, "", line); print line; exit
    }' "$1"
}

# POST a status report.
# report ID VERSION NAMESFILE DEPNAME STATE FAILIDX CODE  -> returns 0 on 200/201
report() {
    _id=$1; _ver=$2; _names=$3; _dname=$4; _st=$5; _fi=$6; _code=$7
    jq -nR --arg id "$_id" --argjson ver "$_ver" --arg dep "$_dname" --arg st "$_st" \
        --argjson fi "$_fi" --arg code "$_code" '
        [inputs | select(length > 0)] as $n
        | {deploymentId: $id, adoptedManifestVersion: $ver,
           status: (if $fi >= 0
                    then {state: "failed",
                          error: {code: $code, source: $dep,
                                  message: ($code + " while applying " + $dep)}}
                    else {state: $st} end),
           components: [$n | to_entries[]
                        | if .key == $fi
                          then {name: .value, state: "failed",
                                error: {code: $code, source: .value,
                                        message: ($code + " on component " + .value)}}
                          else {name: .value, state: (if $fi >= 0 then "installed" else $st end)}
                          end]}' <"$_names" >"$TMP_DIR/report.json" || return 1
    _rc=$(curl -sS --max-time 15 -o "$TMP_DIR/report.out" -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json' --data-binary "@$TMP_DIR/report.json" \
        "$WFM_URL/api/v1/deployments/$_id/status" 2>"$TMP_DIR/curl.err") || _rc=000
    _label=$_st
    [ "$_fi" -ge 0 ] && _label=failed
    case "$_rc" in
        200|201) log report "$_id" "state=$_label http=$_rc version=$_ver"; return 0 ;;
        *) log error "$_id" "report state=$_label http=$_rc $(tr '\n' ' ' <"$TMP_DIR/curl.err")"; return 1 ;;
    esac
}

# Deterministic draw: prints "ok" or "fail <1-based index>"
draw() {
    _idx=$1; _n=$2
    if [ -n "$SEED" ]; then
        _s=$((SEED * 1000 + _idx))
    else
        _s=$(( $(date +%s) + $$ * 7 + _idx * 13 ))
    fi
    awk -v seed="$_s" -v rate="$FAIL_RATE" -v n="$_n" 'BEGIN {
        srand(seed); r = rand(); c = rand()
        if (r * 100 < rate) print "fail", int(c * n) + 1; else print "ok"
    }'
}

cycle() {
    cyc_ok=1
    _hdr="$TMP_DIR/hdr"; _body="$TMP_DIR/manifest.json"
    : >"$_hdr"; : >"$_body"
    _etag=""
    [ -f "$STATE_DIR/etag" ] && _etag=$(cat "$STATE_DIR/etag")
    if [ -n "$_etag" ]; then
        _code=$(curl -sS --max-time 15 -D "$_hdr" -o "$_body" -w '%{http_code}' \
            -H "If-None-Match: $_etag" "$WFM_URL/api/v1/deployments" 2>"$TMP_DIR/curl.err") || _code=000
    else
        _code=$(curl -sS --max-time 15 -D "$_hdr" -o "$_body" -w '%{http_code}' \
            "$WFM_URL/api/v1/deployments" 2>"$TMP_DIR/curl.err") || _code=000
    fi
    case "$_code" in
        304) log no-change - "etag=$_etag"; return 0 ;;
        200) ;;
        000) log error - "wfm unreachable: $(tr '\n' ' ' <"$TMP_DIR/curl.err")"; return 0 ;;
        *) log error - "manifest http=$_code"; return 0 ;;
    esac
    if ! jq -e '.manifestVersion != null and (.deployments | type == "array")' "$_body" >/dev/null 2>&1; then
        log error - "invalid manifest body"
        return 0
    fi
    _newetag=$(tr -d '\r' <"$_hdr" | awk -F: 'tolower($1) == "etag" { sub(/^[^:]*:[ \t]*/, ""); v = $0 } END { print v }')
    _ver=$(jq -r '.manifestVersion' "$_body")
    jq -r '.deployments[] | "\(.deploymentId) \(.digest) \(.url)"' "$_body" >"$TMP_DIR/list"
    jq -r '.deployments[].deploymentId' "$_body" >"$TMP_DIR/ids"
    : >"$TMP_DIR/commit"      # lines: "<id> <digest>" to persist
    : >"$TMP_DIR/dropped"     # ids removed this cycle
    _i=0

    while read -r _id _digest _url; do
        [ -n "$_id" ] || continue
        if [ -f "$DEPS_DIR/$_id.digest" ] && [ "$(cat "$DEPS_DIR/$_id.digest")" = "$_digest" ]; then
            log skip "$_id" "digest held $_digest"
            continue
        fi
        _i=$((_i + 1))
        case "$_url" in http://*|https://*) _full=$_url ;; *) _full="$WFM_URL$_url" ;; esac
        _yaml="$TMP_DIR/$_id.yaml"
        _c=$(curl -sS --max-time 15 -o "$_yaml" -w '%{http_code}' "$_full" 2>"$TMP_DIR/curl.err") || _c=000
        if [ "$_c" != "200" ]; then
            log error "$_id" "fetch http=$_c"
            cyc_ok=0
            continue
        fi
        log fetch "$_id" "$_digest"
        _got="sha256:$(sha256_of "$_yaml")"
        yaml_components "$_yaml" >"$TMP_DIR/names"
        _dname=$(yaml_name "$_yaml")
        _n=$(grep -c . "$TMP_DIR/names")
        if [ "$_got" != "$_digest" ]; then
            log error "$_id" "digest mismatch got=$_got want=$_digest"
            report "$_id" "$_ver" "$TMP_DIR/names" "$_dname" failed 0 DIGEST_MISMATCH || true
            cyc_ok=0   # not stored; retried on the next cycle
            continue
        fi
        if [ "$_n" -eq 0 ]; then
            log error "$_id" "no components in YAML"
            cyc_ok=0
            continue
        fi
        report "$_id" "$_ver" "$TMP_DIR/names" "$_dname" installing -1 "" || { cyc_ok=0; continue; }
        _d=$(draw "$_i" "$_n")
        case "$_d" in
            fail*)
                _fi=$(( ${_d#fail } - 1 ))
                report "$_id" "$_ver" "$TMP_DIR/names" "$_dname" failed "$_fi" SIMULATED_FAILURE || { cyc_ok=0; continue; } ;;
            *)
                report "$_id" "$_ver" "$TMP_DIR/names" "$_dname" installed -1 "" || { cyc_ok=0; continue; } ;;
        esac
        printf '%s %s\n' "$_id" "$_digest" >>"$TMP_DIR/commit"
    done <"$TMP_DIR/list"

    # Removal: held but no longer in manifest.
    for _f in "$DEPS_DIR"/*.digest; do
        [ -f "$_f" ] || continue
        _id=$(basename "$_f" .digest)
        grep -qx "$_id" "$TMP_DIR/ids" && continue
        if [ ! -f "$DEPS_DIR/$_id.yaml" ]; then
            printf '%s\n' "$_id" >>"$TMP_DIR/dropped"
            continue
        fi
        yaml_components "$DEPS_DIR/$_id.yaml" >"$TMP_DIR/names"
        _dname=$(yaml_name "$DEPS_DIR/$_id.yaml")
        if [ ! -s "$TMP_DIR/names" ]; then
            printf '%s\n' "$_id" >>"$TMP_DIR/dropped"
            continue
        fi
        if report "$_id" "$_ver" "$TMP_DIR/names" "$_dname" removing -1 "" \
            && report "$_id" "$_ver" "$TMP_DIR/names" "$_dname" removed -1 ""; then
            printf '%s\n' "$_id" >>"$TMP_DIR/dropped"
        else
            cyc_ok=0
        fi
    done

    if [ "$cyc_ok" -eq 1 ]; then
        while read -r _id _digest; do
            [ -n "$_id" ] || continue
            mv "$TMP_DIR/$_id.yaml" "$DEPS_DIR/$_id.yaml"
            printf '%s\n' "$_digest" >"$DEPS_DIR/$_id.digest"
        done <"$TMP_DIR/commit"
        while read -r _id; do
            [ -n "$_id" ] || continue
            rm -f "$DEPS_DIR/$_id.yaml" "$DEPS_DIR/$_id.digest"
        done <"$TMP_DIR/dropped"
        printf '%s\n' "$_newetag" >"$STATE_DIR/etag"
        log saved - "etag=$_newetag manifestVersion=$_ver"
    else
        log retry - "cycle incomplete; state not saved"
    fi
    rm -f "$TMP_DIR"/*.yaml
    return 0
}

while :; do
    cycle
    if [ "$ONCE" = "1" ]; then
        exit 0
    fi
    sleep "$POLL_SECONDS"
done
