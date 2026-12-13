#!/bin/bash
# Exercises livekit-native.sh against the repo's real config files and a fake
# docker CLI whose answers follow the edited files.
#   Run: bash tests/livekit-native.test.sh   (needs jq)
set -u
cd "$(dirname "$0")/.."

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export MATRIX_DIR="$T/matrix"; mkdir -p "$MATRIX_DIR/backups" "$MATRIX_DIR/wellknown/matrix"
L=tests/fixtures/lk-jwt   # a stack as set up before the switch to native MatrixRTC
for f in tuwunel.toml livekit.yaml docker-compose.yml Caddyfile element-config.json wellknown/matrix/client; do
    sed -e 's/YOUR_DOMAIN/example.org/g' -e 's/PLACEHOLDER_LIVEKIT_KEY/APIkey123/g' \
        -e 's/PLACEHOLDER_LIVEKIT_SECRET/deadbeefsecret/g' "$L/$f" > "$MATRIX_DIR/$f"
done
echo APIkey123 > "$MATRIX_DIR/livekit_api_key"; echo deadbeefsecret > "$MATRIX_DIR/livekit_api_secret"
cp -R "$MATRIX_DIR" "$T/orig"

LOG="$T/calls"; : > "$LOG"
TUW_VER=2.1.0 BREAK=0 COMPOSE_BAD=0

fake_curl() {
    local a url=""
    for a; do [[ $a == http*://* ]] && url=$a; done
    case $url in
        */_matrix/client/versions)
            if grep -q '^\[global\.livekit\]' "$MATRIX_DIR/tuwunel.toml" && (( ! BREAK )); then
                echo '{"unstable_features":{"org.matrix.msc4195.stable":true}}'
            else
                echo '{"unstable_features":{}}'
            fi ;;
        */.well-known/matrix/client) cat "$MATRIX_DIR/wellknown/matrix/client" ;;
        */_tuwunel/livekit/webhook) printf 401 ;;
    esac
    return 0
}

