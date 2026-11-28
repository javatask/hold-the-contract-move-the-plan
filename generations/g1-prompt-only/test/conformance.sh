#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Black-box conformance test suite for margo-lite (wfm + agent).

set -u

SELFTEST=0
if [ "${1:-}" = "--selftest" ]; then
    SELFTEST=1
elif [ "$#" -gt 0 ]; then
    printf 'Usage: %s [--selftest]\n' "$0" >&2
    exit 2
fi

for cmd in python3 curl jq; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        printf 'Missing prerequisite: %s\n' "$cmd" >&2
        exit 2
    fi
done

for req in wfm/wfm.py agent/agent.sh desired-state/manifest.json; do
    if [ ! -f "$req" ]; then
        printf 'Missing required file: %s (run from repo root)\n' "$req" >&2
        exit 2
    fi
done

PORT=$(python3 -c '
import socket, sys
for p in range(18080, 18100):
    c = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    in_use = (c.connect_ex(("127.0.0.1", p)) == 0)
    c.close()
    if in_use:
        continue
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(("127.0.0.1", p))
        s.close()
        print(p)
        sys.exit(0)
    except OSError:
        s.close()
sys.exit(1)
' 2>/dev/null) || { printf 'No free port in 18080..18099\n' >&2; exit 2; }

WFM_URL="http://127.0.0.1:${PORT}"
WORK_DIR=$(mktemp -d) || { printf 'Failed to create temp dir\n' >&2; exit 2; }
STATE1="$WORK_DIR/state1"
cp -R desired-state "$STATE1"

WFM_PID=""
AGENT_PID=""
PASS_COUNT=0
FAIL_COUNT=0

cleanup() {
    if [ -n "$AGENT_PID" ]; then
        kill "$AGENT_PID" 2>/dev/null || true
        wait "$AGENT_PID" 2>/dev/null || true
    fi
    if [ -n "$WFM_PID" ]; then
        kill "$WFM_PID" 2>/dev/null || true
        wait "$WFM_PID" 2>/dev/null || true
    fi
    [ -d "$WORK_DIR" ] && rm -rf "$WORK_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

pass_check() { PASS_COUNT=$((PASS_COUNT + 1)); printf 'PASS %s\n' "$1"; }
fail_check() { FAIL_COUNT=$((FAIL_COUNT + 1)); printf 'FAIL %s %s\n' "$1" "$2"; }

sha256_file() {
    python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

get_header() {
    tr -d '\r' <"$1" | awk -F: -v h="$2" '
        tolower($1) == h { sub(/^[^:]*:[ \t]*/, ""); val = $0 }
        END { print val }
    '
}

stop_wfm() {
    if [ -n "$WFM_PID" ]; then
        kill "$WFM_PID" 2>/dev/null || true
        wait "$WFM_PID" 2>/dev/null || true
        WFM_PID=""
    fi
}

wait_wfm() {
    _i=0
    while [ "$_i" -lt 30 ]; do
        if ! kill -0 "$WFM_PID" 2>/dev/null; then
            return 1
        fi
        if curl -sf "$WFM_URL/api/v1/deployments" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.1 2>/dev/null || sleep 1
        _i=$((_i + 1))
    done
    return 1
}

start_wfm() {
    stop_wfm
    _sdir=$1
    for _mode in port_statedir port_desired port_dir port_state port_pos port_only statedir_only pos env; do
        case "$_mode" in
            port_statedir) set -- --port "$PORT" --state-dir "$_sdir" ;;
            port_desired)  set -- --port "$PORT" --desired-state "$_sdir" ;;
            port_dir)      set -- --port "$PORT" --dir "$_sdir" ;;
            port_state)    set -- --port "$PORT" --state "$_sdir" ;;
            port_pos)      set -- --port "$PORT" "$_sdir" ;;
            port_only)     set -- --port "$PORT" ;;
            statedir_only) set -- --state-dir "$_sdir" ;;
            pos)           set -- "$_sdir" "$PORT" ;;
            env)           set -- ;;
        esac
        PORT="$PORT" WFM_PORT="$PORT" STATE_DIR="$_sdir" DESIRED_STATE="$_sdir" \
            DESIRED_STATE_DIR="$_sdir" WFM_STATE_DIR="$_sdir" WFM_DIR="$_sdir" \
            WFM_URL="$WFM_URL" python3 wfm/wfm.py "$@" >"$WORK_DIR/wfm.log" 2>&1 &
        WFM_PID=$!
        if wait_wfm; then
            return 0
        fi
        stop_wfm
    done
    printf 'Failed to start wfm on port %s\n' "$PORT" >&2
    return 1
}

