#!/bin/bash
# Exercises update.sh (check / update / auto-rollback / rollback) against a fake
# docker CLI - no Docker daemon needed.   Run: bash tests/update.test.sh
set -u
cd "$(dirname "$0")/.."

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export MATRIX_DIR="$T/matrix"; mkdir -p "$MATRIX_DIR/backups"
printf 'server_name = "example.org"\nallow_registration = true\nregistration_token = "tok"\n' > "$MATRIX_DIR/tuwunel.toml"
for f in coturn.conf Caddyfile docker-compose.yml element-config.json livekit.yaml; do echo orig > "$MATRIX_DIR/$f"; done
for f in turn_shared_secret registration_token livekit_api_key livekit_api_secret; do echo s > "$MATRIX_DIR/$f"; done

ST="$T/state"; LOG="$T/calls"
SVCS="tuwunel caddy element livekit coturn"
reset_state() {
    : > "$ST"; : > "$LOG"
    for s in $SVCS; do echo "tag:img/$s:latest sha256:old$s" >> "$ST"; echo "ctr:$s sha256:old$s" >> "$ST"; done
    echo "ver:sha256:oldtuwunel v1.4.0" >> "$ST"; echo "ver:sha256:newtuwunel v1.5.0" >> "$ST"
}
get() { sed -n "s|^$1 ||p" "$ST" | tail -n 1; }
put() { echo "$1 $2" >> "$ST"; }
NEW_LOGS="" HEALTHY=1 PIN=0   # PIN: docker-compose.yml pins livekit to a version tag

want_ref() { [[ $1 == livekit ]] && (( PIN )) && echo "img/livekit:v1.14.0" || echo "img/$1:latest"; }

docker() {
    echo "docker $*" >> "$LOG"
    case "$1 $2" in
        "compose pull") put "tag:img/tuwunel:latest" sha256:newtuwunel   # only tuwunel has an update
                        (( PIN )) && put "tag:img/livekit:v1.14.0" sha256:lk1140; return 0 ;;
        "compose up")   for s in $SVCS; do put "ctr:$s" "$(get "tag:$(want_ref "$s")")"; done ;;
        "compose config") [[ ${3:-} == --services ]] && { printf '%s\n' $SVCS; return 0; }
                          echo "name: matrix"; echo "services:"   # canonical YAML, like compose prints it
                          for s in $SVCS; do printf '  %s:\n    depends_on:\n      tuwunel:\n        condition: service_started\n    image: %s\n' "$s" "$(want_ref "$s")"; done
                          echo "networks:"; echo "  matrix_internal:"; echo "    image: not-a-service"; return 0 ;;
        "compose "*)    ;;
        "image inspect")
            case "$4" in
                *version*) get "ver:$5" ;;
                *) get "tag:$5" ;;
            esac ;;
        "inspect --format")
            case "$3" in
                *Config.Image*) [[ -n $(get "ctr:$4") ]] && echo "img/$4:latest" ;;
                '{{.Image}}')   get "ctr:$4" ;;
                *RestartCount*) echo "running restarts=0" ;;
                *Mounts*Type*)  shift 3; for c; do echo "${c}_data"; done ;;
                *EXITED*)       echo "EXITED code=1" ;;
            esac ;;
        "tag "*) put "tag:$3" "$2" ;;
        "run --rm") [[ $* == *curlimages* ]] && { (( HEALTHY )); return; }   # HTTPS health check
            local a prev=""   # volume snapshot: create the tarball tar would write
            for a; do [[ $prev == czf ]] && touch "$BACKUP_DIR/${a#/b/}"; prev=$a; done ;;
        "logs matrix-probe-tuwunel-newtuwunel") echo "WARN Config parameter \"$NEW_LOGS\" is unknown, ignoring" ;;
        "logs "*) echo "ERROR could not reach network 12345" ;;   # baseline noise, same for old and new
        *) ;;
    esac
}
curl() { (( HEALTHY )); }
sleep() { :; }

# shellcheck source=../update.sh
source ./update.sh
check_root() { :; }
MIG_RC=0
run_migration() { echo "migration $(basename "$1") ${*:2}" >> "$LOG"; return $MIG_RC; }   # no real subprocess
set +e   # update.sh enables -e; the test checks exit codes itself
PROBE_SECS=0 HEALTH_TIMEOUT=0

fail=0
ok() { if eval "$2"; then echo "ok   - $1"; else echo "FAIL - $1"; fail=1; fi; }

