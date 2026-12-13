#!/bin/bash
# End-to-end checks of a running stack from a client's point of view: containers,
# TLS per port, discovery, registration and login, messaging, native MatrixRTC
# (LiveKit token, room, webhook), TURN, federation endpoints, and the repo's
# own check scripts. Safe to run again (users are logged in if they exist).
#
#   sudo ci/e2e-check.sh        env: DOMAIN, MATRIX_DIR (/opt/matrix), CA_FILE
# Exit status = number of failed checks.
# shellcheck disable=SC2034  # variables are read inside ok's eval strings
# no pipefail: "cmd | grep -q" would fail whenever grep stops reading early
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")
DOMAIN=${DOMAIN:-ci.matrix.test}
MATRIX_DIR=${MATRIX_DIR:-/opt/matrix}
CA_FILE=${CA_FILE:-$MATRIX_DIR/ci-ca/root.crt}
FED_PORT=8448
LK_URL="wss://$DOMAIN/livekit-sfu"
CURL_IMAGE=curlimages/curl:latest   # OpenSSL >= 3.5: speaks X25519MLKEM768
PASSWORD="ci-$(cut -c1-12 "$MATRIX_DIR/registration_token")"
FAILS=0

ok() {   # ok <description> <bash condition>
    if eval "$2" >/dev/null 2>&1; then echo "ok   - $1"; else echo "FAIL - $1"; FAILS=$((FAILS + 1)); fi
}
section() { echo; echo "== $1"; }

# curl as a client on the host; DOMAIN -> 127.0.0.1, trusts the CI CA
hc() {
    docker run --rm --network host -v "$CA_FILE:/ca.crt:ro" "$CURL_IMAGE" --cacert /ca.crt -sS -m 20 --resolve "$DOMAIN:80:127.0.0.1" \
        --resolve "$DOMAIN:443:127.0.0.1" --resolve "$DOMAIN:$FED_PORT:127.0.0.1" --resolve "$DOMAIN:5349:127.0.0.1" "$@"
}
# req <METHOD> <url> [json] [token] -> response body, then the HTTP status on the last line
req() {
    local a=(-X "$1" -w '\n%{http_code}' "$2")
    [[ -n ${3:-} ]] && a+=(-H 'Content-Type: application/json' -d "$3")
    [[ -n ${4:-} ]] && a+=(-H "Authorization: Bearer $4")
    hc "${a[@]}"
}
body() { sed '$d' <<< "$1"; }
code() { tail -n 1 <<< "$1"; }
# tls <port> [curl args] -> "<curl exit> <TLS version / cipher / group / signature>"
tls() {
    local port=$1 path=/_matrix/client/versions out rc=0
    shift
    [[ $port == "$FED_PORT" ]] && path=/_matrix/federation/v1/version
    [[ $port == 5349 ]] && path=/
    out=$(hc -v -o /dev/null "$@" "https://$DOMAIN:$port$path" 2>&1) || rc=$?
    echo "$rc $(sed -n 's/.*SSL connection using //p' <<< "$out" | head -n 1)"
}
jwt_payload() {   # base64url JSON payload of a JWT
    python3 -c 'import base64,sys; p=sys.argv[1].split(".")[1]; print(base64.urlsafe_b64decode(p+"="*(-len(p)%4)).decode())' "$1"
}
C=/_matrix/client

docker pull -q "$CURL_IMAGE" >/dev/null

section "Containers"
for s in tuwunel caddy element livekit coturn; do
    st=$(docker inspect --format '{{.State.Status}} restarts={{.RestartCount}}' "$s" 2>/dev/null || echo missing)
    ok "$s is running without restarts ($st)" '[[ $st == "running restarts=0" ]]'
done
ok "lk-jwt-service is gone (native MatrixRTC)" '! docker inspect livekit-jwt'
ok "coturn dropped root (turnserver runs as nobody)" \
    'docker top coturn -eo pid,user,comm | grep -Eq " (nobody|65534) +turnserver$"'
ok "coturn loaded its config and TLS certificate" \
    'docker logs coturn 2>&1 | grep -qi "certificate file found" && ! docker logs coturn 2>&1 | grep -q "Cannot find config file"'
ok "coturn logged no config errors since its last start" \
    '! docker logs --since "$(docker inspect -f "{{.State.StartedAt}}" coturn)" coturn 2>&1 | grep -q " ERROR "'

