#!/bin/sh
# SPDX-License-Identifier: Apache-2.0

WFM_URL="${WFM_URL:-http://127.0.0.1:8080}"; WFM_URL="${WFM_URL%/}"
DEVICE_ID="${DEVICE_ID:-edge-lite-01}"
POLL_SECONDS="${POLL_SECONDS:-5}"
FAIL_RATE="${FAIL_RATE:-20}"
SEED="${SEED:-}"
ONCE="${ONCE:-0}"
STATE_DIR="${STATE_DIR:-./.agent-state}"

mkdir -p "$STATE_DIR/deployments" "$STATE_DIR/yamls"

if command -v sha256sum >/dev/null 2>&1; then
    sha256_file() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
    sha256_file() { shasum -a 256 "$1" | awk '{print $1}'; }
else
    printf 'error: neither sha256sum nor shasum found\n' >&2; exit 1
fi

log_line() {
    printf '%s %s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$DEVICE_ID" "$1" "$2" "$3"
}

get_etag() {
    awk '{ sub(/\r$/, ""); if (tolower($0) ~ /^etag:[ \t]*/) { sub(/^[^:]*:[ \t]*/, ""); sub(/[ \t]+$/, ""); print; exit } }' "$1"
}

draw_roll() {
    if [ -n "$SEED" ]; then
        _dr_c=0
        [ -f "$STATE_DIR/.draw" ] && IFS= read -r _dr_c < "$STATE_DIR/.draw"
        _dr_c=$((_dr_c + 1))
        printf '%s\n' "$_dr_c" > "$STATE_DIR/.draw"
        awk -v s="$SEED" -v n="$_dr_c" 'BEGIN{srand(s+0); for(i=0;i<n;i++) r=rand(); v=int(r*100); if(v>=100)v=99; print v}'
    else
        awk 'BEGIN{srand(); v=int(rand()*100); if(v>=100)v=99; print v}'
    fi
}