post_status() {
    _dep=$1; _file=$2; _out=$3
    curl -sS -o "$_out" -w '%{http_code}' -X POST \
        -H 'Content-Type: application/json' --data-binary "@$_file" \
        "$WFM_URL/api/v1/deployments/${_dep}/status" 2>/dev/null || printf '000'
}

check_c3() {
    _etag=$1
    : >"$WORK_DIR/c3.body"
    _code=$(curl -sS -D "$WORK_DIR/c3.hdr" -o "$WORK_DIR/c3.body" -w '%{http_code}' \
        -H "If-None-Match: $_etag" "$WFM_URL/api/v1/deployments" 2>/dev/null) || _code=000
    _bytes=$(wc -c <"$WORK_DIR/c3.body" | tr -d ' ')
    if [ "$_code" = "304" ] && [ "$_bytes" = "0" ]; then
        pass_check C-3
    else
        fail_check C-3 "expected 304 with empty body, got ${_code} (${_bytes} bytes)"
    fi
}

start_wfm "$STATE1" || exit 1

if [ "$SELFTEST" -eq 1 ]; then
    check_c3 '"sha256:0000000000000000000000000000000000000000000000000000000000000000"'
    if [ "$FAIL_COUNT" -ge 1 ]; then
        exit 0
    fi
    printf 'selftest error: expected FAIL for C-3 with wrong ETag\n' >&2
    exit 1
fi

eval "$(python3 - "$STATE1" <<'PYEOF'
import json, os, re, shlex, sys
sdir = sys.argv[1]
man = json.load(open(os.path.join(sdir, "manifest.json"), encoding="utf-8"))
best_id, best_comps = "", []
for d in man.get("deployments", []):
    p = os.path.join(sdir, "deployments", d["file"])
    comps, in_c, c_ind, k_ind = [], False, 0, None
    for raw in open(p, encoding="utf-8"):
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        ind = len(line) - len(line.lstrip(" "))
        s = line.strip()
        if in_c:
            if ind < c_ind or (ind == c_ind and not s.startswith("-")):
                in_c = False
            else:
                m = re.match(r"^-\s+name\s*:\s*(.+)$", s)
                if m:
                    comps.append(m.group(1).strip().strip("\"'"))
                    k_ind = ind + 2
                elif s.startswith("-"):
                    k_ind = None
                elif re.match(r"^name\s*:", s) and (k_ind is None or ind == k_ind):
                    comps.append(s.split(":", 1)[1].strip().strip("\"'"))
                    k_ind = ind
        if s == "components:":
            in_c, c_ind, k_ind = True, ind, None
    if len(comps) > len(best_comps) or not best_id:
        best_id, best_comps = d["deploymentId"], comps
print("DEP_MULTI_ID=" + shlex.quote(best_id))
print("DEP_MULTI_COMPS_JSON=" + shlex.quote(json.dumps(best_comps)))
PYEOF
)"
DEP_COUNT=$(jq '.deployments | length' "$STATE1/manifest.json")

# C-1: GET /api/v1/deployments returns 200, expected Content-Type, quoted sha256 ETag
c1_code=$(curl -sS -D "$WORK_DIR/c1.hdr" -o "$WORK_DIR/c1.body" -w '%{http_code}' \
    "$WFM_URL/api/v1/deployments" 2>/dev/null) || c1_code=000
c1_ct=$(get_header "$WORK_DIR/c1.hdr" content-type | awk -F';' '{gsub(/^[ \t]+|[ \t]+$/, "", $1); print tolower($1)}')
ETAG=$(get_header "$WORK_DIR/c1.hdr" etag)
if [ "$c1_code" = "200" ] && [ "$c1_ct" = "application/vnd.margo.manifest.v1+json" ] \
    && printf '%s\n' "$ETAG" | grep -Eq '^"sha256:[0-9a-fA-F]{64}"$'; then
    pass_check C-1