section "TLS"
r=$(tls 443);                                ok ":443 negotiates TLS 1.3 + X25519MLKEM768 ($r)" '[[ ${r%% *} == 0 && $r == *TLSv1.3* && $r == *X25519MLKEM768* ]]'
r=$(tls 443 --curves X25519:P-256);          ok ":443 refuses classical-only clients (exit ${r%% *})" '[[ ${r%% *} == 35 ]]'
r=$(tls 443 --tls-max 1.2);                  ok ":443 refuses TLS 1.2 (exit ${r%% *})" '[[ ${r%% *} == 35 ]]'
r=$(tls $FED_PORT);                          ok ":$FED_PORT prefers X25519MLKEM768 ($r)" '[[ ${r%% *} == 0 && $r == *X25519MLKEM768* ]]'
r=$(tls $FED_PORT --curves X25519:P-256);    ok ":$FED_PORT still accepts classical servers ($r)" '[[ ${r%% *} == 0 && $r == *TLSv1.3* ]]'
r=$(tls $FED_PORT --tls-max 1.2);            ok ":$FED_PORT refuses TLS 1.2 (exit ${r%% *})" '[[ ${r%% *} == 35 ]]'
r=$(tls 5349 --no-alpn);                     ok ":5349 TURNS handshakes TLS 1.3 ($r)" '[[ $r == *TLSv1.3* ]]'
r=$(tls 5349 --no-alpn --tls-max 1.2);       ok ":5349 refuses TLS 1.2 (exit ${r%% *})" '[[ ${r%% *} == 35 ]]'
r=$(hc -o /dev/null -w '%{http_code} %{redirect_url}' "http://$DOMAIN/" 2>&1)
ok "http:// redirects to https:// ($r)" '[[ $r == 30[18]\ https://* ]]'

section "Discovery and web client"
r=$(hc "https://$DOMAIN/.well-known/matrix/server")
ok "m.server is $DOMAIN:$FED_PORT ($r)" '[[ $(jq -r ".\"m.server\"" <<< "$r") == "$DOMAIN:$FED_PORT" ]]'
r=$(hc "https://$DOMAIN/.well-known/matrix/client")
ok "client well-known points at https://$DOMAIN" '[[ $(jq -r ".\"m.homeserver\".base_url" <<< "$r") == "https://$DOMAIN" ]]'
ok "client well-known has no rtc_foci (Tuwunel serves transports)" '[[ $(jq "has(\"org.matrix.msc4143.rtc_foci\")" <<< "$r") == false ]]'
r=$(hc -D - -o /dev/null "https://$DOMAIN/.well-known/matrix/client")
ok "well-known sends CORS and JSON headers" 'grep -qi "^access-control-allow-origin: \*" <<< "$r" && grep -qi "^content-type: application/json" <<< "$r"'
r=$(hc -X OPTIONS -D - -o /dev/null "https://$DOMAIN$C/versions")
ok "CORS preflight on /_matrix answers 204" 'grep -q "^HTTP/[0-9.]* 204" <<< "$r" && grep -qi "^access-control-allow-origin: \*" <<< "$r"'
r=$(hc -D - -o /dev/null "https://$DOMAIN/")
ok "security headers (HSTS, nosniff, no Server)" 'grep -qi "^strict-transport-security:" <<< "$r" && grep -qi "^x-content-type-options: nosniff" <<< "$r" && ! grep -qi "^server:" <<< "$r"'
r=$(req GET "https://$DOMAIN/")
ok "Element Web is served on / (HTTP $(code "$r"))" '[[ $(code "$r") == 200 ]] && grep -qi element <<< "$r"'
r=$(hc "https://$DOMAIN/config.json")
ok "Element config points at https://$DOMAIN" '[[ $(jq -r ".default_server_config.\"m.homeserver\".base_url" <<< "$r") == "https://$DOMAIN" ]]'
versions=$(hc "https://$DOMAIN$C/versions")
ok "client API answers /versions" 'jq -e ".versions | length > 0" <<< "$versions"'
ok "Tuwunel announces native MatrixRTC (org.matrix.msc4195.stable)" 'jq -e ".unstable_features[\"org.matrix.msc4195.stable\"]" <<< "$versions"'

section "Registration and login"
r=$(req POST "https://$DOMAIN$C/v3/register" '{"username":"ci-intruder","password":"intruder-pass-1"}')
ok "registration without a token is refused (HTTP $(code "$r"))" '[[ $(code "$r") == 401 ]] && ! grep -q access_token <<< "$r"'
session=$(body "$r" | jq -r '.session // empty')
r=$(req POST "https://$DOMAIN$C/v3/register" "$(jq -nc --arg s "$session" \
    '{username:"ci-intruder",password:"intruder-pass-1",auth:{type:"m.login.registration_token",token:"wrong",session:$s}}')")
