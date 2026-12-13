#!/bin/bash
# Exercises pqc-migrate.sh against the repo's real config files and a fake
# docker CLI whose TLS client behaves according to the edited config.
#   Run: bash tests/pqc-migrate.test.sh
set -u
cd "$(dirname "$0")/.."

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export MATRIX_DIR="$T/matrix"; mkdir -p "$MATRIX_DIR/backups/20260101_000000" "$MATRIX_DIR/wellknown/matrix"
# an installation from before post-quantum became the default (tests/fixtures/pre-pq)
for f in Caddyfile tuwunel.toml coturn.conf wellknown/matrix/server; do
    sed 's/YOUR_DOMAIN/example.org/g' "tests/fixtures/pre-pq/$f" > "$MATRIX_DIR/$f"
done
touch "$MATRIX_DIR/backups/20260101_000000/images"   # an update.sh backup, must not be picked by revert
cp -R "$MATRIX_DIR" "$T/orig"

LOG="$T/calls"; : > "$LOG"
BREAK_8448=0
BREAK_NATIVE=0   # the Tuwunel -> LiveKit path through :443 fails after enforcing
VIA_TUWUNEL=0

# Groups Caddy can select: X25519MLKEM768 plus classical; never pure ML-KEM or the SecP hybrids
caddy_group() {
    local c=$1 strict=$2
    [[ -z $c ]] && return 0
    [[ $c == *X25519MLKEM768* ]] && return 0
    (( ! strict )) && [[ $c == *X25519* || $c == *P-256* ]]
}

# Fake TLS client: handshake result follows what Caddyfile / coturn.conf now say.
fake_curl() {
    local a url="" curves="" max="" out=0 noalpn=0 port strict tls13cot
    for a; do
        case $a in https://*) url=$a ;; esac
        [[ ${prev:-} == --curves ]] && curves=$a
        [[ ${prev:-} == --tls-max ]] && max=$a
        [[ $a == -o ]] && out=1
        [[ $a == --no-alpn ]] && noalpn=1
        prev=$a
    done
    port=${url#https://example.org}; port=${port%%/*}; port=${port#:}; port=${port:-443}
    grep -q "import tls_pq_strict" "$MATRIX_DIR/Caddyfile" && strict=1 || strict=0
    grep -q "^no-tlsv1_2" "$MATRIX_DIR/coturn.conf" && tls13cot=1 || tls13cot=0
    case $port in
        443)
            caddy_group "$curves" "$strict" || return 35
            (( strict )) && [[ $max == 1.2 ]] && return 35
            (( strict && VIA_TUWUNEL && BREAK_NATIVE )) && return 35
            echo "* SSL connection using TLSv1.3 / TLS_AES_128_GCM_SHA256 / ${curves:-X25519MLKEM768} / id-ecPublicKey" >&2
            [[ $url == */.well-known/matrix/server ]] && (( ! out )) && cat "$MATRIX_DIR/wellknown/matrix/server"
            return 0 ;;
        8448|8443)
            (( BREAK_8448 )) && return 35
            caddy_group "$curves" 0 || return 35
            (( strict )) && [[ $max == 1.2 ]] && return 35
            echo "* SSL connection using TLSv1.3 / TLS_AES_128_GCM_SHA256 / ${curves:-X25519MLKEM768}" >&2
            return 0 ;;
        5349)
            (( noalpn )) || return 35   # coturn answers curl's HTTP ALPN with no_application_protocol
            (( tls13cot )) && [[ $max == 1.2 ]] && return 35
            echo "* SSL connection using TLSv1.3 / TLS_AES_256_GCM_SHA384 / X25519" >&2
            return 52 ;;   # TLS fine, TURN is not HTTP
    esac
}

