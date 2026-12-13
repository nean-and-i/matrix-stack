#!/bin/bash

################################################################################
# Matrix Homeserver Update Script
# Updates every container to its latest image, refreshes config with preserved
# secrets, checks the new images against the live config, and keeps everything
# needed to roll back (image pins, configs, secrets, volume snapshots).
#
#   sudo ./update.sh                  update the stack (auto-rollback on failed health checks),
#                                     then bring an older installation to the current defaults:
#                                     native MatrixRTC (livekit-native.sh) and post-quantum TLS
#                                     (pqc-migrate.sh auto); both verify and revert on failure
#   sudo ./update.sh check            pull + breaking-change probe only; nothing is restarted
#   sudo ./update.sh rollback [DIR]   restore images, configs, secrets and volumes from DIR
#                                     (default: newest backup in /opt/matrix/backups)
# Flags:
#   --force         deploy even if the probe reports possible breaking changes
#   --no-rollback   keep the new version even if health checks fail
#   --yes, -y       don't ask before a manual rollback
#   --no-migrate    only update images; skip livekit-native.sh and pqc-migrate.sh
################################################################################

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Configuration
MATRIX_DIR="${MATRIX_DIR:-/opt/matrix}"
STAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_DIR="$MATRIX_DIR/backups/$STAMP"
SERVICES=(tuwunel caddy element livekit coturn)   # service name == container_name
CONFIG_FILES=(tuwunel.toml coturn.conf Caddyfile docker-compose.yml element-config.json livekit.yaml)
SECRET_FILES=(turn_shared_secret registration_token livekit_api_key livekit_api_secret)
PROBE_SECS="${PROBE_SECS:-12}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-180}"
HELPER_IMAGE="alpine:3"   # tar/find for volume snapshots
# curl with OpenSSL >= 3.5: the host's curl may not speak X25519MLKEM768, which
# a post-quantum-only port 443 (pqc-migrate.sh enforce) requires
TLS_CLIENT_IMAGE="curlimages/curl:latest"
FORCE=0
AUTO_ROLLBACK=1
MIGRATE=1
ASSUME_YES=0
FLAGGED=0
CHANGED=()

declare -A RELEASE_NOTES=(
    [tuwunel]="https://github.com/matrix-construct/tuwunel/releases"
    [caddy]="https://github.com/caddyserver/caddy/releases"
    [element]="https://github.com/element-hq/element-web/releases"
    [livekit]="https://github.com/livekit/livekit/releases"
    [coturn]="https://github.com/coturn/coturn/releases"
)

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# docker run for the TLS client; TLS_CA_FILE adds a private CA to trust (CI, test labs)
tls_client() {
    docker run --rm ${TLS_CA_FILE:+-v "$TLS_CA_FILE:/tls-ca.crt:ro" -e CURL_CA_BUNDLE=/tls-ca.crt} "$@"
}

tls_curl() {
    tls_client --network host "$TLS_CLIENT_IMAGE" "$@"
}

# SERVICES follows docker-compose.yml, so adding or removing a service there needs
# no edit here (e.g. livekit-jwt on stacks not yet migrated with livekit-native.sh).
# The list above is the fallback.
load_services() {
    local s
    s=$(cd "$MATRIX_DIR" && docker compose config --services 2>/dev/null) || true
    [[ -z $s ]] || mapfile -t SERVICES <<< "$s"
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "This script must be run as root"
        exit 1
    fi
}

################################################################################
# Backup existing configuration and secrets
################################################################################

backup_current_state() {
    log_info "Creating backup in $BACKUP_DIR..."

    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"   # holds secrets and the cert/key volume

    # Backup configuration files
    for file in "${CONFIG_FILES[@]}"; do
        if [[ -f "$MATRIX_DIR/$file" ]]; then
            cp -p "$MATRIX_DIR/$file" "$BACKUP_DIR/"
            log_info "✓ Backed up $file"
        fi
    done

    # Backup secrets
    for file in "${SECRET_FILES[@]}"; do
        if [[ -f "$MATRIX_DIR/$file" ]]; then
            cp -p "$MATRIX_DIR/$file" "$BACKUP_DIR/"
            chmod 600 "$BACKUP_DIR/$file"
            log_info "✓ Backed up $file"
        fi
    done

    # Backup well-known files
    if [[ -d "$MATRIX_DIR/wellknown" ]]; then
        cp -rp "$MATRIX_DIR/wellknown" "$BACKUP_DIR/"
        log_info "✓ Backed up wellknown directory"
    fi

    log_info "Backup completed: $BACKUP_DIR"
}

