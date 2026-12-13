#!/bin/bash

################################################################################
# Post-quantum TLS migration for the Matrix stack
#
# New installations start post-quantum (the repo's Caddyfile, coturn.conf and
# well-known already contain what this script adds). This script moves an older
# installation there; update.sh runs `auto` after every successful update.
#
#   sudo ./pqc-migrate.sh status        show which key exchanges each TLS port accepts (read-only)
#   sudo ./pqc-migrate.sh auto          run the next pending step (federation, or enforce once
#                                       48h have passed); does nothing after a manual revert
#   sudo ./pqc-migrate.sh federation    step 1: point federation (m.server) at the federation port,
#                                       then wait ~48h for remote servers' caches
#   sudo ./pqc-migrate.sh enforce       step 2: port 443 = TLS 1.3 + hybrid X25519MLKEM768 only;
#                                       federation port and coturn TURNS = TLS 1.3 (classical groups kept
#                                       so every federating server can still connect)
#   sudo ./pqc-migrate.sh revert [DIR]  undo the newest (or given) step; `auto` then leaves
#                                       post-quantum off until you run federation/enforce yourself
# Flags:
#   --now   enforce without waiting 48h after the federation step
#
# Each step backs up the files it edits, verifies the result from a client's
# point of view and reverts automatically if verification fails.
#
# Key exchange, as far as the software allows (status probes the live server):
#   hybrid PQ   X25519MLKEM768 is the only post-quantum group Caddy can select.
#               Go 1.26 also has SecP256r1MLKEM768 / SecP384r1MLKEM1024, but
#               Caddy's `curves` does not accept them.
#   pure PQ     MLKEM768 / MLKEM1024 alone: not possible - Go crypto/tls has no
#               such group, and no browser or Element client offers one.
# Native MatrixRTC sends server-to-server traffic through :443 as well:
# Tuwunel -> LiveKit API (rustls + aws-lc-rs, prefers X25519MLKEM768) and
# LiveKit -> Tuwunel webhook (Go >= 1.24, X25519MLKEM768 by default).
# enforce checks both paths before and after the switch.
################################################################################

# shellcheck source=update.sh
source "$(dirname "${BASH_SOURCE[0]}")/update.sh"   # logging, check_root, health_check, tls_curl

FED_PORT=""               # read from the Caddyfile's "DOMAIN:<port> {" site block (8448 by default)
WAIT_HOURS=48            # remote servers cache /.well-known/matrix/server for up to 48h
MARKER_NAME=".pqc-federation-moved"
REVERTED_NAME=".pqc-reverted"   # written by a manual revert, so `auto` (update.sh) leaves PQ off
PQC_FILES=(Caddyfile tuwunel.toml coturn.conf wellknown/matrix/server)
# Groups status probes (OpenSSL 3.5 names): hybrids, pure ML-KEM, classical
KEX_GROUPS=(X25519MLKEM768 SecP256r1MLKEM768 SecP384r1MLKEM1024 MLKEM768 MLKEM1024 X25519)
NOW=0
FAILS=0

# Rewrites a file in place (same inode), so single-file bind mounts see the
# change without recreating the container. Usage: rewrite <file> <filter cmd...>
rewrite() {
    local f=$1 new
    shift
    new=$("$@" < "$f") || return 1
    printf '%s\n' "$new" > "$f"
}

backup_pqc_files() {
    BACKUP_DIR="$MATRIX_DIR/backups/pqc_$STAMP"
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"
    local f
    for f in "${PQC_FILES[@]}" "$MARKER_NAME"; do
        if [[ -f $MATRIX_DIR/$f ]]; then
            mkdir -p "$BACKUP_DIR/$(dirname "$f")"
            cp -p "$MATRIX_DIR/$f" "$BACKUP_DIR/$f"
        fi
    done
    log_info "Backed up files to $BACKUP_DIR"
}

