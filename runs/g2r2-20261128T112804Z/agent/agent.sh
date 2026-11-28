#!/bin/sh
# margo-lite device agent: poll the WFM manifest, fetch, pretend to apply, report.
# POSIX sh + curl + jq (+ coreutils/awk). Runs under dash and busybox sh.

WFM_URL=${WFM_URL:-http://127.0.0.1:8080}
DEVICE_ID=${DEVICE_ID:-edge-lite-01}
POLL_SECONDS=${POLL_SECONDS:-5}
FAIL_RATE=${FAIL_RATE:-20}
STATE_DIR=${STATE_DIR:-./.agent-state}
SEED=${SEED:-}
ONCE=${ONCE:-}
WFM_URL=${WFM_URL%/}

TMP="$STATE_DIR/tmp"
CURL_OPTS="--connect-timeout 2 --max-time 10 -sS"

log() {
    # log <action> <deploymentId> <detail>
    printf '%s %s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$DEVICE_ID" "$1" "${2:--}" "${3:--}"
}

# ---------------------------------------------------------------- prerequisites
SHA_TOOL=""
if command -v sha256sum >/dev/null 2>&1; then
    SHA_TOOL="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
    SHA_TOOL="shasum -a 256"
fi
for _c in curl jq awk; do
    if ! command -v "$_c" >/dev/null 2>&1; then
        printf 'missing prerequisite: %s\n' "$_c"
        printf 'missing prerequisite: %s\n' "$_c" >&2
        exit 2
    fi
done
if [ -z "$SHA_TOOL" ]; then
    printf 'missing prerequisite: sha256sum or shasum\n'
    printf 'missing prerequisite: sha256sum or shasum\n' >&2
    exit 2
fi

case "$FAIL_RATE" in ''|*[!0-9]*) FAIL_RATE=20 ;; esac
case "$POLL_SECONDS" in ''|*[!0-9]*) POLL_SECONDS=5 ;; esac

mkdir -p "$STATE_DIR/yaml" || { printf 'cannot create %s\n' "$STATE_DIR"; exit 2; }

cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT
trap 'exit 0' INT TERM

sha256_of() {
    $SHA_TOOL "$1" | awk '{print $1}'
}

# --------------------------------------------------------------- YAML extraction
# yaml_extract <name|comps> <file>
yaml_extract() {
    awk -v mode="$1" '
    function val(t) {
        sub(/^[^:]*:[ \t]*/, "", t)
        gsub(/^["\047]|["\047]$/, "", t)
        return t
    }
    {
        line = $0
        sub(/(^|[ \t])#.*$/, "", line)
        sub(/[ \t\r]+$/, "", line)
        if (line ~ /^[ \t]*$/) next
        match(line, /^ */)
        ind = RLENGTH
        s = substr(line, ind + 1)
        if (ind == 0) { inmeta = (s == "metadata:"); incomps = 0; next }
        if (inmeta && !gotname && s ~ /^name[ \t]*:/) {
            gotname = 1
            if (mode == "name") print val(s)
        }
        if (incomps) {
            if (ind < cind || (ind == cind && s !~ /^-/)) {
                incomps = 0
            } else {
                if (s ~ /^-[ \t]+name[ \t]*:/) {
                    sub(/^-[ \t]+/, "", s)
                    if (mode == "comps") print val(s)
                    kind = ind + 2
                    next
                }
                if (s ~ /^-/) { kind = ind + 2; next }
                if (s ~ /^name[ \t]*:/ && kind == ind) {
                    if (mode == "comps") print val(s)
                    kind = -1
                }
                next
            }
        }
        if (s ~ /^components[ \t]*:[ \t]*$/) { incomps = 1; cind = ind; kind = -1 }
    }' "$2"
}

# --------------------------------------------------------------- random draw
DRAW=0
DRAWS=0
RNG=1
init_rng() {
    if [ -n "$SEED" ]; then
        case "$SEED" in
            *[!0-9]*) _n=$(printf '%s' "$SEED" | cksum | awk '{print $1}') ;;
            *) _n=$SEED ;;
        esac
        case "$_n" in ??????????????????*) _n=$(printf '%s' "$_n" | cksum | awk '{print $1}') ;; esac
        RNG=$(( _n % 2147483647 ))
        [ "$RNG" -eq 0 ] && RNG=1
        _w=0
        while [ "$_w" -lt 3 ]; do
            RNG=$(( (RNG * 48271) % 2147483647 ))
            _w=$(( _w + 1 ))
        done
    fi
}
# draw: sets DRAW to 0..99 (deterministic when SEED is set)
draw() {
    if [ -n "$SEED" ]; then
        RNG=$(( (RNG * 48271) % 2147483647 ))
        DRAW=$(( RNG % 100 ))
    else
        DRAWS=$(( DRAWS + 1 ))
        DRAW=$(awk -v a="$(date +%s)" -v b="$$" -v c="$DRAWS" 'BEGIN { srand(a + b * 7 + c * 131); print int(rand() * 100) }')
    fi
}