################################################################################
# Preserve secrets from current installation
################################################################################

preserve_secrets() {
    log_info "Preserving existing secrets..."

    # Read existing secrets
    if [[ -f "$MATRIX_DIR/turn_shared_secret" ]]; then
        TURN_SECRET=$(cat "$MATRIX_DIR/turn_shared_secret")
        log_info "✓ Preserved TURN secret"
    else
        log_warn "TURN secret not found, will generate new one"
        TURN_SECRET=$(openssl rand -hex 32)
        echo "$TURN_SECRET" > "$MATRIX_DIR/turn_shared_secret"
        chmod 600 "$MATRIX_DIR/turn_shared_secret"
        log_info "✓ Generated new TURN secret"
    fi

    if [[ -f "$MATRIX_DIR/registration_token" ]]; then
        REGISTRATION_TOKEN=$(cat "$MATRIX_DIR/registration_token")
        log_info "✓ Preserved registration token"
    else
        log_warn "Registration token not found, will generate new one"
        REGISTRATION_TOKEN=$(openssl rand -hex 32)
        echo "$REGISTRATION_TOKEN" > "$MATRIX_DIR/registration_token"
        chmod 600 "$MATRIX_DIR/registration_token"
        log_info "✓ Generated new registration token"
    fi

    # LiveKit credentials
    if [[ -f "$MATRIX_DIR/livekit_api_key" ]]; then
        LIVEKIT_KEY=$(cat "$MATRIX_DIR/livekit_api_key")
        log_info "✓ Preserved LiveKit API key"
    else
        log_warn "LiveKit API key not found, will generate new one"
        LIVEKIT_KEY="API$(openssl rand -hex 6)"
        echo "$LIVEKIT_KEY" > "$MATRIX_DIR/livekit_api_key"
        chmod 600 "$MATRIX_DIR/livekit_api_key"
        log_info "✓ Generated new LiveKit API key"
    fi

    if [[ -f "$MATRIX_DIR/livekit_api_secret" ]]; then
        LIVEKIT_SECRET=$(cat "$MATRIX_DIR/livekit_api_secret")
        log_info "✓ Preserved LiveKit API secret"
    else
        log_warn "LiveKit API secret not found, will generate new one"
        LIVEKIT_SECRET=$(openssl rand -hex 32)
        echo "$LIVEKIT_SECRET" > "$MATRIX_DIR/livekit_api_secret"
        chmod 600 "$MATRIX_DIR/livekit_api_secret"
        log_info "✓ Generated new LiveKit API secret"
    fi
}

################################################################################
# Update configuration files with secrets
################################################################################