# Caddy re-reads its config without dropping connections; the other services
# only read theirs at start-up.
apply_live() {
    docker exec caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null || return 1
    if (( $# )); then docker restart "$@" >/dev/null; fi
}

# Removes exactly what step_enforce adds to the Caddyfile.
strip_pq_caddy() {
    awk '
        /^# Post-quantum only: / { skip = 1; next }
        skip == 1 { if ($0 == "}") skip = 2; next }
        skip == 2 { skip = 0; if ($0 == "") next }
        $0 == "\timport tls_pq_strict" { next }
        /^\t# TLS 1\.3 only; .*\(pqc-migrate\.sh\)$/ { drop = 3; next }
        drop > 0 { drop--; next }
        { print }'
}

# Files only this script edits come back whole. In the shared ones
# (tuwunel.toml, Caddyfile - also edited by livekit-native.sh, setup and OIDC)
# only this script's own edits are undone, so a backup from before the native
# MatrixRTC migration cannot bring back the lk-jwt-service config.
revert_files() {
    local dir=$1 f line
    log_warn "Undoing pqc-migrate changes back to $dir..."
    for f in wellknown/matrix/server coturn.conf; do
        if [[ -f $dir/$f ]]; then cat "$dir/$f" > "$MATRIX_DIR/$f"; fi
    done
    line=$(grep -m1 -E '^server *=' "$dir/tuwunel.toml" 2>/dev/null || true)
    if [[ -n $line ]]; then
        rewrite "$MATRIX_DIR/tuwunel.toml" awk -v l="$line" '/^server *=/ { print l; next } { print }'
    fi
    rewrite "$MATRIX_DIR/Caddyfile" strip_pq_caddy
    if [[ -f $dir/$MARKER_NAME ]]; then
        cp -p "$dir/$MARKER_NAME" "$MATRIX_DIR/$MARKER_NAME"
    else
        rm -f "$MATRIX_DIR/$MARKER_NAME"
    fi
    apply_live tuwunel coturn
    log_info "✓ Reverted"
}

################################################################################
# TLS probes (run through tls_curl: OpenSSL >= 3.5 on the client side)
################################################################################

# probe_with <runner> <port> <path> [curl args]: prints "<curl exit> <TLS version / cipher / group / sig>"
probe_with() {
    local run=$1 port=$2 path=$3 out rc=0
    shift 3
    out=$("$run" -sv -o /dev/null -m 10 "$@" "https://$DOMAIN:$port$path" 2>&1) || rc=$?
    echo "$rc $(sed -n 's/.*SSL connection using //p' <<< "$out" | head -n 1)"
}

# probe_tls <port> <path> [curl args]: from the host straight to the local port
probe_tls() { probe_with tls_curl "$1" "$2" --resolve "$DOMAIN:$1:127.0.0.1" "${@:3}"; }

# curl the way Tuwunel reaches LiveKit: its Docker network, DOMAIN -> host-gateway
from_tuwunel() {
    local net
    net=$(docker inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' tuwunel 2>/dev/null | awk '{print $1}' || true)
    docker run --rm --network "${net:-bridge}" --add-host "$DOMAIN:host-gateway" "$TLS_CLIENT_IMAGE" "$@"
}

native_rtc() { grep -q '^\[global\.livekit\]' "$MATRIX_DIR/tuwunel.toml"; }

# The two server-to-server paths of native MatrixRTC over :443.
# want: ok (handshake must succeed) or refused
check_native_paths() {
    local curves=$1 want=$2
    native_rtc || return 0
    expect "Tuwunel -> LiveKit API (/livekit-sfu, $curves)" "$want" \
        "$(probe_with from_tuwunel 443 /livekit-sfu/ --curves "$curves")"
    # LiveKit runs on the host network and resolves DOMAIN through DNS (hairpin)
    expect "LiveKit -> Tuwunel webhook (public DNS, $curves)" "$want" \
        "$(probe_with tls_curl 443 /_tuwunel/livekit/webhook -X POST --curves "$curves")"
}

# expect <description> <hybrid|ok|tls-ok|refused> <probe_tls output>
expect() {
    local what=$1 want=$2 rc=${3%% *} info=${3#* } pass=1
    case $want in
        hybrid)  [[ $rc == 0 && $info == *X25519MLKEM768* ]] || pass=0 ;;
        ok)      [[ $rc == 0 ]] || pass=0 ;;
        tls-ok)  [[ $rc != 35 && $rc != 28 && $rc != 7 ]] || pass=0 ;;   # handshake done; TURN is not HTTP
        refused) [[ $rc == 35 ]] || pass=0 ;;                              # 35 = TLS handshake failed
    esac
    if (( pass )); then
        log_info "  ✓ $what${info:+ ($info)}"
    else
        log_error "  ✗ $what (curl exit $rc${info:+, $info})"
        FAILS=$((FAILS + 1))
    fi
}

