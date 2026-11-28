#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# margo-lite device agent: poll, fetch, pretend to apply, report. POSIX sh + curl + jq.

WFM_URL=${WFM_URL:-http://127.0.0.1:8080}
WFM_URL=${WFM_URL%/}
DEVICE_ID=${DEVICE_ID:-edge-lite-01}
POLL_SECONDS=${POLL_SECONDS:-5}
FAIL_RATE=${FAIL_RATE:-20}
STATE_DIR=${STATE_DIR:-./.agent-state}
ONCE=${ONCE:-}
SEED=${SEED:-}

case $POLL_SECONDS in ''|*[!0-9]*) POLL_SECONDS=5 ;; esac
[ "$POLL_SECONDS" -gt 0 ] 2>/dev/null || POLL_SECONDS=5
case $FAIL_RATE in ''|*[!0-9]*) FAIL_RATE=20 ;; esac
[ "$FAIL_RATE" -gt 100 ] && FAIL_RATE=100

for _c in curl jq awk sed tr date sleep; do
    command -v "$_c" >/dev/null 2>&1 || { printf 'agent: missing prerequisite: %s\n' "$_c" >&2; exit 2; }
done
if command -v sha256sum >/dev/null 2>&1; then
    HASHER=sha256sum
elif command -v shasum >/dev/null 2>&1; then
    HASHER=shasum
elif command -v openssl >/dev/null 2>&1; then
    HASHER=openssl
else
    printf 'agent: no sha256 tool found\n' >&2
    exit 2
fi

WORK=$STATE_DIR/.work
SLEEP_PID=

sha256_of() {
    case $HASHER in
        sha256sum) sha256sum "$1" | awk '{print $1}' ;;
        shasum) shasum -a 256 "$1" | awk '{print $1}' ;;
        openssl) openssl dgst -sha256 "$1" | awk '{print $NF}' ;;
    esac
}

# log <action> <deploymentId> <detail>
log() {
    _d=$(printf '%s' "$3" | tr '\n\t\r' '   ')
    [ -n "$_d" ] || _d=-
    printf '%s %s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$DEVICE_ID" "$1" "${2:--}" "$_d"
}

on_term() {
    [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
    rm -rf "$WORK"
    exit 0
}
trap on_term INT TERM

# ---- PRNG: 31-bit LCG, one advance per newly installed deployment ----
if [ -n "$SEED" ]; then
    case $SEED in
        *[!0-9]*) RNG=$(printf '%s' "$SEED" | cksum | awk '{print $1}') ;;
        *) RNG=$SEED ;;
    esac
else
    RNG=$(( $(date +%s) + $$ ))
fi
RNG=$(( RNG % 2147483648 ))

draw() {
    RNG=$(( (RNG * 1103515245 + 12345) % 2147483648 ))
    DRAW=$(( RNG / 256 ))
}

# names_of <yaml> <outfile>: writes "M<metadata.name>" then "C<component>" lines
names_of() {
    awk '
    function val(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s)
        if (length(s) >= 2 && substr(s,1,1) == substr(s,length(s),1) && (substr(s,1,1) == "\"" || substr(s,1,1) == "\047")) s = substr(s,2,length(s)-2)
        return s }
    {
        line = $0; sub(/[ \t]+#.*$/, "", line); sub(/[ \t\r]+$/, "", line)
        if (line ~ /^[ \t]*$/ || line ~ /^[ \t]*#/) next
        match(line, /^ */); ind = RLENGTH; s = substr(line, ind + 1)
        if (inmeta && ind <= metaind) inmeta = 0
        if (inmeta) {
            if (!gotmeta && s ~ /^name[ \t]*:/) { sub(/^name[ \t]*:/, "", s); v = val(s); if (v != "") { print "M" v; gotmeta = 1 } }
            next
        }
        if (incomp) {
            if (ind < compind || (ind == compind && s !~ /^-/)) incomp = 0
            else {
                if (s ~ /^-/) {
                    hasname = 0; r = substr(s, 2); sub(/^[ \t]+/, "", r)
                    if (r ~ /^name[ \t]*:/) { sub(/^name[ \t]*:/, "", r); print "C" val(r); hasname = 1 }
                } else if (s ~ /^name[ \t]*:/ && !hasname) {
                    sub(/^name[ \t]*:/, "", s); print "C" val(s); hasname = 1
                }
                next
            }
        }
        if (s == "metadata:" && ind == 0) { inmeta = 1; metaind = ind }
        else if (s == "components:") { incomp = 1; compind = ind; hasname = 0 }
    }' "$1" >"$2"
}

# post_report <id> <version> <state> <namesfile> <dname> <failidx> <code> <msg>
# Sets HTTP_CODE; returns 0 on 200/201. Sets ABORT=1 on transport error or 5xx.
post_report() {
    _id=$1
    jq -R -s --arg id "$_id" --arg v "$2" --arg st "$3" --arg dname "$5" \
        --arg fi "$6" --arg code "$7" --arg msg "$8" '
        split("\n") | map(select(length > 0)) as $n
        | {deploymentId: $id, adoptedManifestVersion: ($v | tonumber),
           status: ({state: $st} + (if $st == "failed"
                then {error: {code: $code, source: $dname, message: $msg}} else {} end)),
           components: [range(0; ($n | length)) as $i | $n[$i] as $nm
                | if $st == "failed" and $i == ($fi | tonumber)
                  then {name: $nm, state: "failed", error: {code: $code, source: $nm, message: $msg}}
                  else {name: $nm, state: (if $st == "failed" then "installed" else $st end)} end]}
        ' "$4" >"$WORK/report.json" || { log error "$_id" "cannot build report"; HTTP_CODE=000; ALL_OK=0; return 1; }
    HTTP_CODE=$(curl -sS --max-time 20 -o "$WORK/post.out" -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json' --data-binary "@$WORK/report.json" \
        "$WFM_URL/api/v1/deployments/$_id/status" 2>"$WORK/curl.err") || HTTP_CODE=000
    log report "$_id" "state=$3 http=$HTTP_CODE"
    case $HTTP_CODE in
        200|201) return 0 ;;
        000) log error "$_id" "report failed: $(cat "$WORK/curl.err")"; ABORT=1 ;;
        5*) log error "$_id" "report failed: server error $HTTP_CODE"; ABORT=1 ;;
        *) log error "$_id" "report rejected: http $HTTP_CODE" ;;
    esac
    ALL_OK=0
    return 1
}