# version-change level
ok "major v1.2.3=1"   '[[ $(major v1.2.3) == 1 ]]'
ok "major 0.3.1=3"    '[[ $(major 0.3.1) == 3 ]]'
ok "major latest=''"  '[[ -z $(major latest) ]]'

# check: flags an unknown config key, moves no tags
reset_state; NEW_LOGS=old_key
out=$( (main check) 2>&1 ); rc=$?
ok "check exits 1 on new config warning"  '(( rc == 1 ))'
ok "check reports the key"                '[[ $out == *old_key* ]]'
ok "check ignores baseline noise"         '[[ $out != *"could not reach"* ]]'
ok "check restores tuwunel tag"           '[[ $(get tag:img/tuwunel:latest) == sha256:oldtuwunel ]]'
ok "check shows the new image's log"      '[[ $out == *"| WARN Config parameter"* ]]'

# check with a version pinned in docker-compose.yml: compares against the pinned image
reset_state; PIN=1
out=$( (main check) 2>&1 )
ok "check follows compose ref"            '[[ $out == *"now uses img/livekit:v1.14.0"* ]]'
ok "check probes the pinned image"        '[[ $out == *"Probing livekit"* ]]'
ok "other services keep their own image"  '[[ $out != *"caddy: docker-compose.yml now uses"* ]]'
ok "probe inconclusive when old exits"    '[[ $out == *"livekit: probe inconclusive"* ]]'
reset_state
(main update --force) >/dev/null 2>&1; rc=$?
ok "update deploys the pinned image"      '(( rc == 0 )) && [[ $(get ctr:livekit) == sha256:lk1140 ]]'
PIN=0

# update without --force: aborts before touching containers
reset_state
(main update) >/dev/null 2>&1; rc=$?
ok "update aborts when flagged"           '(( rc == 1 ))'
ok "abort keeps old tuwunel container"    '[[ $(get ctr:tuwunel) == sha256:oldtuwunel ]]'
ok "abort restores tuwunel tag"           '[[ $(get tag:img/tuwunel:latest) == sha256:oldtuwunel ]]'
ok "abort did not stop tuwunel"           '! grep -q "docker stop tuwunel" "$LOG"'

# update --force, healthy: deploys, snapshots tuwunel volume with tuwunel stopped
reset_state; HEALTHY=1
(main update --force) >/dev/null 2>&1; rc=$?
ok "forced update succeeds"               '(( rc == 0 ))'
ok "tuwunel runs new image"               '[[ $(get ctr:tuwunel) == sha256:newtuwunel ]]'
ok "tuwunel stopped before snapshot"      'grep -nE "stop tuwunel|tuwunel_data:/v:ro" "$LOG" | head -1 | grep -q "stop tuwunel"'
ok "tuwunel volume snapshotted"           'grep -q "tuwunel_data:/v:ro" "$LOG"'
ok "rollback pin tag created"             'grep -q "tag sha256:oldtuwunel matrix-rollback/tuwunel:" "$LOG"'
ok "healthy update runs pqc-migrate auto" 'grep -q "migration pqc-migrate.sh auto" "$LOG"'
ok "no lk-jwt: livekit-native skipped"    '! grep -q "migration livekit-native.sh" "$LOG"'

# older installation still on lk-jwt-service: native first, then post-quantum
reset_state; cp "$MATRIX_DIR/docker-compose.yml" "$T/compose.orig"; printf 'services:\n  livekit-jwt:\n    image: x\n' > "$MATRIX_DIR/docker-compose.yml"
(main update --force) >/dev/null 2>&1; rc=$?
ok "lk-jwt: livekit-native apply --yes"   '(( rc == 0 )) && grep -q "migration livekit-native.sh apply --yes" "$LOG"'
ok "native before post-quantum"           'grep -n "migration" "$LOG" | head -1 | grep -q livekit-native'
cp "$T/compose.orig" "$MATRIX_DIR/docker-compose.yml"

reset_state; MIG_RC=1
(main update --force) >/dev/null 2>&1; rc=$?
ok "failed migration keeps the update"    '(( rc == 0 )) && [[ $(get ctr:tuwunel) == sha256:newtuwunel ]]'
MIG_RC=0

reset_state
(main update --force --no-migrate) >/dev/null 2>&1; rc=$?
ok "--no-migrate skips migrations"        '(( rc == 0 )) && ! grep -q "migration" "$LOG"'

