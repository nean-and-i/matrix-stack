#!/bin/bash

################################################################################
# Switch group calls (MatrixRTC / Element Call) from lk-jwt-service to Tuwunel's
# native LiveKit support (Tuwunel >= 2.1)
#
#   sudo ./livekit-native.sh [analyse]     check the live configs, show every proposed change (read-only)
#   sudo ./livekit-native.sh apply         make the changes, redeploy, verify; reverts itself on failure
#   sudo ./livekit-native.sh revert [DIR]  restore the newest (or given) backup, bring lk-jwt-service back
# Flags:
#   --yes, -y   apply without asking
#
# What changes: tuwunel.toml gets [global.livekit] and its rtc transport points
# at the SFU instead of lk-jwt; livekit.yaml reports room events to Tuwunel
# (webhook); docker-compose.yml drops livekit-jwt and lets tuwunel reach the SFU
# through Caddy; the Caddyfile drops /lk-jwt; /.well-known/matrix/client drops
# rtc_foci (Tuwunel serves call discovery itself).
# Clients: Element Call >= 0.28.1 and Element X >= 26.11. Older ones lose group calls.
################################################################################

# shellcheck source=update.sh
source "$(dirname "${BASH_SOURCE[0]}")/update.sh"   # logging, check_root, health_check, tls_curl, image_version
if ! declare -F load_services >/dev/null; then
    # an older update.sh health-checks a fixed service list that includes livekit-jwt,
    # so every apply would fail its health check and revert
    echo "update.sh next to this script is outdated - copy the current update.sh, then re-run" >&2
    exit 1
fi

NATIVE_FILES=(tuwunel.toml livekit.yaml docker-compose.yml Caddyfile wellknown/matrix/client)
JQ_IMAGE="ghcr.io/jqlang/jq:latest"   # only used when the host has no jq
BLOCK=0
CHANGES=0
FAILS=0

good()    { log_info "  ✓ $1"; }
note()    { log_warn "  ! $1"; }
problem() { log_error "  ✗ $1"; BLOCK=$((BLOCK + 1)); }

jq_() {
    if command -v jq >/dev/null; then jq "$@"; else docker run --rm -i "$JQ_IMAGE" "$@"; fi
}