well_known_target() {
    tls_curl -sf -m 10 --resolve "$DOMAIN:443:127.0.0.1" "https://$DOMAIN/.well-known/matrix/server" 2>/dev/null \
        | sed -n 's/.*"m.server" *: *"\([^"]*\)".*/\1/p' || true
}

accepted() {
    case ${1%% *} in
        35) echo "refused" ;;
        59) echo "unknown to client" ;;   # curl's OpenSSL lacks the group
        7|28) echo "unreachable" ;;
        *) echo "accepted" ;;
    esac
}

status() {
    local port path alpn r
    log_info "Caddy: $(docker exec caddy caddy version 2>/dev/null | cut -d' ' -f1)   (hybrid by default since v2.10)"
    log_info "Federation (m.server): $(well_known_target)"
    if [[ -f $MATRIX_DIR/$MARKER_NAME ]]; then
        log_info "Federation moved $(( ($(date +%s) - $(cat "$MATRIX_DIR/$MARKER_NAME")) / 3600 ))h ago"
    fi
    for port in 443 "$FED_PORT" 5349; do
        path=/_matrix/client/versions alpn=""
        [[ $port == 5349 ]] && path=/ alpn=--no-alpn   # coturn rejects curl's HTTP ALPN
        r=$(probe_tls "$port" "$path" ${alpn:+"$alpn"})
        echo "  :$port  default: ${r#* }"
        for g in "${KEX_GROUPS[@]}"; do
            printf '         %-20s %s\n' "$g" "$(accepted "$(probe_tls "$port" "$path" ${alpn:+"$alpn"} --curves "$g")")"
        done
        printf '         %-20s %s\n' "TLS 1.2" "$(accepted "$(probe_tls "$port" "$path" ${alpn:+"$alpn"} --tls-max 1.2)")"
    done
    echo "  Pure ML-KEM (MLKEM768/1024) cannot be enabled: Go crypto/tls (Caddy) has no such group."
    if native_rtc; then
        echo "  Native MatrixRTC paths over :443:"
        r=$(probe_with from_tuwunel 443 /livekit-sfu/)
        echo "         Tuwunel -> LiveKit API:   $(accepted "$r") ${r#* }"
        r=$(probe_with tls_curl 443 /_tuwunel/livekit/webhook -X POST)
        echo "         LiveKit -> webhook:       $(accepted "$r") ${r#* }"
    fi
}

################################################################################
# Step 1: federation to the federation port
################################################################################

federation_on_fed_port() {
    grep -qE "^server *= *\"[^\"]*:$FED_PORT\"" "$MATRIX_DIR/tuwunel.toml" \
        && grep -q ":$FED_PORT\"" "$MATRIX_DIR/wellknown/matrix/server"
}