valid_id() {
    case $1 in ''|*[!A-Za-z0-9-]*) return 1 ;; esac
    return 0
}

cycle() {
    rm -rf "$WORK"
    mkdir -p "$WORK/stage" "$STATE_DIR/deployments" || { log error - "cannot create state dir"; return; }
    ALL_OK=1
    ABORT=0

    _inm=
    if [ -s "$STATE_DIR/etag" ]; then
        _etag=$(cat "$STATE_DIR/etag")
        _inm=$_etag
    fi
    log poll - "$WFM_URL/api/v1/deployments"
    if [ -n "$_inm" ]; then
        _code=$(curl -sS --max-time 20 -D "$WORK/hdr" -o "$WORK/manifest.json" -w '%{http_code}' \
            -H "If-None-Match: $_inm" "$WFM_URL/api/v1/deployments" 2>"$WORK/curl.err") || _code=000
    else
        _code=$(curl -sS --max-time 20 -D "$WORK/hdr" -o "$WORK/manifest.json" -w '%{http_code}' \
            "$WFM_URL/api/v1/deployments" 2>"$WORK/curl.err") || _code=000
    fi
    case $_code in
        304) log no-change - "etag=$_inm"; return ;;
        200) ;;
        000) log error - "manifest request failed: $(cat "$WORK/curl.err")"; return ;;
        *) log error - "manifest request returned http $_code"; return ;;
    esac
    NEW_ETAG=$(tr -d '\r' <"$WORK/hdr" | awk -F: 'tolower($1) == "etag" { sub(/^[^:]*:[ \t]*/, ""); v = $0 } END { print v }')
    if ! jq -e '(.manifestVersion | type == "number") and (.deployments | type == "array")' \
        "$WORK/manifest.json" >/dev/null 2>&1; then
        log error - "invalid manifest body"
        return
    fi
    VERSION=$(jq -r '.manifestVersion' "$WORK/manifest.json")
    jq -r '.deployments[] | [.deploymentId, .digest, .url] | @tsv' "$WORK/manifest.json" >"$WORK/list" \
        || { log error - "cannot parse manifest"; return; }
    : >"$WORK/newids"
    : >"$WORK/installs"

    # Step 2: fetch and verify deployments whose digest is not held.
    while IFS='	' read -r _id _digest _url; do
        [ "$ABORT" = 1 ] && break
        valid_id "$_id" || { log error - "skipping invalid deploymentId"; ALL_OK=0; continue; }
        printf '%s\n' "$_id" >>"$WORK/newids"
        if [ -f "$STATE_DIR/deployments/$_id/digest" ] && [ "$(cat "$STATE_DIR/deployments/$_id/digest")" = "$_digest" ]; then
            continue
        fi
        case $_url in http://*|https://*) _full=$_url ;; *) _full=$WFM_URL$_url ;; esac
        _c=$(curl -sS --max-time 20 -o "$WORK/dl.yaml" -w '%{http_code}' "$_full" 2>"$WORK/curl.err") || _c=000
        if [ "$_c" != 200 ]; then
            log error "$_id" "fetch failed: http $_c $(cat "$WORK/curl.err")"
            ALL_OK=0
            [ "$_c" = 000 ] && ABORT=1
            case $_c in 5*) ABORT=1 ;; esac
            continue
        fi
        _got=sha256:$(sha256_of "$WORK/dl.yaml")
        names_of "$WORK/dl.yaml" "$WORK/dl.names"
        _dname=$(sed -n 's/^M//p' "$WORK/dl.names" | sed -n '1p')
        [ -n "$_dname" ] || _dname=$_id
        sed -n 's/^C//p' "$WORK/dl.names" >"$WORK/dl.comps"
        if [ "$_got" != "$_digest" ]; then
            log digest-mismatch "$_id" "expected=$_digest got=$_got"
            ALL_OK=0
            [ -s "$WORK/dl.comps" ] || printf '%s\n' "$_dname" >"$WORK/dl.comps"
            post_report "$_id" "$VERSION" failed "$WORK/dl.comps" "$_dname" 0 DIGEST_MISMATCH \
                "downloaded content does not match digest" || true
            continue
        fi
        if [ ! -s "$WORK/dl.comps" ]; then
            log error "$_id" "deployment has no components"
            ALL_OK=0
            continue
        fi
        log fetch "$_id" "$_digest"
        mkdir -p "$WORK/stage/$_id"
        cp "$WORK/dl.yaml" "$WORK/stage/$_id/deployment.yaml"
        printf '%s\n' "$_digest" >"$WORK/stage/$_id/digest"
        cp "$WORK/dl.comps" "$WORK/stage/$_id/comps"
        printf '%s\n' "$_dname" >"$WORK/stage/$_id/name"
        printf '%s\n' "$_id" >>"$WORK/installs"
    done <"$WORK/list"

    # Step 3: simulate install, in manifest order.
    while read -r _id; do
        [ "$ABORT" = 1 ] && break
        _sd=$WORK/stage/$_id
        _dname=$(sed -n '1p' "$_sd/name")
        _ncomp=$(wc -l <"$_sd/comps" | tr -d ' ')
        log install-start "$_id" "components=$_ncomp"
        post_report "$_id" "$VERSION" installing "$_sd/comps" "$_dname" -1 - - || continue
        draw
        if [ $(( DRAW % 100 )) -lt "$FAIL_RATE" ]; then
            _fi=$(( (DRAW / 100) % _ncomp ))
            log install-failed "$_id" "simulated failure on component index $_fi"
            post_report "$_id" "$VERSION" failed "$_sd/comps" "$_dname" "$_fi" SIMULATED_FAILURE \
                "simulated install failure" || true
        else
            log install-ok "$_id" "components=$_ncomp"
            post_report "$_id" "$VERSION" installed "$_sd/comps" "$_dname" -1 - - || true
        fi
    done <"$WORK/installs"

    # Step 3b: removal of deployments held but absent from the new manifest.
    : >"$WORK/removed"
    if [ "$ABORT" != 1 ]; then
        for _p in "$STATE_DIR"/deployments/*; do
            [ -d "$_p" ] || continue
            _id=${_p##*/}
            valid_id "$_id" || continue
            grep -qxF -- "$_id" "$WORK/newids" && continue
            [ "$ABORT" = 1 ] && break
            if [ ! -f "$_p/deployment.yaml" ]; then
                log error "$_id" "stored deployment unreadable; keeping"
                ALL_OK=0
                continue
            fi
            names_of "$_p/deployment.yaml" "$WORK/rm.names"
            _dname=$(sed -n 's/^M//p' "$WORK/rm.names" | sed -n '1p')
            [ -n "$_dname" ] || _dname=$_id
            sed -n 's/^C//p' "$WORK/rm.names" >"$WORK/rm.comps"
            if [ ! -s "$WORK/rm.comps" ]; then
                log error "$_id" "stored deployment has no components; keeping"
                ALL_OK=0
                continue
            fi
            log removing "$_id" "absent from manifest version $VERSION"
            post_report "$_id" "$VERSION" removing "$WORK/rm.comps" "$_dname" -1 - - || continue
            post_report "$_id" "$VERSION" removed "$WORK/rm.comps" "$_dname" -1 - - || continue
            log removed "$_id" "ok"
            printf '%s\n' "$_id" >>"$WORK/removed"
        done
    fi

    # Step 5: commit only if every report succeeded.
    if [ "$ALL_OK" = 1 ] && [ "$ABORT" != 1 ]; then
        while read -r _id; do
            mkdir -p "$STATE_DIR/deployments/$_id"
            cp "$WORK/stage/$_id/deployment.yaml" "$STATE_DIR/deployments/$_id/deployment.yaml"
            cp "$WORK/stage/$_id/digest" "$STATE_DIR/deployments/$_id/digest"
        done <"$WORK/installs"
        while read -r _id; do
            rm -rf "$STATE_DIR/deployments/$_id"
        done <"$WORK/removed"
        if [ -n "$NEW_ETAG" ]; then
            printf '%s\n' "$NEW_ETAG" >"$STATE_DIR/etag.tmp" && mv "$STATE_DIR/etag.tmp" "$STATE_DIR/etag"
        fi
        log commit - "version=$VERSION etag=$NEW_ETAG"
    else
        log error - "cycle incomplete; state not committed"
    fi
}

mkdir -p "$STATE_DIR" || { printf 'agent: cannot create %s\n' "$STATE_DIR" >&2; exit 2; }

while :; do
    cycle
    rm -rf "$WORK"
    [ "$ONCE" = 1 ] && exit 0
    log sleep - "${POLL_SECONDS}s"
    sleep "$POLL_SECONDS" &
    SLEEP_PID=$!
    wait "$SLEEP_PID"
    SLEEP_PID=
done