# Value of an environment entry of the livekit-jwt service in docker-compose.yml
# ("- KEY=value" or "KEY: value").
jwt_env() {
    awk -v k="$1" '
        /^  [^ #]/ { in_jwt = ($0 == "  livekit-jwt:") }
        in_jwt {
            line = $0; sub(/^ *(- *)?"?/, "", line)
            if (index(line, k "=") == 1 || index(line, k ":") == 1) {
                v = substr(line, length(k) + 2); sub(/^ *"?/, "", v); sub(/"? *$/, "", v)
                print v; exit
            }
        }' "$MATRIX_DIR/docker-compose.yml"
}

has_jwt_service() { grep -q '^  livekit-jwt:' "$MATRIX_DIR/docker-compose.yml"; }
has_native()      { grep -q '^\[global\.livekit\]' "$MATRIX_DIR/tuwunel.toml"; }

# LK_URL (what clients connect to; Tuwunel calls the LiveKit API at the same
# address over https), LK_HOST, LK_KEY, LK_SECRET
gather() {
    LK_URL=$(jwt_env LIVEKIT_URL)
    if [[ -z $LK_URL ]] && has_native; then
        LK_URL=$(sed -n '/^\[global\.livekit\]/,/^\[/s/^url *= *"\(.*\)"/\1/p' "$MATRIX_DIR/tuwunel.toml" | head -n 1)
    fi
    LK_URL=${LK_URL:-wss://$DOMAIN/livekit-sfu}
    LK_HOST=${LK_URL#*://}
    LK_HOST=${LK_HOST%%[:/]*}
    LK_KEY=$(cat "$MATRIX_DIR/livekit_api_key" 2>/dev/null || jwt_env LIVEKIT_KEY)
    LK_SECRET=$(cat "$MATRIX_DIR/livekit_api_secret" 2>/dev/null || jwt_env LIVEKIT_SECRET)
}

################################################################################
# Transforms: live file on stdin -> proposed file on stdout. Each one leaves an
# already migrated file unchanged, so analyse/apply can run again safely.
################################################################################

t_tuwunel() {
    local in
    in=$(cat)
    awk -v url="$LK_URL" -v key="$LK_KEY" -v secret="$LK_SECRET" -v q="'" -v have="$(grep -c '^\[global\.livekit\]' <<< "$in")" '
        /^livekit_service_url *=/ { print "url = \"" url "\""; transport = 1; next }   # transport now names the SFU
        /^\[\[global\.well_known\.rtc_transports\]\]/ { transport = 1 }
        { print }
        END {
            if (have > 0) exit
            print ""
            print "# Native MatrixRTC: Tuwunel issues the LiveKit tokens (replaces lk-jwt-service)."
            print "# Keys must match livekit.yaml; changing them needs a restart, not a reload."
            print "[global.livekit]"
            print "url = \"" url "\""
            print "api_key = \"" key "\""
            print "api_secret = \"" secret "\""
            print "# Users of other servers can join and receive. To let them send audio/video"
            print "# through this SFU (your bandwidth), list their servers, e.g. [" q "^example\\.org$" q "]"
            print "# remote_publish_servers = []"
            if (!transport) {
                print ""
                print "[[global.well_known.rtc_transports]]"
                print "type = \"livekit\""
                print "url = \"" url "\""
            }
        }' <<< "$in"
}

t_livekit() {
    local in
    in=$(cat)
    printf '%s\n' "$in"
    grep -q '^webhook:' <<< "$in" && return 0   # analyse checks that it already points at Tuwunel
    printf '\n# Room events to Tuwunel: removes callers who left or were banned (livekit-native.sh)\n'
    printf 'webhook:\n  api_key: %s\n  urls:\n    - https://%s/_tuwunel/livekit/webhook\n' "$LK_KEY" "$DOMAIN"
}

t_compose() {
    local in tblock mode=insert
    in=$(cat)
    tblock=$(awk '/^  [^ #]/ { c = $1 } c == "tuwunel:"' <<< "$in")
    if grep -q "$LK_HOST:host-gateway" <<< "$tblock"; then
        mode=none
    elif grep -q '^    extra_hosts:' <<< "$tblock"; then
        mode=append
    fi
    awk -v host="$LK_HOST" -v mode="$mode" '
        function flush(  i) { for (i = 1; i <= n; i++) print buf[i]; n = 0 }
        skip && (/^  [^ ]/ || /^[^ ]/) { skip = 0 }
        skip { next }
        /^  #/ { buf[++n] = $0; next }                       # comments belong to the service below them
        /^  livekit-jwt:/ { n = 0; skip = 1; next }
        { flush() }
        /^  [^ #]/ { cur = $1 }
        /^      - "?livekit-jwt"?$/ { next }                 # depends_on entries
        { print }
        cur == "tuwunel:" && mode == "insert" && /^    container_name:/ {
            print "    extra_hosts:   # Tuwunel calls the LiveKit API at its public URL, through Caddy"
            print "      - \"" host ":host-gateway\""
        }
        cur == "tuwunel:" && mode == "append" && /^    extra_hosts:/ { print "      - \"" host ":host-gateway\"" }
        END { flush() }' <<< "$in"
}

has_tuwunel_route() { grep -qE '^[^#]*(path|handle(_path)?|route)[^#]*/_tuwunel/\*' "$@"; }

# Drops the /lk-jwt block. The webhook needs /_tuwunel/* routed to Tuwunel:
# widens an older "/_tuwunel/oidc/*" matcher, or puts a handle block where
# the /lk-jwt block was.
t_caddy() {
    local in mode=none
    in=$(cat)
    if ! has_tuwunel_route <<< "$in"; then
        if grep -qE '^[[:blank:]]*@[A-Za-z0-9_]+[[:blank:]]+path[[:blank:]][^#]*/_tuwunel/oidc/\*' <<< "$in"; then
            mode=widen
        else
            mode=insert
        fi
    fi
    awk -v mode="$mode" '
        function flush(  i) { for (i = 1; i <= n; i++) print buf[i]; n = 0 }
        function depth_of(s) { return gsub(/[{]/, "{", s) - gsub(/[}]/, "}", s) }
        skip { depth += depth_of($0); if (depth <= 0) { skip = 0; eat = 1 }; next }
        eat { eat = 0; if ($0 ~ /^[ \t]*$/) next }
        /^[ \t]*#/ { buf[++n] = $0; next }                   # comments belong to the block below them
        /^[ \t]*(handle|handle_path|route)[ \t]+\/lk-jwt/ {
            n = 0; depth = depth_of($0); skip = depth > 0; eat = !skip
            if (mode == "insert") {
                match($0, /^[ \t]*/); ind = substr($0, 1, RLENGTH)
                print ind "# Tuwunel endpoints: LiveKit webhook, OIDC, SSO callback (livekit-native.sh)"
                print ind "handle /_tuwunel/* {"
                print ind ind "reverse_proxy tuwunel:8008"
                print ind "}"
                print ""
            }
            next
        }
        mode == "widen" && /^[ \t]*@[A-Za-z0-9_]+[ \t]+path[ \t]/ { sub(/\/_tuwunel\/oidc\/\*/, "/_tuwunel/*") }
        { flush(); print }
        END { flush() }' <<< "$in"
}

t_wellknown() {
    jq_ --indent 4 'del(."org.matrix.msc4143.rtc_foci")'
}

transform() {
    case $1 in
        tuwunel.toml) t_tuwunel ;;
        livekit.yaml) t_livekit ;;
        docker-compose.yml) t_compose ;;
        Caddyfile) t_caddy ;;
        wellknown/matrix/client) t_wellknown ;;
    esac
}