step_federation() {
    rm -f "$MATRIX_DIR/$REVERTED_NAME"
    if federation_on_fed_port; then
        log_info "Federation already points at :$FED_PORT - nothing to do"
        return 0
    fi
    backup_pqc_files
    rewrite "$MATRIX_DIR/wellknown/matrix/server" \
        sed -E "s/(\"m\\.server\" *: *\"[^\":]+)(:[0-9]+)?\"/\\1:$FED_PORT\"/"
    rewrite "$MATRIX_DIR/tuwunel.toml" \
        sed -E "s/^(server *= *\"[^\":]+)(:[0-9]+)?\"/\\1:$FED_PORT\"/"
    date +%s > "$MATRIX_DIR/$MARKER_NAME"
    log_info "✓ m.server -> $DOMAIN:$FED_PORT (wellknown/matrix/server, tuwunel.toml)"

    apply_live tuwunel || { revert_files "$BACKUP_DIR"; exit 1; }

    log_info "Verifying..."
    [[ $(well_known_target) == "$DOMAIN:$FED_PORT" ]] \
        && log_info "  ✓ /.well-known/matrix/server announces :$FED_PORT" \
        || { log_error "  ✗ /.well-known/matrix/server does not announce :$FED_PORT"; FAILS=$((FAILS + 1)); }
    expect "federation API on :$FED_PORT" ok "$(probe_tls "$FED_PORT" /_matrix/federation/v1/version)"
    health_check || FAILS=$((FAILS + 1))

    if (( FAILS )); then
        revert_files "$BACKUP_DIR"
        exit 1
    fi
    log_info "Done. Wait ${WAIT_HOURS}h for remote servers to pick this up, then run: sudo $0 enforce"
}

################################################################################
# Step 2: enforce TLS 1.3 everywhere, hybrid PQ key exchange on :443
################################################################################

# After enforce, servers without PQ cannot read /.well-known/matrix/server on :443
# and fall back to SRV, then to port 8448. Any other federation port needs an SRV record.
fed_port_discoverable() {
    local srv
    [[ $FED_PORT == 8448 ]] && return 0
    if command -v dig >/dev/null; then
        srv=$(dig +short SRV "_matrix-fed._tcp.$DOMAIN" 2>/dev/null || true)
    elif command -v host >/dev/null; then
        srv=$(host -t SRV "_matrix-fed._tcp.$DOMAIN" 2>/dev/null || true)
    else
        log_error "Federation is on :$FED_PORT, and neither dig nor host is installed to check its SRV record."
        return 1
    fi
    if grep -qE "[[:space:]]$FED_PORT[[:space:]]+$DOMAIN\.?$" <<< "$srv"; then
        log_info "  ✓ SRV _matrix-fed._tcp.$DOMAIN -> :$FED_PORT"
        return 0
    fi
    log_error "Federation is on :$FED_PORT, not 8448, and there is no SRV record for it. Servers without"
    log_error "post-quantum TLS would fall back to :8448 and lose federation. Add at your DNS provider:"
    log_error "  _matrix-fed._tcp.$DOMAIN. 3600 IN SRV 10 0 $FED_PORT $DOMAIN."
    return 1
}

pq_enforced() { grep -q "tls_pq_strict" "$MATRIX_DIR/Caddyfile" && grep -q "^no-tlsv1_2" "$MATRIX_DIR/coturn.conf"; }

# The next pending step; used by update.sh after every successful update.
step_auto() {
    local age
    if [[ -f $MATRIX_DIR/$REVERTED_NAME ]]; then
        log_warn "Post-quantum TLS was reverted manually - leaving it off."
        log_warn "Turn it back on with: sudo $0 enforce"
        return 0
    fi
    if ! federation_on_fed_port; then
        step_federation
    elif pq_enforced; then
        log_info "Post-quantum TLS is active - nothing to do"
    elif [[ -f $MATRIX_DIR/$MARKER_NAME ]] \
        && age=$(( ($(date +%s) - $(cat "$MATRIX_DIR/$MARKER_NAME")) / 3600 )) && (( age < WAIT_HOURS )); then
        log_info "Federation moved ${age}h ago; enforce runs on an update after $((WAIT_HOURS - age))h more"
    else
        step_enforce
    fi
}