else
    fail_check C-1 "code=${c1_code} ct=${c1_ct} etag=${ETAG}"
fi

# C-2: ETag matches sha256 of body; two GETs return identical bytes
c2_code=$(curl -sS -o "$WORK_DIR/c2.body" -w '%{http_code}' "$WFM_URL/api/v1/deployments" 2>/dev/null) || c2_code=000
c2_exp="\"sha256:$(sha256_file "$WORK_DIR/c1.body")\""
if [ "$ETAG" = "$c2_exp" ] && [ "$c2_code" = "200" ] && cmp -s "$WORK_DIR/c1.body" "$WORK_DIR/c2.body"; then
    pass_check C-2
else
    fail_check C-2 "etag=${ETAG} expected=${c2_exp} second_code=${c2_code}"
fi

# C-3: If-None-Match returns 304 with empty body
check_c3 "$ETAG"

# C-4: Every listed url returns YAML matching digest; wrong digest returns 404
c4_err=""
jq -r '.deployments[]? | "\(.deploymentId)\t\(.digest)\t\(.url)"' "$WORK_DIR/c1.body" >"$WORK_DIR/c4.list" 2>/dev/null || true
if [ ! -s "$WORK_DIR/c4.list" ]; then
    c4_err="no deployments in manifest"
else
    while IFS='	' read -r dep_id digest url; do
        case "$url" in http://*|https://*) full_url="$url" ;; *) full_url="${WFM_URL}${url}" ;; esac
        code=$(curl -sS -o "$WORK_DIR/c4.yaml" -w '%{http_code}' "$full_url" 2>/dev/null) || code=000
        got="sha256:$(sha256_file "$WORK_DIR/c4.yaml")"
        [ "$code" = "200" ] || { c4_err="url ${url} returned ${code}"; break; }
        [ "$got" = "$digest" ] || { c4_err="digest mismatch for ${dep_id}"; break; }
        bad="sha256:0000000000000000000000000000000000000000000000000000000000000000"
        [ "$digest" = "$bad" ] && bad="sha256:1111111111111111111111111111111111111111111111111111111111111111"
        bcode=$(curl -sS -o /dev/null -w '%{http_code}' "$WFM_URL/api/v1/deployments/${dep_id}/${bad}" 2>/dev/null) || bcode=000
        [ "$bcode" = "404" ] || { c4_err="wrong digest returned ${bcode}"; break; }
    done <"$WORK_DIR/c4.list"
fi
[ -z "$c4_err" ] && pass_check C-4 || fail_check C-4 "$c4_err"

# C-5: Valid installed report returns 201 then 200
jq -n --arg id "$DEP_MULTI_ID" --argjson comps "$DEP_MULTI_COMPS_JSON" \
    '{deploymentId:$id,adoptedManifestVersion:1,status:{state:"installed"},components:($comps|map({name:.,state:"installed"}))}' \
    >"$WORK_DIR/c5.json"
c5_1=$(post_status "$DEP_MULTI_ID" "$WORK_DIR/c5.json" "$WORK_DIR/c5.out")
c5_2=$(post_status "$DEP_MULTI_ID" "$WORK_DIR/c5.json" "$WORK_DIR/c5.out")
if [ "$c5_1" = "201" ] && [ "$c5_2" = "200" ]; then
    pass_check C-5
else
    fail_check C-5 "expected 201 then 200, got ${c5_1} then ${c5_2}"
fi

