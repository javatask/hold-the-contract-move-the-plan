#!/bin/sh
# margo-lite device agent: poll, fetch, pretend to apply, report. POSIX sh + curl + jq.

WFM_URL=${WFM_URL:-http://127.0.0.1:8080}
DEVICE_ID=${DEVICE_ID:-edge-lite-01}
POLL_SECONDS=${POLL_SECONDS:-5}
FAIL_RATE=${FAIL_RATE:-20}
STATE_DIR=${STATE_DIR:-./.agent-state}
ONCE=${ONCE:-0}
SEED=${SEED:-}
WFM_URL=${WFM_URL%/}

TMP=$(mktemp -d 2>/dev/null || mktemp -d -t margo) || exit 1
trap 'rm -rf "$TMP"' EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
mkdir -p "$STATE_DIR/yaml" || exit 1

if [ -n "$SEED" ]; then
    case "$SEED" in *[!0-9]*) SEED=$(printf '%s' "$SEED" | cksum | cut -d' ' -f1) ;; esac
    RNG=$SEED
fi

log() { # action deploymentId detail
    printf '%s %s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$DEVICE_ID" "$1" "$2" "$3"
}

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
    else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# draw: sets DRAW to 0..99
draw() {
    if [ -n "$SEED" ]; then
        RNG=$(( (RNG * 1103515245 + 12345) % 2147483648 ))
        DRAW=$(( (RNG / 65536) % 100 ))
    else
        _n=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ')
        [ -n "$_n" ] || _n=$(awk 'BEGIN{srand(); print int(rand()*65536)}')
        DRAW=$(( _n % 100 ))
    fi
}