step_enforce() {
    local age
    rm -f "$MATRIX_DIR/$REVERTED_NAME"
    if ! federation_on_fed_port; then
        log_error "Federation still uses :443 - enforcing would cut off servers without PQ support."
        log_error "Run 'sudo $0 federation' first."
        exit 1
    fi
    if [[ -f $MATRIX_DIR/$MARKER_NAME ]] && (( ! NOW )); then
        age=$(( ($(date +%s) - $(cat "$MATRIX_DIR/$MARKER_NAME")) / 3600 ))
        if (( age < WAIT_HOURS )); then
            log_error "Federation moved ${age}h ago; remote caches may still point at :443."
            log_error "Wait $((WAIT_HOURS - age))h more, or pass --now."
            exit 1
        fi
    fi

    if pq_enforced; then
        log_info "Already enforced - nothing to do ('$0 status' shows the live result)"
        return 0
    fi

    fed_port_discoverable || exit 1
    log_info "Pre-check: does :443 already negotiate X25519MLKEM768?"
    expect "hybrid key exchange on :443" hybrid "$(probe_tls 443 /_matrix/client/versions --curves X25519MLKEM768)"
    if (( FAILS )); then
        log_error "Caddy does not negotiate X25519MLKEM768 (needs v2.10+) - enforcing would lock everyone out."
        exit 1
    fi
    check_native_paths X25519MLKEM768 ok
    if (( FAILS )); then
        log_error "A native MatrixRTC path fails even before enforcing - fix it first (livekit-native.sh analyse)."
        exit 1
    fi

    backup_pqc_files
    if ! grep -q "tls_pq_strict" "$MATRIX_DIR/Caddyfile"; then
        rewrite "$MATRIX_DIR/Caddyfile" awk -v d="$DOMAIN" -v fp="$FED_PORT" '
            $0 == d " {" {
                print "# Post-quantum only: TLS 1.3 + hybrid ML-KEM key exchange (pqc-migrate.sh)"
                print "(tls_pq_strict) {"
                print "\ttls {"
                print "\t\tprotocols tls1.3"
                print "\t\tcurves x25519mlkem768"
                print "\t}"
                print "}"
                print ""
                print
                print "\timport tls_pq_strict"
                n++; next
            }
            $0 == d ":" fp " {" {
                print
                print "\t# TLS 1.3 only; classical groups stay so every federating server can connect (pqc-migrate.sh)"
                print "\ttls {"
                print "\t\tprotocols tls1.3"
                print "\t}"
                n++; next
            }
            { print }
            END { if (n != 2) exit 1 }' \
        || { log_error "Could not find the '$DOMAIN {' and '$DOMAIN:$FED_PORT {' site blocks in the Caddyfile"; exit 1; }
        log_info "✓ Caddyfile: :443 TLS 1.3 + x25519mlkem768 only, :$FED_PORT TLS 1.3"
    fi
    if ! grep -q "^no-tlsv1_2" "$MATRIX_DIR/coturn.conf"; then
        # no-tlsv1_2 makes TLS 1.3 the minimum; TLS 1.0/1.1 are off by default and
        # no-tlsv1 / no-tlsv1_1 are no longer coturn options ("Bad configuration format")
        printf '\n# TLS 1.3 only for TURNS (added by pqc-migrate.sh)\nno-tlsv1_2\n' >> "$MATRIX_DIR/coturn.conf"
        log_info "✓ coturn.conf: TLS 1.3 only"
    fi

    if ! apply_live coturn; then
        log_error "Caddy rejected the new config"
        revert_files "$BACKUP_DIR"
        exit 1
    fi

    log_info "Verifying..."
    expect ":443 hybrid client connects"            hybrid  "$(probe_tls 443 /_matrix/client/versions --curves X25519MLKEM768)"
    expect ":443 classical-only client is refused"  refused "$(probe_tls 443 /_matrix/client/versions --curves X25519:P-256)"
    expect ":443 TLS 1.2 client is refused"         refused "$(probe_tls 443 /_matrix/client/versions --tls-max 1.2)"
    expect ":$FED_PORT classical server still federates" ok "$(probe_tls "$FED_PORT" /_matrix/federation/v1/version --curves X25519:P-256)"
    expect ":$FED_PORT TLS 1.2 is refused"          refused "$(probe_tls "$FED_PORT" /_matrix/federation/v1/version --tls-max 1.2)"
    # --no-alpn: coturn refuses curl's HTTP ALPN with an alert, which would look like a refusal
    expect ":5349 TURNS TLS 1.3 handshake"          tls-ok  "$(probe_tls 5349 / --no-alpn)"
    expect ":5349 TURNS TLS 1.2 is refused"         refused "$(probe_tls 5349 / --no-alpn --tls-max 1.2)"
    check_native_paths X25519MLKEM768 ok         # Tuwunel and LiveKit still reach each other
    check_native_paths X25519:P-256 refused      # and the internal paths are PQ-only too
    health_check || FAILS=$((FAILS + 1))

    if (( FAILS )); then
        log_error "$FAILS check(s) failed - reverting"
        revert_files "$BACKUP_DIR"
        exit 1
    fi
    log_info "Done. Test Element X / Element Call on your phones; revert with: sudo $0 revert"
}

################################################################################
# Main
################################################################################

pqc_main() {
    local mode="" dir="" arg
    for arg in "$@"; do
        case $arg in
            status|auto|federation|enforce|revert) mode=$arg ;;
            --now) NOW=1 ;;
            -h|--help|"") sed -n '3,36p' "$0"; exit 0 ;;
            *)
                if [[ $mode == revert && -z $dir ]]; then
                    dir=$arg
                else
                    log_error "Unknown argument: $arg (see --help)"
                    exit 1
                fi ;;
        esac
    done
    [[ -n $mode ]] || { sed -n '3,36p' "$0"; exit 1; }

    check_root
    cd "$MATRIX_DIR"
    DOMAIN=$(sed -n 's/^server_name *= *"\(.*\)"/\1/p' "$MATRIX_DIR/tuwunel.toml")
    if [[ -z $DOMAIN || $DOMAIN == YOUR_DOMAIN ]]; then
        log_error "No server_name in $MATRIX_DIR/tuwunel.toml"
        exit 1
    fi
    FED_PORT=$(sed -nE "s/^${DOMAIN//./\\.}:([0-9]+) [{]$/\1/p" "$MATRIX_DIR/Caddyfile" | grep -vx 443 | head -n 1 || true)
    if [[ -z $FED_PORT ]]; then
        log_error "No '$DOMAIN:<port> {' federation site block in $MATRIX_DIR/Caddyfile"
        exit 1
    fi
    log_info "Federation port (Caddyfile): $FED_PORT"

    case $mode in
        status) status ;;
        federation) step_federation ;;
        enforce) step_enforce ;;
        auto) step_auto ;;
        revert)
            [[ -n $dir ]] || dir=$(ls -1d "$MATRIX_DIR"/backups/pqc_*/ 2>/dev/null | sort | tail -n 1)
            dir=${dir%/}
            [[ -d $dir ]] || { log_error "No pqc backup found"; exit 1; }
            revert_files "$dir"
            date +%s > "$MATRIX_DIR/$REVERTED_NAME"
            log_info "update.sh leaves post-quantum TLS off until you run '$0 enforce' (or federation)"
            log_info "Older pqc backups (pass one to revert further):"
            ls -1d "$MATRIX_DIR"/backups/pqc_*/ 2>/dev/null | sed 's/^/  /'
            ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    pqc_main "$@"
fi