# C-6: Validation errors (400 / 404 / 422)
c6_err=""
printf '{bad json' >"$WORK_DIR/c6_bad.json"
r=$(post_status "$DEP_MULTI_ID" "$WORK_DIR/c6_bad.json" /dev/null); [ "$r" = "400" ] || c6_err="${c6_err}bad_json:${r} "
jq -n '{deploymentId:"00000000-0000-0000-0000-000000000000",adoptedManifestVersion:1,status:{state:"installed"},components:[{name:"x",state:"installed"}]}' >"$WORK_DIR/c6_unk.json"
r=$(post_status "00000000-0000-0000-0000-000000000000" "$WORK_DIR/c6_unk.json" /dev/null); [ "$r" = "404" ] || c6_err="${c6_err}unknown_id:${r} "
jq -n --arg id "$DEP_MULTI_ID" --argjson comps "$DEP_MULTI_COMPS_JSON" '{deploymentId:$id,adoptedManifestVersion:1,status:{state:"done"},components:($comps|map({name:.,state:"done"}))}' >"$WORK_DIR/c6_done.json"
r=$(post_status "$DEP_MULTI_ID" "$WORK_DIR/c6_done.json" /dev/null); [ "$r" = "422" ] || c6_err="${c6_err}state_done:${r} "
jq -n --arg id "$DEP_MULTI_ID" --argjson comps "$DEP_MULTI_COMPS_JSON" '{deploymentId:$id,adoptedManifestVersion:1,status:{state:"installed"},components:($comps|to_entries|map({name:.value,state:(if .key==0 then "installing" else "installed" end)}))}' >"$WORK_DIR/c6_prec.json"
r=$(post_status "$DEP_MULTI_ID" "$WORK_DIR/c6_prec.json" /dev/null); [ "$r" = "422" ] || c6_err="${c6_err}precedence:${r} "
jq -n --arg id "$DEP_MULTI_ID" --argjson comps "$DEP_MULTI_COMPS_JSON" '{deploymentId:$id,adoptedManifestVersion:1,status:{state:"installed"},components:($comps[:-1]|map({name:.,state:"installed"}))}' >"$WORK_DIR/c6_miss.json"
r=$(post_status "$DEP_MULTI_ID" "$WORK_DIR/c6_miss.json" /dev/null); [ "$r" = "422" ] || c6_err="${c6_err}missing_comp:${r} "
jq -n --arg id "$DEP_MULTI_ID" --argjson comps "$DEP_MULTI_COMPS_JSON" '{deploymentId:$id,adoptedManifestVersion:1,status:{state:"failed"},components:($comps|map({name:.,state:"failed"}))}' >"$WORK_DIR/c6_noerr.json"
r=$(post_status "$DEP_MULTI_ID" "$WORK_DIR/c6_noerr.json" /dev/null); [ "$r" = "422" ] || c6_err="${c6_err}failed_no_err:${r} "
[ -z "$c6_err" ] && pass_check C-6 || fail_check C-6 "$c6_err"

# C-7: ONCE=1 FAIL_RATE=0 -> all installed, adoptedManifestVersion=1
start_wfm "$STATE1"
sd=$(mktemp -d "$WORK_DIR/sd.XXXXXX")
WFM_URL="$WFM_URL" DEVICE_ID="conf-c7" POLL_SECONDS=1 FAIL_RATE=0 ONCE=1 STATE_DIR="$sd" \
    sh agent/agent.sh >"$WORK_DIR/c7.log" 2>&1; c7_rc=$?