# update --force, unhealthy: rolls back images, configs and volumes
reset_state; HEALTHY=0
(main update --force) >/dev/null 2>&1; rc=$?
ok "failed update exits 1"                '(( rc == 1 ))'
ok "auto-rollback restores old image"     '[[ $(get ctr:tuwunel) == sha256:oldtuwunel ]]'
ok "auto-rollback restores volume"        'grep -q "tuwunel_data:/v -v" "$LOG"'
ok "no migration after a failed update"   '! grep -q "migration" "$LOG"'

# manual rollback of the newest backup restores a changed config file
reset_state; HEALTHY=1
(main update --force) >/dev/null 2>&1
echo changed > "$MATRIX_DIR/Caddyfile"
(main rollback --yes) >/dev/null 2>&1; rc=$?
ok "manual rollback succeeds"             '(( rc == 0 ))'
ok "manual rollback restores image"       '[[ $(get ctr:tuwunel) == sha256:oldtuwunel ]]'
ok "manual rollback restores config"      '[[ $(cat "$MATRIX_DIR/Caddyfile") == orig ]]'

# coturn repair for older installations (runs inside update_configurations)
C="$T/coturn"; mkdir -p "$C"
printf 'services:\n  coturn:\n    image: coturn/coturn:latest\n    container_name: coturn\n    restart: unless-stopped\n  caddy:\n    container_name: caddy\n' > "$C/docker-compose.yml"
printf 'tls-listening-port=5349\nexternal-ip=192.0.2.1\nexternal-ip=2001:db8::1\n# Allow TURN over TCP\ntcp-proxy-port=3478\nno-tlsv1\nno-tlsv1_1\nno-tlsv1_2\nno-cli\nno-stun\n' > "$C/coturn.conf"
(MATRIX_DIR=$C; fix_coturn; fix_coturn) >/dev/null 2>&1
ok "coturn: user 0:0 added once"          '(( $(grep -c "^    user: \"0:0\"" "$C/docker-compose.yml") == 1 ))'
ok "coturn: user only on coturn"          'awk "/^  caddy:/{f=1} f&&/user:/{exit 1}" "$C/docker-compose.yml"'
ok "coturn: tcp-proxy-port removed"       '! grep -qE "tcp-proxy-port|Allow TURN over TCP" "$C/coturn.conf"'
ok "coturn: obsolete options removed"     '! grep -qE "^no-tlsv1(_1)?$" "$C/coturn.conf" && grep -q "^no-tlsv1_2$" "$C/coturn.conf"'
ok "coturn: first external-ip kept, no-cli removed" '[[ $(grep "^external-ip=" "$C/coturn.conf") == external-ip=192.0.2.1 ]] && ! grep -q "^no-cli" "$C/coturn.conf" && grep -q "^no-stun$" "$C/coturn.conf"'
ok "coturn: proc-user added once"         '(( $(grep -c "^proc-user=nobody" "$C/coturn.conf") == 1 ))'
ok "repo configs need no repair"          'cp docker-compose.yml coturn.conf "$C/" && (MATRIX_DIR=$C; fix_coturn) >/dev/null 2>&1 && cmp -s coturn.conf "$C/coturn.conf" && cmp -s docker-compose.yml "$C/docker-compose.yml"'

# TLS_CA_FILE: the TLS client trusts a private CA (CI); unset adds nothing
: > "$LOG"; (unset TLS_CA_FILE; tls_curl -s https://x) >/dev/null 2>&1   # CI sets it globally
ok "tls_curl: no CA mount by default"     '! grep -q tls-ca "$LOG"'
: > "$LOG"; TLS_CA_FILE=/ca.pem tls_curl -s https://x >/dev/null 2>&1
ok "tls_curl: TLS_CA_FILE is mounted"     'grep -q -- "-v /ca.pem:/tls-ca.crt:ro -e CURL_CA_BUNDLE=/tls-ca.crt --network host curlimages" "$LOG"'

# a crash-looping lk-jwt-service must not roll back the update that migrates it away
broken_jwt() { docker() { [[ $1 == inspect ]] && echo "restarting restarts=5"; return 0; }; curl() { :; }; tls_curl() { :; }; }
ok "health: livekit-jwt ignored while migrating"  '(broken_jwt; SERVICES=(livekit-jwt); MIGRATE=1; [[ -z $(health_problems x) ]])'
ok "health: livekit-jwt counts with --no-migrate" '(broken_jwt; SERVICES=(livekit-jwt); MIGRATE=0; [[ -n $(health_problems x) ]])'

exit $fail