update_configurations() {
    log_info "Updating configuration files with preserved secrets..."

    # Update coturn.conf
    if [[ -f "$MATRIX_DIR/coturn.conf" ]]; then
        if grep -q "PLACEHOLDER_TURN_SECRET" "$MATRIX_DIR/coturn.conf"; then
            sed -i.tmp "s|PLACEHOLDER_TURN_SECRET|${TURN_SECRET}|g" "$MATRIX_DIR/coturn.conf"
            rm -f "$MATRIX_DIR/coturn.conf.tmp"
            log_info "✓ Updated coturn.conf with TURN secret"
        else
            log_info "✓ coturn.conf already has TURN secret"
        fi
    fi

    # Update tuwunel.toml
    if [[ -f "$MATRIX_DIR/tuwunel.toml" ]]; then
        if grep -q "PLACEHOLDER_REGISTRATION_TOKEN" "$MATRIX_DIR/tuwunel.toml"; then
            sed -i.tmp "s|PLACEHOLDER_REGISTRATION_TOKEN|${REGISTRATION_TOKEN}|g" "$MATRIX_DIR/tuwunel.toml"
            rm -f "$MATRIX_DIR/tuwunel.toml.tmp"
            log_info "✓ Updated tuwunel.toml with registration token"
        else
            log_info "✓ tuwunel.toml already has registration token"
        fi

        # Verify registration_token line exists
        if ! grep -q "^registration_token" "$MATRIX_DIR/tuwunel.toml"; then
            log_warn "registration_token line missing, adding it back"
            sed -i.tmp "/^allow_registration = true/a\\
registration_token = \"${REGISTRATION_TOKEN}\"" "$MATRIX_DIR/tuwunel.toml"
            rm -f "$MATRIX_DIR/tuwunel.toml.tmp"
            log_info "✓ Added registration_token line"
        fi
    fi

    # Update livekit.yaml
    if [[ -f "$MATRIX_DIR/livekit.yaml" ]]; then
        if grep -q "PLACEHOLDER_LIVEKIT_KEY" "$MATRIX_DIR/livekit.yaml"; then
            sed -i.tmp "s|PLACEHOLDER_LIVEKIT_KEY|${LIVEKIT_KEY}|g" "$MATRIX_DIR/livekit.yaml"
            sed -i.tmp "s|PLACEHOLDER_LIVEKIT_SECRET|${LIVEKIT_SECRET}|g" "$MATRIX_DIR/livekit.yaml"
            rm -f "$MATRIX_DIR/livekit.yaml.tmp"
            log_info "✓ Updated livekit.yaml with LiveKit credentials"
        else
            log_info "✓ livekit.yaml already has LiveKit credentials"
        fi
    fi

    # Update tuwunel.toml ([global.livekit]: Tuwunel issues the LiveKit tokens)
    if [[ -f "$MATRIX_DIR/tuwunel.toml" ]] && grep -q "PLACEHOLDER_LIVEKIT_KEY" "$MATRIX_DIR/tuwunel.toml"; then
        sed -i.tmp "s|PLACEHOLDER_LIVEKIT_KEY|${LIVEKIT_KEY}|g" "$MATRIX_DIR/tuwunel.toml"
        sed -i.tmp "s|PLACEHOLDER_LIVEKIT_SECRET|${LIVEKIT_SECRET}|g" "$MATRIX_DIR/tuwunel.toml"
        rm -f "$MATRIX_DIR/tuwunel.toml.tmp"
        log_info "✓ Updated tuwunel.toml with LiveKit credentials"
    fi

    fix_coturn
}

# Older installations: the coturn image runs as nobody and could not read
# coturn.conf (640) or Caddy's certificate, so coturn silently used its defaults
# (no auth secret, STUN on, no TURNS); tcp-proxy-port also disabled TURNS, and
# coturn 4.18+ rejects a second external-ip line and no-cli.
# Runs before the containers are recreated, so the update's backup and rollback cover it.
fix_coturn() {
    local c="$MATRIX_DIR/coturn.conf" d="$MATRIX_DIR/docker-compose.yml"
    if [[ -f $d ]] && grep -q '^    container_name: coturn$' "$d" \
        && ! awk '/^  coturn:/{f=1;next} /^  [a-z]/{f=0} f && /^    user:/{u=1} END{exit !u}' "$d"; then
        awk '{print} $0 == "    container_name: coturn" {print "    user: \"0:0\"   # reads coturn.conf + Caddy cert as root, then drops to proc-user"}' \
            "$d" > "$d.tmp" && cat "$d.tmp" > "$d" && rm -f "$d.tmp"
        log_info "✓ docker-compose.yml: coturn starts as root and drops to nobody"
    fi
    [[ -f $c ]] || return 0
    if grep -qE '^tcp-proxy-port=|^no-tlsv1(_1)?$' "$c"; then
        sed -i.tmp -E '/^# Allow TURN over TCP$/d; /^tcp-proxy-port=/d; /^no-tlsv1(_1)?$/d' "$c" && rm -f "$c.tmp"
        log_info "✓ coturn.conf: removed tcp-proxy-port and obsolete no-tlsv1 options"
    fi
    # coturn 4.18+: a second external-ip line is an error, no-cli is gone (CLI is off by default)
    if (( $(grep -c '^external-ip=' "$c") > 1 )) || grep -q '^no-cli$' "$c"; then
        awk '/^external-ip=/ && seen++ {next} $0 == "no-cli" {next} {print}' "$c" > "$c.tmp" \
            && cat "$c.tmp" > "$c" && rm -f "$c.tmp"
        log_info "✓ coturn.conf: one external-ip line, no-cli removed (coturn 4.18+)"
    fi
    if ! grep -q '^proc-user=' "$c"; then
        printf '\n# Started as root (docker-compose user "0:0") to read this file and the TLS\n# certificate; runs as nobody after initialisation.\nproc-user=nobody\nproc-group=nogroup\n' >> "$c"
        log_info "✓ coturn.conf: drops to nobody after start-up"
    fi
}