docker() {
    echo "docker $*" >> "$LOG"
    case "$1" in
        run) shift; VIA_TUWUNEL=0
             while [[ $1 != curlimages/* ]]; do [[ $1 == --add-host ]] && VIA_TUWUNEL=1; shift; done
             shift; fake_curl "$@" ;;
        exec) [[ $* == *"caddy version"* ]] && echo "v2.10.2 h1:x" ; return 0 ;;
        inspect) echo "running restarts=0" ;;
        *) return 0 ;;
    esac
}
curl() { :; }
sleep() { :; }
SRV=""   # what dig returns for _matrix-fed._tcp.example.org
dig() { [[ -n $SRV ]] && echo "$SRV"; return 0; }

# shellcheck source=../pqc-migrate.sh
source ./pqc-migrate.sh
check_root() { :; }
set +e
HEALTH_TIMEOUT=0

fail=0
ok() { if eval "$2"; then echo "ok   - $1"; else echo "FAIL - $1"; fail=1; fi; }
n=0
run() { n=$((n + 1)); STAMP=$(printf '%03d' $n); (pqc_main "$@") > "$T/out" 2>&1; }   # one stamp per run, like separate processes
same() { cmp -s "$MATRIX_DIR/$1" "$T/orig/$1"; }

run status; rc=$?
ok "status runs"                         '(( rc == 0 ))'
ok "status shows hybrid default"         'grep -q "X25519MLKEM768" "$T/out"'
ok "status: hybrid accepted on 443"      'grep -m1 -E "^ +X25519MLKEM768 +accepted" "$T/out" | grep -q .'
ok "status: pure ML-KEM refused"         'grep -m1 -E "^ +MLKEM768 +refused" "$T/out" | grep -q .'
ok "status: SecP hybrid refused"         'grep -m1 -E "^ +SecP256r1MLKEM768 +refused" "$T/out" | grep -q .'
ok "status: native paths shown"          'grep -q "Tuwunel -> LiveKit API: *accepted" "$T/out"'

run enforce; rc=$?
ok "enforce refused before federation"   '(( rc == 1 ))'
ok "Caddyfile untouched"                 'same Caddyfile'

run federation; rc=$?
ok "federation step succeeds"            '(( rc == 0 ))'
ok "well-known -> :8448"                 'grep -q "\"example.org:8448\"" "$MATRIX_DIR/wellknown/matrix/server"'
ok "tuwunel well_known.server -> :8448"  'grep -q "^server = \"example.org:8448\"" "$MATRIX_DIR/tuwunel.toml"'
ok "server_name unchanged"               'grep -q "^server_name = \"example.org\"$" "$MATRIX_DIR/tuwunel.toml"'
ok "tuwunel restarted"                   'grep -q "docker restart tuwunel" "$LOG"'
cp "$MATRIX_DIR/tuwunel.toml" "$T/after_fed.toml"

run enforce; rc=$?
ok "enforce waits 48h"                   '(( rc == 1 )) && grep -q "Wait 48h more" "$T/out"'

run auto; rc=$?
ok "auto waits too, without failing"     '(( rc == 0 )) && grep -q "enforce runs on an update after 48h" "$T/out" && same Caddyfile'

run enforce --now; rc=$?
ok "enforce --now succeeds"              '(( rc == 0 ))'
ok "443 imports strict snippet once"     '(( $(grep -c "import tls_pq_strict" "$MATRIX_DIR/Caddyfile") == 1 ))'
ok "snippet defined before use"          'awk "/^\\(tls_pq_strict\\)/{d=NR} /import tls_pq_strict/{u=NR} END{exit !(d && d<u)}" "$MATRIX_DIR/Caddyfile"'
ok "snippet pins x25519mlkem768"         'grep -q "curves x25519mlkem768" "$MATRIX_DIR/Caddyfile"'
ok "8448 block gets tls1.3"              'awk "/^example.org:8448 \\{/{f=1} f&&/protocols tls1.3/{print; exit}" "$MATRIX_DIR/Caddyfile" | grep -q .'
ok "coturn TLS 1.3 only"                 'grep -q "^no-tlsv1_2" "$MATRIX_DIR/coturn.conf"'
ok "no removed coturn options"           '! grep -qE "^no-tlsv1(_1)?$" "$MATRIX_DIR/coturn.conf"'
ok "TURNS probed without ALPN"           'grep -q -- "--no-alpn.*:5349" "$LOG"'
ok "caddy reloaded, not recreated"       'grep -q "caddy reload" "$LOG" && ! grep -q "compose up" "$LOG"'
ok "native path probed via host-gateway" 'grep -q -- "--add-host example.org:host-gateway.*/livekit-sfu/" "$LOG"'
ok "native paths checked PQ-only"        'grep -q "Tuwunel -> LiveKit API (/livekit-sfu, X25519:P-256)" "$T/out" && grep -q "LiveKit -> Tuwunel webhook" "$T/out"'
enforced=$(cat "$MATRIX_DIR/Caddyfile")

run enforce --now; rc=$?
ok "enforce is idempotent"               '(( rc == 0 )) && [[ $(cat "$MATRIX_DIR/Caddyfile") == "$enforced" ]]'
ok "coturn lines not duplicated"         '(( $(grep -c "^no-tlsv1_2" "$MATRIX_DIR/coturn.conf") == 1 ))'
ok "re-run makes no backup"              '(( $(ls -1d "$MATRIX_DIR"/backups/pqc_*/ | wc -l) == 2 ))'

run revert; rc=$?   # newest pqc backup = state before enforce
ok "revert succeeds"                     '(( rc == 0 ))'
ok "revert restores Caddyfile"           'same Caddyfile'
ok "revert restores coturn.conf"         'same coturn.conf'
ok "federation kept on :8448"            'cmp -s "$MATRIX_DIR/tuwunel.toml" "$T/after_fed.toml"'

BREAK_8448=1
run enforce --now; rc=$?
ok "failed verification exits 1"         '(( rc == 1 ))'
ok "failed enforce auto-reverts"         'same Caddyfile && same coturn.conf'
BREAK_8448=0

BREAK_NATIVE=1
run enforce --now; rc=$?
ok "broken native path reverts enforce"  '(( rc == 1 )) && same Caddyfile && same coturn.conf && grep -q "Tuwunel -> LiveKit API" "$T/out"'
BREAK_NATIVE=0

# changes made after the federation backup (e.g. livekit-native.sh) must survive its revert
echo "# added after the backup" >> "$MATRIX_DIR/tuwunel.toml"
echo "# added after the backup" >> "$MATRIX_DIR/Caddyfile"
run revert "$(ls -1d "$MATRIX_DIR"/backups/pqc_*/ | sort | head -n 1)"; rc=$?
ok "old backup keeps later changes"      '(( rc == 0 )) && tail -n1 "$MATRIX_DIR/tuwunel.toml" | grep -q "after the backup" && tail -n1 "$MATRIX_DIR/Caddyfile" | grep -q "after the backup"'
ok "old backup restores server line"     'grep -q "^server = \"example.org:443\"" "$MATRIX_DIR/tuwunel.toml"'
sed -i.bak '$d' "$MATRIX_DIR/tuwunel.toml" "$MATRIX_DIR/Caddyfile"; rm -f "$MATRIX_DIR"/*.bak

run revert "$(ls -1d "$MATRIX_DIR"/backups/pqc_*/ | sort | head -n 1)"; rc=$?
ok "revert federation step"              '(( rc == 0 )) && same tuwunel.toml && same wellknown/matrix/server'
ok "marker removed"                      '[[ ! -f $MATRIX_DIR/.pqc-federation-moved ]]'

# a server whose federation site block is on another port (caddy_federation_port)
sed -i.bak 's/^example\.org:8448 {$/example.org:8443 {/' "$MATRIX_DIR/Caddyfile"; rm -f "$MATRIX_DIR/Caddyfile.bak"
run federation; rc=$?
ok "federation port read from Caddyfile" '(( rc == 0 )) && grep -q "\"example.org:8443\"" "$MATRIX_DIR/wellknown/matrix/server" && grep -q "^server = \"example.org:8443\"" "$MATRIX_DIR/tuwunel.toml"'
run enforce --now; rc=$?
ok "8443 without SRV: enforce refused"   '(( rc == 1 )) && grep -q "_matrix-fed._tcp.example.org. 3600 IN SRV 10 0 8443" "$T/out" && ! grep -q tls_pq_strict "$MATRIX_DIR/Caddyfile"'
SRV="10 0 8443 example.org."
run enforce --now; rc=$?
ok "enforce uses that port"              '(( rc == 0 )) && awk "/^example.org:8443 \\{/{f=1} f&&/protocols tls1.3/{print; exit}" "$MATRIX_DIR/Caddyfile" | grep -q .'


# manual revert: auto (update.sh) must leave post-quantum off afterwards
run revert; rc=$?
ok "revert writes the opt-out marker"    '(( rc == 0 )) && [[ -f $MATRIX_DIR/.pqc-reverted ]]'
run auto; rc=$?
ok "auto respects a manual revert"       '(( rc == 0 )) && grep -q "reverted manually" "$T/out" && ! grep -q tls_pq_strict "$MATRIX_DIR/Caddyfile"'
run enforce --now; rc=$?
ok "explicit enforce clears the marker"  '(( rc == 0 )) && [[ ! -f $MATRIX_DIR/.pqc-reverted ]]'
SRV=""

# a new installation from the repo's configs is post-quantum already
rm -rf "$MATRIX_DIR"; mkdir -p "$MATRIX_DIR/wellknown/matrix"
for f in Caddyfile tuwunel.toml coturn.conf wellknown/matrix/server; do
    sed 's/YOUR_DOMAIN/example.org/g' "$f" > "$MATRIX_DIR/$f"
done
rm -rf "$T/orig"; cp -R "$MATRIX_DIR" "$T/orig"
run auto; rc=$?
ok "new install: auto has nothing to do" '(( rc == 0 )) && grep -q "Post-quantum TLS is active" "$T/out" && same Caddyfile && same coturn.conf'
ok "new install: federation on 8448"     'grep -q "\"example.org:8448\"" "$MATRIX_DIR/wellknown/matrix/server"'
run enforce; rc=$?
ok "new install: enforce already done"   '(( rc == 0 )) && grep -q "Already enforced" "$T/out"'
ok "default snippet is stripped exactly" '[[ -z $(strip_pq_caddy < "$MATRIX_DIR/Caddyfile" | grep -E "tls_pq_strict|protocols tls1.3|pqc-migrate") ]]'

exit $fail