# --------------------------------------------------------------- reporting
# post_report <depId> <version> <mode all|fail> <state> <failIdx> <depName> <code> <msg> <names-json>
# Returns 0 if HTTP 200/201.
post_report() {
    _body=$(jq -n -c \
        --arg id "$1" --argjson ver "$2" --arg mode "$3" --arg st "$4" \
        --argjson idx "$5" --arg dname "$6" --arg code "$7" --arg msg "$8" --argjson names "$9" '
        def err($s): {code: $code, source: $s, message: $msg};
        {deploymentId: $id, adoptedManifestVersion: $ver,
         status: (if $mode == "fail" then {state: "failed", error: err($dname)} else {state: $st} end),
         components: ($names | to_entries | map(
            if $mode == "fail" then
                (if .key < $idx then {name: .value, state: "installed"}
                 elif .key == $idx then {name: .value, state: "failed", error: err(.value)}
                 else {name: .value, state: "installing"} end)
            else {name: .value, state: $st} end))}') || { log report-error "$1" "cannot build body"; return 1; }
    _code=$(printf '%s' "$_body" | curl $CURL_OPTS -o "$TMP/post.out" -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json' --data-binary @- \
        "$WFM_URL/api/v1/deployments/$1/status" 2>"$TMP/post.err") || _code=000
    case "$_code" in
        200|201)
            log report "$1" "state=$4 mode=$3 http=$_code"
            return 0 ;;
        *)
            log error "$1" "report failed http=$_code $(tr '\n' ' ' <"$TMP/post.err")"
            return 1 ;;
    esac
}