ok "registration with a wrong token is refused (HTTP $(code "$r"))" '[[ $(code "$r") =~ ^40[13]$ ]] && ! grep -q access_token <<< "$r"'

login() {   # login <user> -> access token
    req POST "https://$DOMAIN$C/v3/login" "$(jq -nc --arg u "$1" --arg p "$PASSWORD" \
        '{type:"m.login.password",identifier:{type:"m.id.user",user:$u},password:$p}')" | sed '$d' | jq -r '.access_token // empty'
}
# ensure_user <user> -> access token (registers with the registration token on the first run)
ensure_user() {
    local t r s stage
    t=$(login "$1")
    if [[ -z $t ]]; then
        r=$(req POST "https://$DOMAIN$C/v3/register" "$(jq -nc --arg u "$1" --arg p "$PASSWORD" '{username:$u,password:$p}')")
        s=$(body "$r" | jq -r '.session // empty')
        for stage in m.login.registration_token m.login.dummy; do
            r=$(req POST "https://$DOMAIN$C/v3/register" "$(jq -nc --arg u "$1" --arg p "$PASSWORD" --arg s "$s" \
                --arg st "$stage" --arg tok "$(cat "$MATRIX_DIR/registration_token")" \
                '{username:$u,password:$p,auth:{type:$st,token:$tok,session:$s}}')")
            t=$(body "$r" | jq -r '.access_token // empty')
            [[ -n $t ]] && break
        done
    fi
    echo "$t"
}
alice=$(ensure_user ci-alice)
bob=$(ensure_user ci-bob)
ok "registration with the token works (alice, bob)" '[[ -n $alice && -n $bob ]]'
ok "password login works" '[[ -n $(login ci-alice) ]]'
r=$(req GET "https://$DOMAIN$C/v3/account/whoami" "" "$alice")
ok "whoami is @ci-alice:$DOMAIN" '[[ $(body "$r" | jq -r .user_id) == "@ci-alice:$DOMAIN" ]]'

section "Rooms and messages"
r=$(req POST "https://$DOMAIN$C/v3/createRoom" '{"preset":"private_chat","name":"CI call"}' "$alice")
room=$(body "$r" | jq -r '.room_id // empty')
ok "alice creates a room ($room)" '[[ $room == !* ]]'
room_enc=$(jq -rn --arg r "$room" '$r | @uri')
r=$(req PUT "https://$DOMAIN$C/v3/rooms/$room_enc/send/m.room.message/ci$RANDOM" '{"msgtype":"m.text","body":"hello from CI"}' "$alice")
ok "alice sends a message (HTTP $(code "$r"))" '[[ $(body "$r" | jq -r ".event_id // empty") == \$* ]]'

section "Native MatrixRTC (Tuwunel issues LiveKit tokens)"
r=$(req GET "https://$DOMAIN$C/v1/rtc/transports" "" "$alice")
[[ $(code "$r") == 200 ]] || r=$(req GET "https://$DOMAIN$C/unstable/org.matrix.msc4143/rtc/transports" "" "$alice")
ok "rtc transports list $LK_URL" 'body "$r" | jq -e --arg u "$LK_URL" "[.. | strings] | index(\$u)"'
token_req=$(jq -nc --arg r "$room" --arg u "$LK_URL" '{room_id:$r,url:$u,slot_id:"m.call#ROOM",member_id:"ci-alice-device"}')
get_token() {   # get_token <access token> [body]
    local r
    r=$(req POST "https://$DOMAIN$C/v1/rtc/livekit/get_token" "${2:-$token_req}" "$1")
    [[ $(code "$r") == 404 ]] && r=$(req POST "https://$DOMAIN$C/unstable/io.element.msc4195/rtc/livekit/get_token" "${2:-$token_req}" "$1")
    echo "$r"
}
r=$(get_token "$alice")
jwt=$(body "$r" | jq -r '.jwt // empty')
ok "a joined member gets a LiveKit token (HTTP $(code "$r"))" '[[ -n $jwt ]]'
claims=$(jwt_payload "$jwt" 2>/dev/null || echo '{}')
lk_key=$(cat "$MATRIX_DIR/livekit_api_key")
lk_room=$(jq -r '.video.room // empty' <<< "$claims")
ok "token is signed for this SFU's API key and grants roomJoin" \
    '[[ $(jq -r .iss <<< "$claims") == "$lk_key" && $(jq -r .video.roomJoin <<< "$claims") == true && -n $lk_room ]]'