parse_yaml() {
    awk -v mode="$2" '
    function clean(v, q) {
        q = sprintf("%c", 39); sub(/^[ \t]+/, "", v)
        if (substr(v, 1, 1) == "\"") { v = substr(v, 2); sub(/".*$/, "", v) }
        else if (substr(v, 1, 1) == q) { v = substr(v, 2); sub(q ".*$", "", v) }
        else { sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v) }
        return v
    }
    {
        sub(/\r$/, "")
        if ($0 ~ /^[ \t]*($|#)/) next
        match($0, /^[ ]*/); ind = RLENGTH
        if (ind == 0) {
            in_comp = 0
            if ($0 ~ /^metadata:[ \t]*(#.*)?$/) { sec = "metadata"; meta_ind = -1 }
            else if ($0 ~ /^spec:[ \t]*(#.*)?$/) sec = "spec"
            else sec = ""
            next
        }
        if (sec == "metadata") {
            if (meta_ind < 0) meta_ind = ind
            if (ind == meta_ind && $0 ~ /^[ ]*name:[ \t]*/) {
                v = $0; sub(/^[ ]*name:[ \t]*/, "", v)
                if (mode == "meta") { print clean(v); exit }
            }
        } else if (sec == "spec") {
            if (!in_comp) {
                if ($0 ~ /^[ ]*components:[ \t]*(#.*)?$/) { in_comp = 1; comp_ind = ind; item_ind = -1; fld_ind = -1 }
                next
            }
            if (ind < comp_ind || (ind == comp_ind && $0 !~ /^[ ]*-[ \t]/ && $0 !~ /^[ ]*-$/)) { in_comp = 0; next }
            if ($0 ~ /^[ ]*-([ \t]|$)/) {
                if (item_ind < 0) item_ind = ind
                if (ind == item_ind) {
                    fld_ind = -1
                    if ($0 ~ /^[ ]*-[ \t]+[^ \t#]/) {
                        match($0, /^[ ]*-[ \t]+/); fld_ind = RLENGTH
                        if ($0 ~ /^[ ]*-[ \t]+name:[ \t]*/ && mode == "comps") {
                            v = $0; sub(/^[ ]*-[ \t]+name:[ \t]*/, "", v); print clean(v)
                        }
                    }
                }
                next
            }
            if (item_ind >= 0 && ind > item_ind) {
                if (fld_ind < 0) fld_ind = ind
                if (ind == fld_ind && $0 ~ /^[ ]*name:[ \t]*/ && mode == "comps") {
                    v = $0; sub(/^[ ]*name:[ \t]*/, "", v); print clean(v)
                }
            }
        }
    }' "$1"
}

post_status() {
    _ps_id="$1"; _ps_mv="$2"; _ps_st="$3"; _ps_src="$4"; _ps_comps="$5"; _ps_code="$6"; _ps_mode="$7"
    _ps_payload="$STATE_DIR/.payload.json"; _ps_resp="$STATE_DIR/.resp.tmp"
    printf '%s\n' "$_ps_comps" | jq -R -s \
        --arg id "$_ps_id" --argjson mv "$_ps_mv" --arg st "$_ps_st" \
        --arg src "$_ps_src" --arg code "$_ps_code" --arg mode "$_ps_mode" '
        (split("\n") | map(select(length > 0))) as $cs |
        if $st == "failed" then {
            deploymentId: $id, adoptedManifestVersion: $mv,
            status: {state: "failed", error: {
                code: $code,
                source: (if ($src | length) > 0 then $src else $id end),
                message: (if $mode == "all" then "digest mismatch" else ("simulated failure on " + ($cs[0] // $id)) end)
            }},
            components: ($cs | to_entries | map(
                if ($mode == "all" or .key == 0) then
                    {name: .value, state: "failed", error: {code: $code, source: .value, message: (if $mode == "all" then "digest mismatch" else ("simulated failure on " + .value) end)}}
                else {name: .value, state: "installed"} end
            ))
        } else {
            deploymentId: $id, adoptedManifestVersion: $mv,
            status: {state: $st},
            components: ($cs | map({name: ., state: $st}))
        } end
    ' > "$_ps_payload" || return 1
    _ps_http=$(curl -s --connect-timeout 5 -m 15 -o "$_ps_resp" -w '%{http_code}' \
        -X POST -H 'Content-Type: application/json' --data-binary "@$_ps_payload" \
        "${WFM_URL}/api/v1/deployments/${_ps_id}/status")
    _ps_rc=$?
    if [ "$_ps_rc" -ne 0 ] || { [ "$_ps_http" != "200" ] && [ "$_ps_http" != "201" ]; }; then
        log_line "error" "$_ps_id" "post-status-failed state=${_ps_st} rc=${_ps_rc} http=${_ps_http}"
        return 1
    fi
    log_line "$_ps_st" "$_ps_id" "http=${_ps_http} mv=${_ps_mv}"
    return 0
}

run_cycle() {
    _hdr="$STATE_DIR/.hdr.tmp"; _body="$STATE_DIR/.manifest.json"; _etag=""
    [ -f "$STATE_DIR/etag" ] && IFS= read -r _etag < "$STATE_DIR/etag"
    set -- -s --connect-timeout 5 -m 15 -D "$_hdr" -o "$_body" -w '%{http_code}'
    [ -n "$_etag" ] && set -- "$@" -H "If-None-Match: $_etag"
    _http=$(curl "$@" "${WFM_URL}/api/v1/deployments"); _rc=$?
    if [ "$_rc" -ne 0 ]; then log_line "error" "-" "poll-transport-error rc=${_rc}"; return 0; fi
    if [ "$_http" = "304" ]; then log_line "no-change" "-" "etag=${_etag}"; return 0; fi
    if [ "$_http" != "200" ]; then log_line "error" "-" "poll-http-error http=${_http}"; return 0; fi

    _new_etag=$(get_etag "$_hdr")
    _mver=$(jq -r '.manifestVersion // empty' "$_body" 2>/dev/null)
    case "$_mver" in ''|*[!0-9]*) log_line "error" "-" "invalid-manifest-version"; return 0 ;; esac
    _dep_list="$STATE_DIR/.deps.tsv"
    if ! jq -r '.deployments[]? | [.deploymentId, .digest, .url] | @tsv' "$_body" > "$_dep_list" 2>/dev/null; then
        log_line "error" "-" "invalid-manifest-json"; return 0
    fi

    _all_ok=1; _staged="$STATE_DIR/.staged"; _removed="$STATE_DIR/.removed.list"
    rm -rf "$_staged"; mkdir -p "$_staged/deployments" "$_staged/yamls"; : > "$_removed"
    _tab=$(printf '\t')

    while IFS="$_tab" read -r _id _digest _url; do
        [ -n "$_id" ] || continue
        _held=""
        [ -f "$STATE_DIR/deployments/$_id" ] && IFS= read -r _held < "$STATE_DIR/deployments/$_id"
        [ "$_held" = "$_digest" ] && continue
        case "$_url" in http://*|https://*) _full_url="$_url" ;; *) _full_url="${WFM_URL}${_url}" ;; esac
        _yaml_tmp="$STATE_DIR/.yaml.tmp"
        _yhttp=$(curl -s --connect-timeout 5 -m 15 -o "$_yaml_tmp" -w '%{http_code}' "$_full_url"); _yrc=$?
        if [ "$_yrc" -ne 0 ] || [ "$_yhttp" != "200" ]; then
            log_line "error" "$_id" "fetch-failed rc=${_yrc} http=${_yhttp}"; _all_ok=0; continue
        fi
        log_line "fetch" "$_id" "digest=${_digest}"
        _actual="sha256:$(sha256_file "$_yaml_tmp")"
        _meta=$(parse_yaml "$_yaml_tmp" meta); _comps=$(parse_yaml "$_yaml_tmp" comps)
        if [ "$_actual" != "$_digest" ]; then
            log_line "digest-mismatch" "$_id" "expected=${_digest} actual=${_actual}"
            post_status "$_id" "$_mver" "failed" "$_meta" "$_comps" "DIGEST_MISMATCH" "all" || true
            _all_ok=0; continue
        fi
        cp "$_yaml_tmp" "$_staged/yamls/${_id}.yaml"
        printf '%s\n%s\n' "$_digest" "$_mver" > "$_staged/deployments/$_id"
        post_status "$_id" "$_mver" "installing" "$_meta" "$_comps" "" "" || { _all_ok=0; continue; }
        _roll=$(draw_roll)
        if [ "$_roll" -lt "$FAIL_RATE" ]; then
            post_status "$_id" "$_mver" "failed" "$_meta" "$_comps" "SIMULATED_FAILURE" "one" || _all_ok=0
        else
            post_status "$_id" "$_mver" "installed" "$_meta" "$_comps" "" "" || _all_ok=0
        fi
    done < "$_dep_list"

    for _f in "$STATE_DIR/deployments/"*; do
        [ -f "$_f" ] || continue
        _old_id="${_f##*/}"
        awk -F "$_tab" -v id="$_old_id" '$1 == id { f=1; exit } END { exit !f }' "$_dep_list" && continue
        _meta=""; _comps=""
        [ -f "$STATE_DIR/yamls/${_old_id}.yaml" ] && { _meta=$(parse_yaml "$STATE_DIR/yamls/${_old_id}.yaml" meta); _comps=$(parse_yaml "$STATE_DIR/yamls/${_old_id}.yaml" comps); }
        post_status "$_old_id" "$_mver" "removing" "$_meta" "$_comps" "" "" || { _all_ok=0; continue; }
        post_status "$_old_id" "$_mver" "removed" "$_meta" "$_comps" "" "" || { _all_ok=0; continue; }
        printf '%s\n' "$_old_id" >> "$_removed"
    done

    if [ "$_all_ok" -eq 1 ]; then
        for _sf in "$_staged/deployments/"*; do
            [ -f "$_sf" ] || continue
            _sid="${_sf##*/}"
            mv "$_sf" "$STATE_DIR/deployments/$_sid" && mv "$_staged/yamls/${_sid}.yaml" "$STATE_DIR/yamls/${_sid}.yaml"
        done
        while IFS= read -r _rid; do
            [ -n "$_rid" ] && rm -f "$STATE_DIR/deployments/$_rid" "$STATE_DIR/yamls/${_rid}.yaml"
        done < "$_removed"
        [ -n "$_new_etag" ] && printf '%s\n' "$_new_etag" > "$STATE_DIR/etag"
    fi
    rm -rf "$_staged"
}

while :; do
    run_cycle
    [ "$ONCE" = "1" ] && exit 0
    sleep "$POLL_SECONDS"
done