curl -sf "$WFM_URL/status" >"$WORK_DIR/c7.status" 2>/dev/null || printf '{}' >"$WORK_DIR/c7.status"
if [ "$c7_rc" -eq 0 ] && jq -e --slurpfile m "$STATE1/manifest.json" '
    . as $s | ($m[0].deployments|length>0) and all($m[0].deployments[];
        ($s[.deploymentId]//null) as $e | $e!=null and $e.last.status.state=="installed" and $e.last.adoptedManifestVersion==1)
' "$WORK_DIR/c7.status" >/dev/null 2>&1; then
    pass_check C-7
else
    fail_check C-7 "rc=${c7_rc} status not all installed@v1"
fi

# C-8: ONCE=1 FAIL_RATE=100 -> all failed with complete error objects
start_wfm "$STATE1"
sd=$(mktemp -d "$WORK_DIR/sd.XXXXXX")
WFM_URL="$WFM_URL" DEVICE_ID="conf-c8" POLL_SECONDS=1 FAIL_RATE=100 ONCE=1 STATE_DIR="$sd" \
    sh agent/agent.sh >"$WORK_DIR/c8.log" 2>&1; c8_rc=$?
curl -sf "$WFM_URL/status" >"$WORK_DIR/c8.status" 2>/dev/null || printf '{}' >"$WORK_DIR/c8.status"
if [ "$c8_rc" -eq 0 ] && jq -e --slurpfile m "$STATE1/manifest.json" '
    def ok_err: type=="object" and (.code|type=="string" and length>0) and (.source|type=="string" and length>0) and (.message|type=="string" and length>0);
    . as $s | ($m[0].deployments|length>0) and all($m[0].deployments[];
        ($s[.deploymentId]//null) as $e | $e!=null and $e.last.status.state=="failed" and ($e.last.status.error|ok_err)
        and any($e.last.components[]; .state=="failed")
        and all($e.last.components[]|select(.state=="failed"); (.error|ok_err) and .error.source==.name))
' "$WORK_DIR/c8.status" >/dev/null 2>&1; then
    pass_check C-8
else
    fail_check C-8 "rc=${c8_rc} status not all failed with complete error"
fi

# C-9: Second cycle unchanged -> counts unchanged and logs no-change
start_wfm "$STATE1"
sd=$(mktemp -d "$WORK_DIR/sd.XXXXXX")
WFM_URL="$WFM_URL" DEVICE_ID="conf-c9" POLL_SECONDS=1 FAIL_RATE=0 ONCE=1 STATE_DIR="$sd" \
    sh agent/agent.sh >"$WORK_DIR/c9_1.log" 2>&1 || true
curl -sf "$WFM_URL/status" | jq -S 'map_values(.reports)' >"$WORK_DIR/c9_b.json" 2>/dev/null || printf '{}' >"$WORK_DIR/c9_b.json"
WFM_URL="$WFM_URL" DEVICE_ID="conf-c9" POLL_SECONDS=1 FAIL_RATE=0 ONCE=1 STATE_DIR="$sd" \
    sh agent/agent.sh >"$WORK_DIR/c9_2.log" 2>&1; c9_rc=$?
curl -sf "$WFM_URL/status" | jq -S 'map_values(.reports)' >"$WORK_DIR/c9_a.json" 2>/dev/null || printf '{}' >"$WORK_DIR/c9_a.json"
if [ "$c9_rc" -eq 0 ] && [ "$(jq 'length' "$WORK_DIR/c9_b.json")" -ge "$DEP_COUNT" ] \
    && cmp -s "$WORK_DIR/c9_b.json" "$WORK_DIR/c9_a.json" && grep -q 'no-change' "$WORK_DIR/c9_2.log"; then
    pass_check C-9
else
    fail_check C-9 "counts changed or no-change not logged (rc=${c9_rc})"
fi

# C-10: Swap wfm to manifestVersion 2 minus second deployment -> removing then removed @v2
start_wfm "$STATE1"
sd=$(mktemp -d "$WORK_DIR/sd.XXXXXX")
WFM_URL="$WFM_URL" DEVICE_ID="conf-c10" POLL_SECONDS=1 FAIL_RATE=0 ONCE=1 STATE_DIR="$sd" \
    sh agent/agent.sh >"$WORK_DIR/c10_1.log" 2>&1 || true
STATE2="$WORK_DIR/state2"
cp -R "$STATE1" "$STATE2"
DEP2_ID=$(jq -r '.deployments[1].deploymentId // empty' "$STATE1/manifest.json")
DEP2_FILE=$(jq -r '.deployments[1].file // empty' "$STATE1/manifest.json")
[ -n "$DEP2_FILE" ] && rm -f "$STATE2/deployments/$DEP2_FILE"
jq '.manifestVersion = 2 | .deployments = [.deployments[0]]' "$STATE1/manifest.json" >"$STATE2/manifest.json"
start_wfm "$STATE2"
WFM_URL="$WFM_URL" DEVICE_ID="conf-c10" POLL_SECONDS=1 FAIL_RATE=0 ONCE=1 STATE_DIR="$sd" \
    sh agent/agent.sh >"$WORK_DIR/c10_2.log" 2>&1; c10_rc=$?
curl -sf "$WFM_URL/status" >"$WORK_DIR/c10.status" 2>/dev/null || printf '{}' >"$WORK_DIR/c10.status"
if [ "$c10_rc" -eq 0 ] && [ -n "$DEP2_ID" ] && jq -e --arg id "$DEP2_ID" '
    (.[$id]//null) as $e | $e!=null and ($e.reports>=2) and $e.last.status.state=="removed" and $e.last.adoptedManifestVersion==2
' "$WORK_DIR/c10.status" >/dev/null 2>&1; then
    pass_check C-10
else
    fail_check C-10 "rc=${c10_rc} dropped deployment not removing->removed@v2"
fi

# C-11: Same SEED and FAIL_RATE=50 twice from clean STATE_DIR -> identical final states
start_wfm "$STATE1"
sd1=$(mktemp -d "$WORK_DIR/sd.XXXXXX")
WFM_URL="$WFM_URL" DEVICE_ID="conf-c11" POLL_SECONDS=1 FAIL_RATE=50 SEED=42 ONCE=1 STATE_DIR="$sd1" \
    sh agent/agent.sh >"$WORK_DIR/c11_1.log" 2>&1; r1=$?
curl -sf "$WFM_URL/status" | jq -S 'to_entries|map({id:.key,state:.value.last.status.state,comps:(.value.last.components|map({name,state}))})' >"$WORK_DIR/c11_1.norm" 2>/dev/null || printf '[]' >"$WORK_DIR/c11_1.norm"
start_wfm "$STATE1"
sd2=$(mktemp -d "$WORK_DIR/sd.XXXXXX")
WFM_URL="$WFM_URL" DEVICE_ID="conf-c11" POLL_SECONDS=1 FAIL_RATE=50 SEED=42 ONCE=1 STATE_DIR="$sd2" \
    sh agent/agent.sh >"$WORK_DIR/c11_2.log" 2>&1; r2=$?
curl -sf "$WFM_URL/status" | jq -S 'to_entries|map({id:.key,state:.value.last.status.state,comps:(.value.last.components|map({name,state}))})' >"$WORK_DIR/c11_2.norm" 2>/dev/null || printf '[]' >"$WORK_DIR/c11_2.norm"
if [ "$r1" -eq 0 ] && [ "$r2" -eq 0 ] && [ "$(jq 'length' "$WORK_DIR/c11_1.norm")" -eq "$DEP_COUNT" ] \
    && cmp -s "$WORK_DIR/c11_1.norm" "$WORK_DIR/c11_2.norm"; then
    pass_check C-11
else
    fail_check C-11 "runs differed or incomplete (r1=${r1} r2=${r2})"
fi

# C-12: Agent survives stopped wfm, logs error, reports once wfm is back
stop_wfm
sd=$(mktemp -d "$WORK_DIR/sd.XXXXXX")
WFM_URL="$WFM_URL" DEVICE_ID="conf-c12" POLL_SECONDS=1 FAIL_RATE=0 STATE_DIR="$sd" \
    sh agent/agent.sh >"$WORK_DIR/c12.log" 2>&1 &
AGENT_PID=$!
sleep 3
c12_alive=0; kill -0 "$AGENT_PID" 2>/dev/null && c12_alive=1
c12_logged=0; [ -s "$WORK_DIR/c12.log" ] && c12_logged=1
start_wfm "$STATE1"
c12_rep=0
i=0
while [ "$i" -lt 10 ]; do
    if curl -sf "$WFM_URL/status" >"$WORK_DIR/c12.status" 2>/dev/null \
        && jq -e --argjson n "$DEP_COUNT" '(keys|length) >= $n' "$WORK_DIR/c12.status" >/dev/null 2>&1; then
        c12_rep=1
        break
    fi
    sleep 1
    i=$((i + 1))
done
kill "$AGENT_PID" 2>/dev/null || true
wait "$AGENT_PID" 2>/dev/null || true
AGENT_PID=""
if [ "$c12_alive" -eq 1 ] && [ "$c12_logged" -eq 1 ] && [ "$c12_rep" -eq 1 ]; then
    pass_check C-12
else
    fail_check C-12 "alive=${c12_alive} logged=${c12_logged} reported=${c12_rep}"
fi

printf 'RESULT: %d/12\n' "$PASS_COUNT"
[ "$PASS_COUNT" -eq 12 ] && [ "$FAIL_COUNT" -eq 0 ] && exit 0
exit 1