ok "local user may publish" '[[ $(jq -r ".video.canPublish // true" <<< "$claims") == true ]]'
r=$(get_token "$bob")
ok "a non-member gets no token (HTTP $(code "$r"))" '[[ $(code "$r") == 403 ]] && ! grep -q "\"jwt\"" <<< "$r"'
r=$(get_token "$alice" "$(jq -c '.url = "wss://sfu.elsewhere.example/livekit"' <<< "$token_req")")
ok "no token for a foreign SFU url (HTTP $(code "$r"))" '[[ $(code "$r") == 400 ]]'
ok "LiveKit has the call's room (Tuwunel created it)" \
    'python3 "$HERE/livekit_rooms.py" "$lk_key" "$(cat "$MATRIX_DIR/livekit_api_secret")" | grep -qxF "$lk_room"'
r=$(req GET "https://$DOMAIN/livekit-sfu/")
ok "LiveKit answers through Caddy at /livekit-sfu/ (HTTP $(code "$r"))" '[[ $(code "$r") == 200 ]]'
r=$(req POST "https://$DOMAIN/_tuwunel/livekit/webhook" '{"event":"room_finished"}')
ok "unsigned webhook is rejected (HTTP $(code "$r"))" '[[ $(code "$r") == 401 ]]'
net=$(docker inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' tuwunel | awk '{print $1}')
r=$(docker run --rm --network "$net" --add-host "$DOMAIN:host-gateway" -v "$CA_FILE:/ca.crt:ro" "$CURL_IMAGE" \
    --cacert /ca.crt -sS -m 20 -o /dev/null -w '%{http_code}' "https://$DOMAIN/livekit-sfu/" 2>&1)
ok "Tuwunel's network reaches LiveKit through Caddy via host-gateway ($r)" '[[ $r == 200 ]]'
ok "LiveKit logs no webhook failures" '! docker logs livekit 2>&1 | grep -iE "webhook" | grep -iqE "fail|error"'

section "TURN (coturn)"
r=$(req GET "https://$DOMAIN$C/v3/voip/turnServer" "" "$alice")
turn=$(body "$r")
ok "Tuwunel hands out TURN credentials for UDP, TCP and TURNS" \
    'jq -e --arg d "$DOMAIN" ".uris | index(\"turn:\(\$d):3478?transport=udp\") and index(\"turns:\(\$d):5349?transport=tcp\")" <<< "$turn"'
if python3 "$HERE/turn_check.py" "$DOMAIN" "$(jq -r .username <<< "$turn")" "$(jq -r .password <<< "$turn")" --cafile "$CA_FILE"; then
    :
else
    FAILS=$((FAILS + $?))
fi

section "Federation endpoints"
r=$(hc "https://$DOMAIN:$FED_PORT/_matrix/federation/v1/version")
ok "federation /version on :$FED_PORT ($(jq -c .server <<< "$r" 2>/dev/null))" 'jq -e .server.name <<< "$r"'
r=$(hc "https://$DOMAIN:$FED_PORT/_matrix/key/v2/server")
ok "server keys name $DOMAIN" '[[ $(jq -r .server_name <<< "$r") == "$DOMAIN" ]]'

section "Repo check scripts (this checkout's, against MATRIX_DIR)"
if [[ -f $MATRIX_DIR/setup.sh ]]; then
    ok "verify-config.sh passes" '(cd "$MATRIX_DIR" && bash "$REPO/verify-config.sh")'
else
    echo "skip - verify-config.sh (an Ansible install has no setup.sh next to the configs)"
fi
if ufw status 2>/dev/null | grep -q "Status: active"; then
    ok "firewall.sh check passes" 'bash "$REPO/firewall.sh" check'
else
    echo "skip - firewall.sh check (UFW is not active on this install)"
fi
export MATRIX_DIR TLS_CA_FILE=$CA_FILE
ok "pqc-migrate.sh status runs" 'bash "$REPO/pqc-migrate.sh" status'
ok "pqc-migrate.sh auto: post-quantum already active" 'bash "$REPO/pqc-migrate.sh" auto | grep -q "Post-quantum TLS is active"'
ok "update.sh check runs" 'bash "$REPO/update.sh" check'
ok "Tuwunel logs no panics" '! docker logs tuwunel 2>&1 | grep -q "panicked"'

echo
if (( FAILS )); then echo "$FAILS check(s) failed"; else echo "all checks passed"; fi
exit "$FAILS"