################################################################################
# Bring older installations to the current defaults (after a healthy update)
################################################################################

run_migration() {
    if [[ ! -f $1 ]]; then
        log_warn "$(basename "$1") not found next to update.sh - skipped"
        return 0
    fi
    MATRIX_DIR="$MATRIX_DIR" bash "$@"
}

run_migrations() {
    local dir
    dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    if grep -q '^  livekit-jwt:' "$MATRIX_DIR/docker-compose.yml" 2>/dev/null; then
        log_info "Switching to native MatrixRTC (livekit-native.sh apply)..."
        run_migration "$dir/livekit-native.sh" apply --yes \
            || log_warn "livekit-native.sh did not finish - lk-jwt-service stays (see above)"
    fi
    log_info "Post-quantum TLS (pqc-migrate.sh auto)..."
    run_migration "$dir/pqc-migrate.sh" auto \
        || log_warn "pqc-migrate.sh did not finish - TLS stays as it was (see above)"
}

################################################################################
# Validate configuration
################################################################################

validate_config() {
    log_info "Validating configuration..."

    local errors=0

    # Check for placeholders
    if grep -r "PLACEHOLDER" "$MATRIX_DIR"/*.conf "$MATRIX_DIR"/*.toml 2>/dev/null; then
        log_error "Found PLACEHOLDER values in configuration files"
        ((errors++))
    fi

    # Check docker-compose.yml syntax
    if ! docker compose -f "$MATRIX_DIR/docker-compose.yml" config > /dev/null 2>&1; then
        log_error "docker-compose.yml has syntax errors"
        ((errors++))
    else
        log_info "✓ docker-compose.yml is valid"
    fi

    # Check secrets exist
    if [[ ! -f "$MATRIX_DIR/turn_shared_secret" ]]; then
        log_error "turn_shared_secret file missing"
        ((errors++))
    fi

    if [[ ! -f "$MATRIX_DIR/registration_token" ]]; then
        log_error "registration_token file missing"
        ((errors++))
    fi

    if [[ $errors -gt 0 ]]; then
        log_error "Configuration validation failed with $errors errors"
        return 1
    fi

    log_info "✓ Configuration validation passed"
    return 0
}

################################################################################
# Image pinning (rollback point)
################################################################################

# Records "<service> <running image ref> <image id> <compose image ref>" for every
# container and tags each image as matrix-rollback/<service>:<stamp> so it
# survives pruning. The compose ref differs from the running one after you pin
# or bump a version in docker-compose.yml; that is the image that gets deployed.
pin_current_images() {
    log_info "Pinning current images for rollback..."
    : > "$BACKUP_DIR/images"
    local s ref id want
    for s in "${SERVICES[@]}"; do
        if ! ref=$(docker inspect --format '{{.Config.Image}}' "$s" 2>/dev/null); then
            log_error "Container '$s' not found - the stack must be running before an update"
            return 1
        fi
        id=$(docker inspect --format '{{.Image}}' "$s")
        want=$(compose_image "$s")
        docker tag "$id" "matrix-rollback/$s:$STAMP"
        echo "$s $ref $id ${want:-$ref}" >> "$BACKUP_DIR/images"
        log_info "✓ $s: $ref ($(image_version "$id"))"
    done
}

# Image docker-compose.yml sets for service $1. Not `config --images <svc>`: that
# also lists the images of its depends_on services, in no fixed order.
compose_image() {
    docker compose config 2>/dev/null | awk -v s="$1" '
        /^[^ ]/ { in_s = ($0 == "services:") }
        in_s && /^  [^ ]/ { cur = $1; sub(/:$/, "", cur) }
        in_s && cur == s && /^    image: / { print $2; exit }' || true
}

# Points every image ref (e.g. caddy:latest) back at the image recorded in $1/images.
restore_images() {
    local s ref id
    while read -r s ref id _; do
        [[ $ref == *@* ]] || docker tag "$id" "$ref"   # digest refs are immutable, nothing to restore
    done < "$1/images"
}

image_version() {
    local v
    v=$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "$1" 2>/dev/null || true)
    if [[ -z $v || $v == "<no value>" ]]; then
        v="id ${1#sha256:}"
        v="${v:0:15}, built $(docker image inspect --format '{{.Created}}' "$1" 2>/dev/null | cut -c1-10)"
    fi
    echo "$v"
}

# Breaking-change level of a version: the major, or the minor for 0.x (semver).
# Prints nothing for non-numeric versions.
major() {
    local v=${1#v}
    [[ $v == 0.* ]] && v=${v#0.}
    v=${v%%.*}
    [[ $v =~ ^[0-9]+$ ]] && echo "$v" || true
}

################################################################################
# Breaking-change detection
################################################################################

detect_changes() {
    log_info "Comparing pulled images with the running ones..."
    local s ref id want new old_v new_v
    while read -r s ref id want; do
        new=$(docker image inspect --format '{{.Id}}' "$want")
        old_v=$(image_version "$id")
        if [[ $new == "$id" ]]; then
            log_info "  $s: up to date ($old_v)"
            continue
        fi
        CHANGED+=("$s")
        new_v=$(image_version "$new")
        [[ $want == "$ref" ]] || log_info "  $s: docker-compose.yml now uses $want (was $ref)"
        log_warn "  $s: $old_v -> $new_v   release notes: ${RELEASE_NOTES[$s]:-see the project page}"
        if [[ -n $(major "$old_v") && -n $(major "$new_v") && $(major "$old_v") != $(major "$new_v") ]]; then
            log_warn "  $s: MAJOR version change - read the release notes before deploying"
            FLAGGED=1
        fi
    done < "$BACKUP_DIR/images"
}

# probe <service> <image> <log file>: starts <image> with the live config in a
# throwaway container, saves its full log to <log file> and prints its
# config-related warnings/errors, digits normalised so two runs can be diffed.
probe() {
    local s=$1 img=$2 log=$3 name="matrix-probe-$1-${2:7:12}" args=() cmd=() vol net=bridge
    case $s in
        tuwunel)
            net=none   # a second homeserver with the real server_name must never reach the federation
            args=(-e TUWUNEL_CONFIG=/etc/tuwunel/tuwunel.toml
                  -e TUWUNEL_DATABASE_PATH=/probe-db -e TUWUNEL_ROCKSDB_DIRECT_IO=false
                  --tmpfs /probe-db:mode=1777
                  -v "$MATRIX_DIR/tuwunel.toml:/etc/tuwunel/tuwunel.toml:ro"
                  -v "$MATRIX_DIR/turn_shared_secret:/etc/tuwunel/turn_shared_secret:ro") ;;
        caddy)
            args=(-v "$MATRIX_DIR/Caddyfile:/etc/caddy/Caddyfile:ro")
            cmd=(caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile) ;;
        livekit)
            args=(-v "$MATRIX_DIR/livekit.yaml:/etc/livekit.yaml:ro")
            cmd=(--config /etc/livekit.yaml) ;;
        coturn)
            vol=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/etc/coturn/caddy-data"}}{{.Name}}{{end}}{{end}}' coturn)
            args=(-v "$MATRIX_DIR/coturn.conf:/etc/coturn/turnserver.conf:ro"
                  -v "$MATRIX_DIR/turn_shared_secret:/etc/coturn/turn_shared_secret:ro"
                  -v "$vol:/etc/coturn/caddy-data:ro")
            cmd=(-c /etc/coturn/turnserver.conf) ;;
        *) return 0 ;;   # element: static config.json, nothing is checked at start-up; others: no probe
    esac

    # Others get the default bridge network: they need outbound access at start-up
    # (e.g. LiveKit's external-IP lookup) and bind nothing on the host there.
    docker rm -f "$name" >/dev/null 2>&1 || true
    if docker run -d --name "$name" --network "$net" "${args[@]}" "$img" "${cmd[@]}" >/dev/null 2>&1; then
        sleep "$PROBE_SECS"
        {
            docker logs "$name" 2>&1
            docker inspect --format '{{if not .State.Running}}EXITED code={{.State.ExitCode}}{{end}}' "$name"
        } | sed -E 's/\x1b\[[0-9;]*m//g' > "$log"
        grep -iE 'unknown|deprecat|invalid|unrecogni|unsupported|not found in type|bad configuration|no longer|renamed|removed|missing|required|error|fatal|panic|EXITED code=[1-9]' \
          "$log" | sed -E 's/[0-9]+/N/g' | sort -u || true
    else
        echo "probe container failed to start" | tee "$log"
    fi
    docker rm -f "$name" >/dev/null 2>&1 || true
}

# Runs old and new image side by side with the same config; anything only the
# new image complains about is reported as a possible breaking change.
check_breaking() {
    local s ref id want new diff old_log new_log
    while read -r s ref id want; do
        [[ " ${CHANGED[*]} " == *" $s "* ]] || continue
        if [[ $s == element ]]; then
            log_info "  $s: static config.json, nothing to probe - check the release notes"
            continue
        fi
        new=$(docker image inspect --format '{{.Id}}' "$want")
        old_log="$BACKUP_DIR/probe-$s-old.log"
        new_log="$BACKUP_DIR/probe-$s-new.log"
        log_info "Probing $s with the live config: old vs new image (${PROBE_SECS}s)..."
        diff=$(comm -13 <(probe "$s" "$id" "$old_log" </dev/null) <(probe "$s" "$new" "$new_log" </dev/null))
        if [[ -n $diff ]]; then
            FLAGGED=1
            log_warn "  $s: the new image reports problems the current one does not:"
            sed 's/^/      /' <<< "$diff"
            log_warn "  $s: last lines of the new image's log:"
            tail -n 15 "$new_log" | sed 's/^/      | /'
        elif grep -qE '^EXITED code=[1-9]|probe container failed' "$old_log" 2>/dev/null; then
            # nothing to compare against: the running version also fails under probe conditions
            log_warn "  $s: probe inconclusive - the current image also stops when probed. Last lines (new image):"
            tail -n 8 "$new_log" | sed 's/^/      | /'
        else
            log_info "  ✓ $s: no new config warnings or errors"
        fi
    done < "$BACKUP_DIR/images"
}

################################################################################
# Volume snapshots
################################################################################

volumes_of() {
    docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{println .Name}}{{end}}{{end}}' "$@" \
        | grep . | sort -u
}

backup_volumes() {
    local containers=(caddy) v
    # A RocksDB snapshot is only consistent with tuwunel stopped, so only pay
    # that downtime when its image changes (the only time it may migrate the DB).
    if [[ " ${CHANGED[*]} " == *" tuwunel "* ]]; then
        containers+=(tuwunel)
        log_info "Stopping tuwunel for a consistent database snapshot..."
        docker stop tuwunel >/dev/null || return 1
    fi
    for v in $(volumes_of "${containers[@]}"); do
        log_info "Backing up volume $v..."
        docker run --rm -v "$v:/v:ro" -v "$BACKUP_DIR:/b" "$HELPER_IMAGE" \
            tar czf "/b/vol_$v.tgz" -C /v . || return 1
    done
}

################################################################################
# Deploy + health checks
################################################################################

# Prints one line per problem; no output means healthy.
health_problems() {
    local domain=$1 s st
    for s in "${SERVICES[@]}"; do
        # run_migrations replaces lk-jwt-service right after this check; current
        # lk-jwt-service images no longer start with the old LIVEKIT_* settings
        [[ $s == livekit-jwt ]] && (( MIGRATE )) && continue
        # a missing container still prints an empty line, hence || st=, not || echo
        st=$(docker inspect --format '{{.State.Status}} restarts={{.RestartCount}}' "$s" 2>/dev/null) || st="missing"
        [[ $st == "running restarts=0" ]] || echo "$s: $st"
    done
    docker exec caddy wget -q -T 5 -O /dev/null http://tuwunel:8008/_matrix/client/versions >/dev/null 2>&1 \
        || echo "tuwunel: client API not answering inside the docker network"
    curl -fsS -m 5 -o /dev/null http://127.0.0.1:7880 >/dev/null 2>&1 \
        || echo "livekit: http://127.0.0.1:7880 not answering"
    if [[ -n $domain ]]; then
        tls_curl -fsS -m 10 -o /dev/null --resolve "$domain:443:127.0.0.1" "https://$domain/_matrix/client/versions" >/dev/null 2>&1 \
            || echo "caddy: https://$domain/_matrix/client/versions not answering"
    fi
}

health_check() {
    local domain deadline bad
    load_services   # a rollback may just have restored a compose file with other services
    domain=$(sed -n 's/^server_name *= *"\(.*\)"/\1/p' "$MATRIX_DIR/tuwunel.toml")
    deadline=$((SECONDS + HEALTH_TIMEOUT))
    log_info "Waiting up to ${HEALTH_TIMEOUT}s for the stack to become healthy..."
    while bad=$(health_problems "$domain"); [[ -n $bad ]]; do
        if (( SECONDS >= deadline )); then
            log_error "Health checks failed:"
            sed 's/^/    /' <<< "$bad"
            for s in $(cut -d: -f1 <<< "$bad" | sort -u); do
                echo "---- $s (last 20 log lines) ----"
                docker logs --tail 20 "$s" 2>&1 || true
            done
            return 1
        fi
        sleep 5
    done
    # A crash-looping container can look healthy for one round.
    sleep 15
    bad=$(health_problems "$domain")
    if [[ -n $bad ]]; then
        log_error "Service became unhealthy after start:"
        sed 's/^/    /' <<< "$bad"
        return 1
    fi
    log_info "✓ All services healthy"
}

# Used before anything is deployed: point the tags back at the running images
# so a later `docker compose up` cannot pick up the unchecked ones.
abort_update() {
    log_error "$1"
    restore_images "$BACKUP_DIR"
    # start, not `compose up`: compose would recreate from changed refs/configs
    docker start "${SERVICES[@]}" >/dev/null 2>&1 || true
    log_info "Containers remain on their previous images. Backup: $BACKUP_DIR"
    exit 1
}

################################################################################
# Rollback
################################################################################

rollback() {
    local dir=$1 f v a
    # newest backup made by an update (other scripts' backups have no image record)
    [[ -n $dir ]] || dir=$(ls -1d "$MATRIX_DIR"/backups/*/images 2>/dev/null | sort | tail -n 1)
    dir=${dir%/images}
    dir=${dir%/}
    if [[ ! -f $dir/images ]]; then
        log_error "No image record in '$dir' - not a backup made by this script"
        exit 1
    fi

    log_warn "Rolling back to the state saved in $dir"
    if compgen -G "$dir/vol_*.tgz" >/dev/null; then
        log_warn "Volumes will be restored: data written since $(basename "$dir") is lost"
        log_warn "(messages, uploads, new logins/devices on this server)."
    fi
    if (( ! ASSUME_YES )) && [[ -t 0 ]]; then
        read -r -p "Continue? [y/N] " a
        [[ $a == [yY]* ]] || exit 1
    fi

    cd "$MATRIX_DIR"
    docker compose down

    for f in "${CONFIG_FILES[@]}" "${SECRET_FILES[@]}"; do
        if [[ -f $dir/$f ]]; then cp -p "$dir/$f" "$MATRIX_DIR/$f"; fi
    done
    if [[ -d $dir/wellknown ]]; then
        rm -rf "$MATRIX_DIR/wellknown"
        cp -rp "$dir/wellknown" "$MATRIX_DIR/"
    fi
    log_info "✓ Restored configuration and secrets"

    restore_images "$dir"
    log_info "✓ Restored image tags"

    for f in "$dir"/vol_*.tgz; do
        [[ -e $f ]] || continue
        v=${f##*/vol_}
        v=${v%.tgz}
        log_info "Restoring volume $v..."
        docker run --rm -v "$v:/v" -v "$dir:/b:ro" "$HELPER_IMAGE" \
            sh -c 'find /v -mindepth 1 -delete && tar xzf "/b/$1" -C /v' _ "vol_$v.tgz"
    done

    docker compose up -d --force-recreate
    if health_check; then
        log_info "Rollback complete."
    else
        log_error "Stack is unhealthy after rollback - check 'docker compose logs'"
        return 1
    fi
}

