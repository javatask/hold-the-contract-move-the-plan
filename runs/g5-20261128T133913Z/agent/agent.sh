#!/bin/sh
# margo-lite device agent: poll, fetch, pretend to apply, report.
# POSIX sh + curl + jq only.

WFM_URL=${WFM_URL:-http://127.0.0.1:8080}
DEVICE_ID=${DEVICE_ID:-edge-lite-01}
POLL_SECONDS=${POLL_SECONDS:-5}
FAIL_RATE=${FAIL_RATE:-20}
STATE_DIR=${STATE_DIR:-./.agent-state}
ONCE=${ONCE:-0}
SEED=${SEED:-}

mkdir -p "$STATE_DIR/held" "$STATE_DIR/tmp" || exit 1
TMP="$STATE_DIR/tmp"

log() { # action id detail
    printf '%s %s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$DEVICE_ID" "$1" "$2" "$3"
}

# Deterministic (with SEED) or random number in 0..2^32-1 for a key.
rand_num() {
    if [ -n "$SEED" ]; then
        _h=$(printf '%s' "$SEED:$1" | sha256sum | cut -c1-8)
    else
        _h=$(od -An -N4 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
        [ -n "$_h" ] || _h=$(printf '%s' "$$:$(date +%s):$1" | sha256sum | cut -c1-8)
    fi
    printf '%d' "0x$_h"
}

# POST a JSON body to the status route; prints the HTTP code.
post_status() { # id body
    curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST \
        -H 'Content-Type: application/json' -d "$2" \
        "$WFM_URL/api/v1/deployments/$1/status" 2>/dev/null || printf '000'
}

# report id version name state failidx(optional, 1-based) code  (components in $TMP/comps)
# Builds the body from $TMP/comps and posts it. Returns 0 on 200/201.
report() { # id version depname state failidx code message
    _body=$(jq -Rn --arg id "$1" --argjson v "$2" --arg dn "$3" --arg st "$4" \
        --argjson fi "${5:-0}" --arg code "$6" --arg msg "$7" '
        [inputs | select(length > 0)] as $names
        | ($names | to_entries | map(
            .key as $i | .value as $n
            | if $st == "failed" then
                (if ($i + 1) == $fi
                 then {name: $n, state: "failed",
                       error: {code: $code, source: $n, message: $msg}}
                 else {name: $n, state: "installed"} end)
              else {name: $n, state: $st} end)) as $c
        | {deploymentId: $id, adoptedManifestVersion: $v,
           status: ({state: $st}
                    + (if $st == "failed"
                       then {error: {code: $code, source: $dn, message: $msg}}
                       else {} end)),
           components: $c}' < "$TMP/comps") || return 1
    _code=$(post_status "$1" "$_body")
    log "report-$4" "$1" "http=$_code"
    case $_code in 200|201) return 0 ;; esac
    return 1
}

# Extract metadata.name and component names from a YAML file.
yaml_name() {
    sed -n 's/^  name:[[:space:]]*//p' "$1" | head -n 1 | tr -d '\r"'"'"
}
yaml_components() {
    sed -n 's/^[[:space:]]*-[[:space:]]*name:[[:space:]]*//p' "$1" | tr -d '\r"'"'"
}

cycle() {
    ok=1
    hdr="$TMP/hdr"; man="$TMP/manifest"
    : > "$hdr"
    set -- -s -D "$hdr" -o "$man" -w '%{http_code}' --max-time 10
    if [ -s "$STATE_DIR/etag" ]; then
        set -- "$@" -H "If-None-Match: $(cat "$STATE_DIR/etag")"
    fi
    code=$(curl "$@" "$WFM_URL/api/v1/deployments" 2>/dev/null) || code=000
    case $code in
        304) log no-change - "etag held"; return 0 ;;
        200) ;;
        000) log error - "transport error"; return 1 ;;
        *) log error - "manifest http=$code"; return 1 ;;
    esac
    etag=$(sed -n 's/^[Ee][Tt][Aa][Gg]:[[:space:]]*//p' "$hdr" | tr -d '\r' | head -n 1)
    ver=$(jq -r '.manifestVersion' "$man") || { log error - "bad manifest"; return 1; }
    rm -rf "$TMP/new"; mkdir -p "$TMP/new"
    : > "$TMP/seen"
    : > "$TMP/gotdigests"

    # Install/update phase
    jq -r '.deployments[] | [.deploymentId, .digest, .url] | @tsv' "$man" > "$TMP/list"
    while IFS='	' read -r id digest url; do
        [ -n "$id" ] || continue
        printf '%s\n' "$id" >> "$TMP/seen"
        if [ -f "$STATE_DIR/held/$id.digest" ] && [ "$(cat "$STATE_DIR/held/$id.digest")" = "$digest" ]; then
            log held "$id" "$digest"
            continue
        fi
        if ! curl -s -f --max-time 10 -o "$TMP/new/$id.yaml" "$WFM_URL$url" 2>/dev/null; then
            log error "$id" "fetch failed"; ok=0; continue
        fi
        have="sha256:$(sha256sum "$TMP/new/$id.yaml" | cut -d' ' -f1)"
        name=$(yaml_name "$TMP/new/$id.yaml")
        yaml_components "$TMP/new/$id.yaml" > "$TMP/comps"
        if [ "$have" != "$digest" ]; then
            log digest-mismatch "$id" "want=$digest have=$have"
            report "$id" "$ver" "$name" failed 1 DIGEST_MISMATCH "digest mismatch" || true
            ok=0
            continue
        fi
        n=$(grep -c . "$TMP/comps")
        report "$id" "$ver" "$name" installing 0 "" "" || { ok=0; continue; }
        r=$(rand_num "$id")
        if [ $((r % 100)) -lt "$FAIL_RATE" ]; then
            fi=$(( ( $(rand_num "c:$id") % n ) + 1 ))
            report "$id" "$ver" "$name" failed "$fi" SIMULATED_FAILURE "simulated failure" || { ok=0; continue; }
        else
            report "$id" "$ver" "$name" installed 0 "" "" || { ok=0; continue; }
        fi
        printf '%s\n' "$id" >> "$TMP/gotdigests"
        cp "$TMP/comps" "$TMP/new/$id.components"
        printf '%s\n' "$name" > "$TMP/new/$id.name"
        printf '%s\n' "$digest" > "$TMP/new/$id.digest"
    done < "$TMP/list"

    # Removal phase
    for f in "$STATE_DIR"/held/*.digest; do
        [ -e "$f" ] || continue
        id=${f##*/}; id=${id%.digest}
        if grep -qx "$id" "$TMP/seen"; then continue; fi
        name=$(cat "$STATE_DIR/held/$id.name" 2>/dev/null)
        cp "$STATE_DIR/held/$id.components" "$TMP/comps"
        if report "$id" "$ver" "$name" removing && report "$id" "$ver" "$name" removed; then
            printf '%s\n' "$id" >> "$TMP/removed"
        else
            ok=0
        fi
    done

    # Commit only if every report succeeded
    if [ "$ok" = 1 ]; then
        for id in $(cat "$TMP/gotdigests"); do
            for ext in components name digest; do
                mv "$TMP/new/$id.$ext" "$STATE_DIR/held/$id.$ext"
            done
        done
        if [ -f "$TMP/removed" ]; then
            for id in $(cat "$TMP/removed"); do
                rm -f "$STATE_DIR/held/$id".*
            done
            rm -f "$TMP/removed"
        fi
        printf '%s\n' "$etag" > "$STATE_DIR/etag"
        log synced - "manifestVersion=$ver"
    else
        rm -f "$TMP/removed"
        log incomplete - "will retry"
    fi
    return 0
}

while :; do
    cycle || true
    [ "$ONCE" = 1 ] && exit 0
    sleep "$POLL_SECONDS"
done