# Writes the proposed version of every file to $WORK/new
propose() {
    local f
    rm -rf "$WORK/new"
    for f in "${NATIVE_FILES[@]}"; do
        [[ -f $MATRIX_DIR/$f ]] || continue
        mkdir -p "$WORK/new/$(dirname "$f")"
        if ! transform "$f" < "$MATRIX_DIR/$f" > "$WORK/new/$f"; then
            problem "could not rewrite $f"
            return 1
        fi
    done
}

mask() {
    if [[ -n $LK_SECRET ]]; then sed "s/$LK_SECRET/<api_secret>/g"; else cat; fi
}

################################################################################
# Analyse
################################################################################

check_tuwunel_version() {
    local v
    v=$(image_version "$(docker inspect --format '{{.Image}}' tuwunel 2>/dev/null || true)")
    v=${v#v}
    if [[ $v =~ ^([0-9]+)\.([0-9]+) ]]; then
        if (( BASH_REMATCH[1] > 2 || (BASH_REMATCH[1] == 2 && BASH_REMATCH[2] >= 1) )); then
            good "Tuwunel $v (native LiveKit needs 2.1+)"
        else
            problem "Tuwunel $v is too old: native LiveKit needs 2.1+ - run update.sh first"
        fi
    else
        note "Tuwunel version unknown ($v) - make sure it is 2.1 or newer"
    fi
}

analyse() {
    local f full ec diffs
    BLOCK=0 CHANGES=0
    gather
    log_info "Analysing $MATRIX_DIR for the switch to native MatrixRTC..."

    check_tuwunel_version
    if has_jwt_service; then
        good "lk-jwt-service found in docker-compose.yml (will be removed)"
    elif has_native; then
        good "lk-jwt-service already removed, [global.livekit] present"
    else
        note "no lk-jwt-service in docker-compose.yml"
    fi

    if [[ $LK_URL =~ ^wss?://[^/@]+ ]]; then
        good "LiveKit URL: $LK_URL"
    else
        problem "LiveKit URL '$LK_URL' must start with wss:// (no user:password)"
    fi
    if [[ -z $LK_KEY || -z $LK_SECRET || $LK_KEY == PLACEHOLDER* || $LK_SECRET == PLACEHOLDER* ]]; then
        problem "LiveKit API key/secret not found (livekit_api_key / livekit_api_secret)"
    elif grep -qE "^ +[\"']?$LK_KEY[\"']? *: *[\"']?$LK_SECRET[\"']? *$" "$MATRIX_DIR/livekit.yaml"; then
        good "LiveKit API key $LK_KEY matches livekit.yaml"
    else
        problem "key/secret from livekit_api_key/livekit_api_secret are not in livekit.yaml 'keys:'"
    fi

    if grep -q '^webhook:' "$MATRIX_DIR/livekit.yaml"; then
        if grep -q '_tuwunel/livekit/webhook' "$MATRIX_DIR/livekit.yaml"; then
            good "livekit.yaml already sends room events to Tuwunel"
        else
            problem "livekit.yaml has its own webhook section: add https://$DOMAIN/_tuwunel/livekit/webhook to its urls (api_key $LK_KEY) by hand, then re-run"
        fi
    fi
    full=$(jwt_env LIVEKIT_FULL_ACCESS_HOMESERVERS)
    note "remote users: lk-jwt had LIVEKIT_FULL_ACCESS_HOMESERVERS=${full:-<unset>}. Natively, users of other"
    note "servers can join and receive; set remote_publish_servers in [global.livekit] to let"
    note "users of servers without their own LiveKit send audio/video through yours."
    ec=$(jq_ -r '.element_call.url // empty' < "$MATRIX_DIR/element-config.json" 2>/dev/null || true)
    if [[ -n $ec ]]; then
        note "Element Web uses Element Call from $ec - it must be 0.28.1+ (call.element.io is current)"
    else
        note "Element Web uses its built-in Element Call - test a call from the browser after applying"
    fi
    note "Element X must be 26.11+; older apps and Element X iOS experimental native calls lose group calls."

    propose || return 1
    if grep -q 'livekit-jwt' "$WORK/new/docker-compose.yml"; then
        problem "docker-compose.yml still mentions livekit-jwt after the rewrite - remove those lines by hand"
    elif ! docker compose -f "$WORK/new/docker-compose.yml" --project-directory "$MATRIX_DIR" config -q 2>/dev/null; then
        problem "the proposed docker-compose.yml does not validate"
    fi
    if grep -q 'lk-jwt' "$WORK/new/Caddyfile"; then
        problem "Caddyfile still mentions lk-jwt after the rewrite - remove that block by hand"
    elif ! docker exec -i caddy caddy adapt --adapter caddyfile --config /dev/stdin < "$WORK/new/Caddyfile" >/dev/null 2>&1; then
        problem "Caddy rejects the proposed Caddyfile"
    fi
    if has_tuwunel_route "$MATRIX_DIR/Caddyfile"; then
        good "Caddy routes /_tuwunel/* to Tuwunel (webhook endpoint)"
    elif has_tuwunel_route "$WORK/new/Caddyfile"; then
        note "Caddy does not route /_tuwunel/* to Tuwunel yet - the proposal adds it (webhook endpoint)"
    else
        problem "could not add a /_tuwunel/* route to the Caddyfile - route it to tuwunel:8008 by hand"
    fi

    diffs=$(for f in "${NATIVE_FILES[@]}"; do
        [[ -f $WORK/new/$f ]] || continue
        diff -u --label "current/$f" --label "proposed/$f" "$MATRIX_DIR/$f" "$WORK/new/$f" || true
    done)
    CHANGES=$(grep -c '^+++ ' <<< "$diffs" || true)
    if (( CHANGES )); then
        log_info "Proposed changes ($CHANGES file(s)):"
        mask <<< "$diffs"
    else
        log_info "No file changes needed."
    fi

    if (( BLOCK )); then
        log_error "$BLOCK problem(s) must be fixed before applying."
        return 1
    fi
}

################################################################################
# Apply / verify / revert
################################################################################

backup_files() {
    BACKUP_DIR="$MATRIX_DIR/backups/livekit-native_$STAMP"
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"   # tuwunel.toml now holds the LiveKit secret
    local f
    for f in "${NATIVE_FILES[@]}"; do
        if [[ -f $MATRIX_DIR/$f ]]; then
            mkdir -p "$BACKUP_DIR/$(dirname "$f")"
            cp -p "$MATRIX_DIR/$f" "$BACKUP_DIR/$f"
        fi
    done
    log_info "Backed up files to $BACKUP_DIR"
}

# Containers to (re)create after the files changed. In-place writes keep the
# single-file bind mounts pointing at the new content.
redeploy() {
    docker compose up -d --no-deps "$@" >/dev/null || return 1
    local out
    if ! out=$(docker exec caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile 2>&1); then
        printf '%s\n' "$out" >&2   # only shown on failure: a good reload logs a page of format warnings
        return 1
    fi
    docker restart tuwunel livekit >/dev/null   # both read their config only at start-up
}

verify() {
    local versions wk net api code
    FAILS=0
    log_info "Verifying..."
    health_check || FAILS=$((FAILS + 1))

    versions=$(tls_curl -sf -m 10 --resolve "$DOMAIN:443:127.0.0.1" "https://$DOMAIN/_matrix/client/versions" 2>/dev/null || true)
    if [[ $versions == *org.matrix.msc4195.stable* ]]; then
        good "Tuwunel announces native MatrixRTC (org.matrix.msc4195.stable)"
    else
        log_error "  ✗ /_matrix/client/versions does not list org.matrix.msc4195.stable - [global.livekit] not active"
        FAILS=$((FAILS + 1))
    fi

    wk=$(tls_curl -sf -m 10 --resolve "$DOMAIN:443:127.0.0.1" "https://$DOMAIN/.well-known/matrix/client" 2>/dev/null || true)
    if [[ -n $wk && $wk != *rtc_foci* ]]; then
        good "/.well-known/matrix/client no longer points clients at lk-jwt"
    else
        log_error "  ✗ /.well-known/matrix/client is missing or still lists rtc_foci"
        FAILS=$((FAILS + 1))
    fi

    # the path Tuwunel takes to the LiveKit API: its own network, LK_HOST via host-gateway
    net=$(docker inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' tuwunel 2>/dev/null | awk '{print $1}' || true)
    api=${LK_URL/#wss:/https:}
    api=${api/#ws:/http:}
    if docker run --rm --network "${net:-bridge}" --add-host "$LK_HOST:host-gateway" "$TLS_CLIENT_IMAGE" \
        -sf -m 10 -o /dev/null "$api/" >/dev/null 2>&1; then
        good "Tuwunel's network reaches LiveKit at $api"
    else
        log_error "  ✗ $api is not reachable from Tuwunel's network ($net) - tokens and rooms would fail"
        FAILS=$((FAILS + 1))
    fi

    code=$(tls_curl -s -o /dev/null -w '%{http_code}' -m 10 -X POST --resolve "$DOMAIN:443:127.0.0.1" \
        "https://$DOMAIN/_tuwunel/livekit/webhook" 2>/dev/null || true)
    case $code in
        404|000|502|"") note "webhook endpoint answered '$code' - LiveKit's room events may not reach Tuwunel" ;;
        *) good "webhook endpoint answers (HTTP $code without a signature)" ;;
    esac
}

restore_files() {
    local dir=$1 f
    log_warn "Restoring files from $dir..."
    for f in "${NATIVE_FILES[@]}"; do
        if [[ -f $dir/$f ]]; then cat "$dir/$f" > "$MATRIX_DIR/$f"; fi
    done
    if has_jwt_service; then
        redeploy tuwunel livekit-jwt || log_error "redeploy failed - check 'docker compose ps'"
    else
        redeploy tuwunel || log_error "redeploy failed - check 'docker compose ps'"
    fi
    health_check || true
    log_info "✓ Reverted"
}

apply() {
    local f a
    if ! analyse; then
        log_error "Nothing changed."
        exit 1
    fi
    if (( ! CHANGES )) && ! docker inspect livekit-jwt >/dev/null 2>&1; then
        log_info "Already on native MatrixRTC - nothing to do."
        return 0
    fi
    if (( ! ASSUME_YES )) && [[ -t 0 ]]; then
        read -r -p "Apply these changes? [y/N] " a
        [[ $a == [yY]* ]] || exit 1
    fi

    backup_files
    for f in "${NATIVE_FILES[@]}"; do
        if [[ -f $WORK/new/$f ]] && ! cmp -s "$WORK/new/$f" "$MATRIX_DIR/$f"; then
            cat "$WORK/new/$f" > "$MATRIX_DIR/$f"
            log_info "✓ Updated $f"
        fi
    done

    log_info "Removing lk-jwt-service and restarting tuwunel and livekit..."
    docker rm -f livekit-jwt >/dev/null 2>&1 || true
    if ! redeploy tuwunel; then
        log_error "Deploy failed - reverting"
        restore_files "$BACKUP_DIR"
        exit 1
    fi

    verify
    if (( FAILS )); then
        log_error "$FAILS check(s) failed - reverting"
        restore_files "$BACKUP_DIR"
        exit 1
    fi
    log_info "Done. Test a group call from Element Web and Element X, including a user of another server."
    log_info "Revert with: sudo $0 revert $BACKUP_DIR"
}

################################################################################
# Main
################################################################################

native_main() {
    local mode=analyse dir="" arg
    for arg in "$@"; do
        case $arg in
            analyse|analyze|apply|revert) mode=$arg ;;
            --yes|-y) ASSUME_YES=1 ;;
            -h|--help) sed -n '3,21p' "$0"; exit 0 ;;
            *)
                if [[ $mode == revert && -z $dir ]]; then
                    dir=$arg
                else
                    log_error "Unknown argument: $arg (see --help)"
                    exit 1
                fi ;;
        esac
    done

    check_root
    cd "$MATRIX_DIR"
    DOMAIN=$(sed -n 's/^server_name *= *"\(.*\)"/\1/p' "$MATRIX_DIR/tuwunel.toml")
    if [[ -z $DOMAIN || $DOMAIN == YOUR_DOMAIN ]]; then
        log_error "No server_name in $MATRIX_DIR/tuwunel.toml"
        exit 1
    fi
    WORK=$(mktemp -d)   # proposed files hold the LiveKit secret; mktemp -d is 0700
    trap 'rm -rf "$WORK"' EXIT

    case $mode in
        analyse|analyze) analyse ;;
        apply) apply ;;
        revert)
            [[ -n $dir ]] || dir=$(ls -1d "$MATRIX_DIR"/backups/livekit-native_*/ 2>/dev/null | sort | tail -n 1)
            dir=${dir%/}
            [[ -d $dir ]] || { log_error "No livekit-native backup found"; exit 1; }
            restore_files "$dir"
            ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    native_main "$@"
fi