################################################################################
# Display summary
################################################################################

show_summary() {
    log_info "================================================"
    log_info "Update Complete!"
    log_info "================================================"
    log_info ""
    log_info "Backup location: $BACKUP_DIR"
    log_info ""
    log_info "Preserved secrets:"
    log_info "  - TURN secret: $MATRIX_DIR/turn_shared_secret"
    log_info "  - Registration token: $MATRIX_DIR/registration_token"
    log_info "  - LiveKit API key: $MATRIX_DIR/livekit_api_key"
    log_info "  - LiveKit API secret: $MATRIX_DIR/livekit_api_secret"
    log_info ""
    log_info "Your registration token is:"
    log_info "  $REGISTRATION_TOKEN"
    log_info ""
    log_info "User data preserved in volume: tuwunel_data"
    log_info ""
    log_info "To view logs:"
    log_info "  cd $MATRIX_DIR && docker compose logs -f"
    log_info ""
    log_info "To rollback (if needed):"
    log_info "  sudo $MATRIX_DIR/update.sh rollback $BACKUP_DIR"
    log_info ""
    log_info "Old backups and pinned images are kept until you delete them:"
    log_info "  du -sh $MATRIX_DIR/backups/*   docker image ls 'matrix-rollback/*'"
    log_info "================================================"
}