# --------------------------------------------------------------- one cycle
commit_state() {
    # Write yaml files, held, manifest_version, and finally etag.
    if [ -d "$TMP/new" ]; then
        for _f in "$TMP/new"/*.yaml; do
            [ -f "$_f" ] && mv "$_f" "$STATE_DIR/yaml/$(basename "$_f")"
        done
    fi
    while read -r _rid _rest; do
        [ -n "$_rid" ] && rm -f "$STATE_DIR/yaml/$_rid.yaml"
    done <"$TMP/removed.list"
    cp "$TMP/newheld" "$STATE_DIR/held.tmp" && mv "$STATE_DIR/held.tmp" "$STATE_DIR/held"
    printf '%s\n' "$MVER" >"$STATE_DIR/manifest_version.tmp" && mv "$STATE_DIR/manifest_version.tmp" "$STATE_DIR/manifest_version"
    printf '%s\n' "$NEWETAG" >"$STATE_DIR/etag.tmp" && mv "$STATE_DIR/etag.tmp" "$STATE_DIR/etag"
}

cycle() {
    rm -rf "$TMP"
    mkdir -p "$TMP/new" || return 1
    [ -f "$STATE_DIR/held" ] || : >"$STATE_DIR/held"

    _inm=""
    if [ -s "$STATE_DIR/etag" ]; then
        _inm=$(cat "$STATE_DIR/etag")
    fi
    if [ -n "$_inm" ]; then
        _hcode=$(curl $CURL_OPTS -D "$TMP/hdr" -o "$TMP/manifest" -w '%{http_code}' \
            -H "If-None-Match: $_inm" "$WFM_URL/api/v1/deployments" 2>"$TMP/err") || _hcode=000
    else
        _hcode=$(curl $CURL_OPTS -D "$TMP/hdr" -o "$TMP/manifest" -w '%{http_code}' \
            "$WFM_URL/api/v1/deployments" 2>"$TMP/err") || _hcode=000
    fi
    case "$_hcode" in
        304) log no-change - "etag=$_inm"; return 0 ;;
        200) ;;
        000) log error - "transport error: $(tr '\n' ' ' <"$TMP/err")"; return 1 ;;
        *)   log error - "manifest poll http=$_hcode"; return 1 ;;
    esac

    NEWETAG=$(tr -d '\r' <"$TMP/hdr" | awk -F: 'tolower($1) == "etag" { sub(/^[^:]*:[ \t]*/, ""); v = $0 } END { print v }')
    MVER=$(jq -r '.manifestVersion | tostring' "$TMP/manifest" 2>/dev/null)
    case "$MVER" in ''|*[!0-9]*) log error - "malformed manifest"; return 1 ;; esac
    jq -r '.deployments[] | "\(.deploymentId) \(.digest) \(.url)"' "$TMP/manifest" >"$TMP/desired.list" 2>/dev/null \
        || { log error - "malformed manifest"; return 1; }
    log manifest - "version=$MVER deployments=$(wc -l <"$TMP/desired.list" | tr -d ' ')"

    CYCLE_OK=1
    : >"$TMP/newheld"
    : >"$TMP/removed.list"

    # Added or changed deployments
    while read -r _id _digest _url; do
        [ -n "$_id" ] || continue
        if grep -Fqx "$_id $_digest" "$STATE_DIR/held"; then
            printf '%s %s\n' "$_id" "$_digest" >>"$TMP/newheld"
            continue
        fi
        case "$_url" in
            http://*|https://*) _full=$_url ;;
            *) _full=$WFM_URL$_url ;;
        esac
        _fc=$(curl $CURL_OPTS -o "$TMP/fetch.yaml" -w '%{http_code}' "$_full" 2>"$TMP/err" </dev/null) || _fc=000
        if [ "$_fc" != "200" ]; then
            log error "$_id" "fetch http=$_fc $(tr '\n' ' ' <"$TMP/err")"
            CYCLE_OK=0
            continue
        fi
        _got="sha256:$(sha256_of "$TMP/fetch.yaml")"
        yaml_extract name "$TMP/fetch.yaml" >"$TMP/dname"
        yaml_extract comps "$TMP/fetch.yaml" >"$TMP/comps"
        _dname=$(head -n 1 "$TMP/dname")
        [ -n "$_dname" ] || _dname=$_id
        _names=$(jq -Rn '[inputs]' <"$TMP/comps")
        _n=$(wc -l <"$TMP/comps" | tr -d ' ')
        log fetch "$_id" "digest=$_digest"
        if [ "$_got" != "$_digest" ]; then
            log digest-mismatch "$_id" "expected=$_digest got=$_got"
            post_report "$_id" "$MVER" fail x 0 "$_dname" DIGEST_MISMATCH "digest mismatch: expected $_digest got $_got" "$_names" </dev/null || true
            CYCLE_OK=0
            continue
        fi
        cp "$TMP/fetch.yaml" "$TMP/new/$_id.yaml"
        post_report "$_id" "$MVER" all installing 0 "$_dname" - - "$_names" </dev/null || { CYCLE_OK=0; continue; }
        draw
        if [ "$DRAW" -lt "$FAIL_RATE" ] && [ "$_n" -gt 0 ]; then
            draw
            _idx=$(( DRAW % _n ))
            post_report "$_id" "$MVER" fail x "$_idx" "$_dname" SIMULATED_FAILURE "simulated failure applying $_dname" "$_names" </dev/null || { CYCLE_OK=0; continue; }
        else
            post_report "$_id" "$MVER" all installed 0 "$_dname" - - "$_names" </dev/null || { CYCLE_OK=0; continue; }
        fi
        printf '%s %s\n' "$_id" "$_digest" >>"$TMP/newheld"
    done <"$TMP/desired.list"

    # Removed deployments: held ids absent from the new manifest
    while read -r _id _digest; do
        [ -n "$_id" ] || continue
        if grep -q "^$_id " "$TMP/desired.list"; then
            continue
        fi
        if [ ! -f "$STATE_DIR/yaml/$_id.yaml" ]; then
            printf '%s x\n' "$_id" >>"$TMP/removed.list"
            continue
        fi
        yaml_extract comps "$STATE_DIR/yaml/$_id.yaml" >"$TMP/comps"
        yaml_extract name "$STATE_DIR/yaml/$_id.yaml" >"$TMP/dname"
        _dname=$(head -n 1 "$TMP/dname")
        _names=$(jq -Rn '[inputs]' <"$TMP/comps")
        log removal "$_id" "absent from manifest"
        if post_report "$_id" "$MVER" all removing 0 "$_dname" - - "$_names" </dev/null \
            && post_report "$_id" "$MVER" all removed 0 "$_dname" - - "$_names" </dev/null; then
            printf '%s x\n' "$_id" >>"$TMP/removed.list"
        else
            CYCLE_OK=0
        fi
    done <"$STATE_DIR/held"

    if [ "$CYCLE_OK" -eq 1 ]; then
        commit_state
        log commit - "etag=$NEWETAG version=$MVER"
        return 0
    fi
    log error - "not every report succeeded; state not saved, will retry"
    return 1
}

# --------------------------------------------------------------- main
init_rng
log start - "wfm=$WFM_URL poll=${POLL_SECONDS}s fail_rate=$FAIL_RATE seed=${SEED:-none}"
while :; do
    cycle || true
    if [ "$ONCE" = "1" ]; then
        exit 0
    fi
    sleep "$POLL_SECONDS"
done