# component names from a YAML file, one per line
yaml_components() {
    awk '
        /^[ \t]*#/ || /^[ \t]*$/ { next }
        { m = match($0, /[^ ]/); ind = m - 1; s = substr($0, m) }
        incomp {
            if (ind <= cind && s !~ /^-/) { incomp = 0 }
            else if (s ~ /^-[ \t]+name[ \t]*:/) {
                sub(/^-[ \t]+name[ \t]*:[ \t]*/, "", s); gsub(/["\047]/, "", s); sub(/[ \t]+$/, "", s); print s; next
            }
        }
        s ~ /^components[ \t]*:[ \t]*$/ { incomp = 1; cind = ind }
    ' "$1"
}

yaml_name() {
    awk '
        /^metadata[ \t]*:/ { inmeta = 1; next }
        /^[^ \t#]/ { inmeta = 0 }
        inmeta && /^[ \t]+name[ \t]*:/ { s = $0; sub(/^[ \t]+name[ \t]*:[ \t]*/, "", s); gsub(/["\047]/, "", s); sub(/[ \t]+$/, "", s); print s; exit }
    ' "$1"
}

# report id version deploymentName yamlfile overall failedComponent("" none) mode
# mode: all=<state> sets every component to state; failed puts failure on $6, others installed
REPORT_OK=1
report() {
    _id=$1; _ver=$2; _dname=$3; _file=$4; _overall=$5; _fcomp=$6; _others=$7
    yaml_components "$_file" | jq -R . | jq -s \
        --arg id "$_id" --argjson ver "$_ver" --arg dn "$_dname" --arg ov "$_overall" \
        --arg fc "$_fcomp" --arg ot "$_others" '
        def err($src; $m): {code: (if $ov == "failed" and $fc == "DIGEST" then "DIGEST_MISMATCH" else "SIMULATED_FAILURE" end), source: $src, message: $m};
        . as $names
        | {deploymentId: $id, adoptedManifestVersion: $ver,
           status: ({state: $ov} + (if $ov == "failed" then {error: err($dn; "simulated failure")} else {} end)),
           components: ($names | to_entries | map(
               if $ov == "failed" and $fc == "ONE" and .key == 0 then {name: .value, state: "failed", error: err(.value; "simulated failure")}
               elif $ov == "failed" and $fc == "ONE" then {name: .value, state: "installed"}
               elif $ov == "failed" then {name: .value, state: "failed", error: err(.value; "digest mismatch")}
               else {name: .value, state: $ov} end))}
    ' >"$TMP/body.json"
    _code=$(curl -sS -o "$TMP/resp" -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
        --data-binary "@$TMP/body.json" "$WFM_URL/api/v1/deployments/$_id/status" 2>"$TMP/err") || _code=000
    case "$_code" in
        200|201) log "report-$_overall" "$_id" "http=$_code version=$_ver" ;;
        *) log "report-error" "$_id" "state=$_overall http=$_code $(tr '\n' ' ' <"$TMP/err")"; REPORT_OK=0 ;;
    esac
}

cycle() {
    : >"$TMP/hdr"
    set -- -sS -D "$TMP/hdr" -o "$TMP/manifest" -w '%{http_code}'
    if [ -s "$STATE_DIR/etag" ]; then set -- "$@" -H "If-None-Match: $(cat "$STATE_DIR/etag")"; fi
    code=$(curl "$@" "$WFM_URL/api/v1/deployments" 2>"$TMP/err") || code=000
    case "$code" in
        304) log no-change - "etag=$(cat "$STATE_DIR/etag")"; return 0 ;;
        200) ;;
        *) log poll-error - "http=$code $(tr '\n' ' ' <"$TMP/err")"; return 0 ;;
    esac
    etag=$(tr -d '\r' <"$TMP/hdr" | awk -F': ' 'tolower($1)=="etag"{v=$2} END{print v}')
    ver=$(jq -r '.manifestVersion' "$TMP/manifest") || { log poll-error - "bad manifest"; return 0; }
    log manifest - "version=$ver etag=$etag"
    REPORT_OK=1
    : >"$TMP/newdigests"
    jq -r '.deployments[] | "\(.deploymentId) \(.digest) \(.url)"' "$TMP/manifest" >"$TMP/list"
    while read -r id digest url; do
        if grep -qx "$id $digest" "$STATE_DIR/digests" 2>/dev/null; then
            echo "$id $digest" >>"$TMP/newdigests"
            log skip "$id" "held $digest"
            continue
        fi
        curl -sS -o "$TMP/dep.yaml" -w '%{http_code}' "$WFM_URL$url" >"$TMP/code" 2>"$TMP/err" || echo 000 >"$TMP/code"
        dcode=$(cat "$TMP/code")
        if [ "$dcode" != "200" ]; then
            log fetch-error "$id" "http=$dcode"; REPORT_OK=0; continue
        fi
        got="sha256:$(sha256 "$TMP/dep.yaml")"
        dname=$(yaml_name "$TMP/dep.yaml")
        if [ "$got" != "$digest" ]; then
            log digest-mismatch "$id" "expected=$digest got=$got"
            report "$id" "$ver" "$dname" "$TMP/dep.yaml" failed DIGEST x
            REPORT_OK=0   # nothing was installed; retry next cycle
            continue
        fi
        cp "$TMP/dep.yaml" "$STATE_DIR/yaml/$id.yaml"
        log fetch "$id" "$digest"
        report "$id" "$ver" "$dname" "$TMP/dep.yaml" installing "" x
        draw
        if [ "$DRAW" -lt "$FAIL_RATE" ]; then
            log draw "$id" "draw=$DRAW fail"
            report "$id" "$ver" "$dname" "$TMP/dep.yaml" failed ONE x
        else
            log draw "$id" "draw=$DRAW ok"
            report "$id" "$ver" "$dname" "$TMP/dep.yaml" installed "" x
        fi
        echo "$id $digest" >>"$TMP/newdigests"
    done <"$TMP/list"

    # removals: held before, absent now
    if [ -s "$STATE_DIR/digests" ]; then
        while read -r oid odigest; do
            [ -n "$oid" ] || continue
            if ! jq -e --arg id "$oid" 'any(.deployments[]; .deploymentId == $id)' "$TMP/manifest" >/dev/null; then
                yf="$STATE_DIR/yaml/$oid.yaml"
                [ -f "$yf" ] || { log remove-skip "$oid" "no stored yaml"; continue; }
                dname=$(yaml_name "$yf")
                report "$oid" "$ver" "$dname" "$yf" removing "" x
                report "$oid" "$ver" "$dname" "$yf" removed "" x
                [ "$REPORT_OK" = 1 ] && rm -f "$yf"
            fi
        done <"$STATE_DIR/digests"
    fi

    if [ "$REPORT_OK" = 1 ]; then
        cp "$TMP/newdigests" "$STATE_DIR/digests"
        printf '%s\n' "$etag" >"$STATE_DIR/etag"
        log saved - "etag=$etag"
    else
        log not-saved - "a report or fetch failed; will retry"
    fi
}

while :; do
    cycle
    [ "$ONCE" = "1" ] && exit 0
    sleep "$POLL_SECONDS"
done