################################################################################
# Main execution
################################################################################

check_only() {
    BACKUP_DIR=$(mktemp -d)
    trap 'rm -rf "$BACKUP_DIR"' EXIT
    pin_current_images
    log_info "Pulling latest images..."
    docker compose pull || { restore_images "$BACKUP_DIR"; exit 1; }
    detect_changes
    check_breaking
    restore_images "$BACKUP_DIR"   # leave the tags where they were: check changes nothing
    for s in "${SERVICES[@]}"; do docker rmi "matrix-rollback/$s:$STAMP" >/dev/null 2>&1 || true; done
    if (( FLAGGED )); then
        log_warn "Possible breaking changes found - see above."
        return 1
    fi
    log_info "No breaking changes detected (${#CHANGED[@]} image(s) would change)."
}

main() {
    local mode=update rollback_dir="" arg
    for arg in "$@"; do
        case $arg in
            update|check|rollback) mode=$arg ;;
            --force) FORCE=1 ;;
            --no-rollback) AUTO_ROLLBACK=0 ;;
            --yes|-y) ASSUME_YES=1 ;;
            --no-migrate) MIGRATE=0 ;;
            -h|--help) sed -n '3,22p' "$0"; exit 0 ;;
            *)
                if [[ $mode == rollback && -z $rollback_dir ]]; then
                    rollback_dir=$arg
                else
                    log_error "Unknown argument: $arg (see --help)"
                    exit 1
                fi ;;
        esac
    done

    check_root
    cd "$MATRIX_DIR"
    load_services

    case $mode in
        check) check_only; return ;;
        rollback) rollback "$rollback_dir"; return ;;
    esac

    log_info "Starting Matrix stack update..."
    log_info "Working directory: $MATRIX_DIR"

    backup_current_state
    preserve_secrets
    update_configurations

    if ! validate_config; then
        log_error "Configuration validation failed. Aborting update."
        log_info "Your original configuration is backed up at: $BACKUP_DIR"
        exit 1
    fi

    pin_current_images
    log_info "Pulling latest images..."
    docker compose pull || abort_update "docker compose pull failed"
    detect_changes
    check_breaking

    if (( FLAGGED && ! FORCE )); then
        abort_update "Possible breaking changes (see above). Read the release notes, adjust the config, re-run - or re-run with --force."
    fi

    backup_volumes || abort_update "Volume backup failed"

    log_info "Recreating containers..."
    docker compose up -d --force-recreate || log_error "docker compose up failed"

    if ! health_check; then
        if (( AUTO_ROLLBACK )); then
            log_error "Update failed health checks - rolling back automatically"
            ASSUME_YES=1
            rollback "$BACKUP_DIR"
        else
            log_error "Health checks failed (--no-rollback). To roll back: sudo $0 rollback $BACKUP_DIR"
        fi
        exit 1
    fi

    if (( MIGRATE )); then run_migrations; fi
    show_summary
    log_info "Update completed successfully!"
}

# Run main unless sourced (tests source this file)
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