docker() {
    echo "docker $*" >> "$LOG"
    case "$1" in
        run) shift; while [[ $1 != curlimages/* ]]; do shift; done; shift; fake_curl "$@" ;;
        inspect) [[ $* == *livekit-jwt* && -f $T/jwt_gone ]] && return 1
                 case "$*" in
                     *'{{.Image}}'*) echo sha256:tuw ;;
                     *Networks*) echo "matrix_matrix_internal " ;;
                     *) echo "running restarts=0" ;;
                 esac ;;
        image) echo "$TUW_VER" ;;
        compose) [[ $* == *"config -q"* ]] && return "$COMPOSE_BAD"
                 [[ $* == *"config --services"* ]] && { awk '/^services:/{s=1;next} /^[^ ]/{s=0} s && /^  [^ #]/{sub(/:$/,"",$1); print $1}' "$MATRIX_DIR/docker-compose.yml"; return 0; }
                 [[ $* == *"up -d"*livekit-jwt* ]] && rm -f "$T/jwt_gone"; return 0 ;;
        rm) [[ $* == *livekit-jwt* ]] && touch "$T/jwt_gone"; return 0 ;;
        *) return 0 ;;
    esac
}
curl() { :; }
sleep() { :; }

# shellcheck source=../livekit-native.sh
source ./livekit-native.sh
check_root() { :; }
set +e
HEALTH_TIMEOUT=0

fail=0
ok() { if eval "$2"; then echo "ok   - $1"; else echo "FAIL - $1"; fail=1; fi; }
n=0
run() { n=$((n + 1)); STAMP=$(printf '%03d' $n); : > "$LOG"; (native_main "$@") > "$T/out" 2>&1; }
same() { cmp -s "$MATRIX_DIR/$1" "$T/orig/$1"; }
all_same() { local f; for f in tuwunel.toml livekit.yaml docker-compose.yml Caddyfile wellknown/matrix/client; do same "$f" || return 1; done; }
M=$MATRIX_DIR

run analyse; rc=$?
ok "analyse succeeds"                    '(( rc == 0 ))'
ok "analyse is read-only"                'all_same'
ok "analyse shows the tuwunel change"    'grep -q "^+\[global.livekit\]" "$T/out"'
ok "analyse masks the secret"            '! grep -q deadbeefsecret "$T/out" && grep -q "<api_secret>" "$T/out"'

TUW_VER=1.8.2; run apply --yes; rc=$?; TUW_VER=2.1.0
ok "old tuwunel is refused"              '(( rc == 1 )) && grep -q "too old" "$T/out" && all_same'

COMPOSE_BAD=1; run apply --yes; rc=$?; COMPOSE_BAD=0
ok "invalid compose result is refused"   '(( rc == 1 )) && all_same'

run apply --yes; rc=$?
ok "apply succeeds"                      '(( rc == 0 ))'
ok "toml: [global.livekit] with keys"    'grep -q "^api_key = \"APIkey123\"" $M/tuwunel.toml && grep -q "^api_secret = \"deadbeefsecret\"" $M/tuwunel.toml'
ok "toml: transport points at the SFU"   '! grep -q livekit_service_url $M/tuwunel.toml && (( $(grep -c "^url = \"wss://example.org/livekit-sfu\"" $M/tuwunel.toml) == 2 ))'
ok "toml: only one rtc transport"        '(( $(grep -c "rtc_transports\]\]" $M/tuwunel.toml) == 1 ))'
if python3 -c 'import tomllib' 2>/dev/null; then
ok "toml: still valid TOML"              'python3 -c "import sys,tomllib; c=tomllib.load(open(sys.argv[1],\"rb\")); assert c[\"global\"][\"livekit\"][\"url\"]==c[\"global\"][\"well_known\"][\"rtc_transports\"][0][\"url\"]" $M/tuwunel.toml'
fi
ok "livekit.yaml: webhook to tuwunel"    'grep -q "^webhook:" $M/livekit.yaml && grep -q "api_key: APIkey123" $M/livekit.yaml && grep -q "https://example.org/_tuwunel/livekit/webhook" $M/livekit.yaml'
ok "compose: livekit-jwt gone"           '! grep -qi "livekit-jwt\|jwt service" $M/docker-compose.yml'
ok "compose: tuwunel reaches the SFU"    'awk "/^  [^ #]/{c=\$1} c==\"tuwunel:\"" $M/docker-compose.yml | grep -q "\"example.org:host-gateway\""'
ok "compose: other services intact"      'grep -q "^  coturn:" $M/docker-compose.yml && grep -q "Coturn TURN/STUN" $M/docker-compose.yml && grep -q "^  livekit:" $M/docker-compose.yml'
ok "Caddyfile: /lk-jwt route gone"       '! grep -qi "lk-jwt\|jwt service" $M/Caddyfile && grep -q "handle_path /livekit-sfu" $M/Caddyfile'
ok "Caddyfile: braces balanced"          '(( $(tr -cd "{" < $M/Caddyfile | wc -c) == $(tr -cd "}" < $M/Caddyfile | wc -c) ))'
ok "well-known: rtc_foci gone, valid"    'jq -e "has(\"m.homeserver\") and (has(\"org.matrix.msc4143.rtc_foci\") | not)" $M/wellknown/matrix/client >/dev/null'
ok "container removed, tuwunel redeployed" 'grep -q "docker rm -f livekit-jwt" $LOG && grep -q "compose up -d --no-deps tuwunel$" $LOG && grep -q "restart tuwunel livekit" $LOG'
ok "caddy reloaded"                      'grep -q "caddy reload" $LOG'
ok "backup is private"                   '[[ $(stat -c %a $M/backups/livekit-native_* 2>/dev/null || stat -f %Lp $M/backups/livekit-native_*) == 700 ]]'

run apply --yes; rc=$?
ok "second apply changes nothing"        '(( rc == 0 )) && grep -q "nothing to do" "$T/out" && (( $(ls -1d $M/backups/livekit-native_* | wc -l) == 1 ))'

run revert; rc=$?
ok "revert restores every file"          '(( rc == 0 )) && all_same'
ok "revert brings lk-jwt back"           'grep -q "compose up -d --no-deps tuwunel livekit-jwt" $LOG'

# Older Caddyfiles: the webhook needs /_tuwunel/* routed to Tuwunel
oidc_only=$(sed 's|/_tuwunel/\*|/_tuwunel/oidc/*|' "$L/Caddyfile")
no_route=$(sed '/@oidc path/,/^	}$/d' "$L/Caddyfile")
out=$(t_caddy <<< "$oidc_only")
ok "caddy: widens a /_tuwunel/oidc/* matcher" 'grep -q "@oidc path /.well-known/openid-configuration /_tuwunel/\*$" <<< "$out" && ! grep -q "handle /_tuwunel" <<< "$out"'
out=$(t_caddy <<< "$no_route")
ok "caddy: adds a /_tuwunel/* block"     '(( $(grep -c "handle /_tuwunel/\* {" <<< "$out") == 1 )) && ! grep -q lk-jwt <<< "$out"'
ok "caddy: added block balanced"         '(( $(tr -cd "{" <<< "$out" | wc -c) == $(tr -cd "}" <<< "$out" | wc -c) ))'
out=$(t_caddy < "$L/Caddyfile")
ok "caddy: existing route left alone"    '! grep -q "handle /_tuwunel" <<< "$out" && grep -q "/_tuwunel/\*$" <<< "$out"'
printf '%s\n' "$no_route" > "$M/Caddyfile"; cp "$M/Caddyfile" "$T/orig/Caddyfile"
run analyse; rc=$?
ok "analyse proposes the missing route"  '(( rc == 0 )) && grep -q "the proposal adds it" "$T/out" && grep -q "^+	handle /_tuwunel/\*" "$T/out"'

BREAK=1; run apply --yes; rc=$?; BREAK=0
ok "failed verification exits 1"         '(( rc == 1 )) && grep -q "msc4195" "$T/out"'
ok "failed apply auto-reverts"           'all_same'

exit $fail
