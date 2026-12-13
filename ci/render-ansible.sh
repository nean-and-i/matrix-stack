#!/bin/bash
# Renders the Ansible templates for each combination of the feature switches and
# validates every result: Caddy adapts it, compose accepts it, TOML/JSON/YAML
# parse, verify-config.sh passes, and each switch shows up where it should.
#
#   ci/render-ansible.sh [OUT_DIR]      needs ansible-playbook, docker, python3 (+ PyYAML), jq
# shellcheck disable=SC2034  # variables are read inside ok's eval strings
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:-$(mktemp -d)}
mkdir -p "$OUT"
CADDY_IMAGE=caddy:latest
FAILS=0

ok() {   # ok <description> <bash condition>
    if eval "$2" >/dev/null 2>&1; then echo "ok   - $1"; else echo "FAIL - $1"; FAILS=$((FAILS + 1)); fi
}

for pq in true false; do
for keycloak in false true; do
for ca in "" /ci-ca; do
    name="pq=$pq keycloak=$keycloak local_ca=${ca:-none}"
    d="$OUT/pq-$pq.keycloak-$keycloak.ca-$([[ -n $ca ]] && echo on || echo off)"
    echo "== $name"
    # JSON extra vars: booleans stay booleans, and they beat the group_vars file
    if ! ansible-playbook "$REPO/ci/ansible-render.yml" -e "{\"render_dir\": \"$d\", \"tls_post_quantum_only\": $pq,
        \"keycloak_enabled\": $keycloak, \"caddy_local_ca_dir\": \"$ca\"}" > "$d.log" 2>&1; then
        echo "FAIL - ansible render ($name)"; tail -20 "$d.log"; FAILS=$((FAILS + 1)); continue
    fi
    ln -sf "$REPO/setup.sh" "$REPO/firewall.sh" "$d/"   # verify-config.sh expects them next to the configs
    ok "Caddyfile adapts" 'docker run --rm -v "$d/Caddyfile:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" caddy adapt --config /etc/caddy/Caddyfile --validate=false > "$d/caddy.json"'
    ok "docker-compose.yml is valid" '(cd "$d" && touch turn_shared_secret && docker compose config -q)'
    ok "tuwunel.toml parses" 'python3 -c "import sys,tomllib; tomllib.load(open(sys.argv[1],\"rb\"))" "$d/tuwunel.toml"'
    ok "livekit.yaml parses" 'python3 -c "import sys,yaml; yaml.safe_load(open(sys.argv[1]))" "$d/livekit.yaml"'
    ok "JSON files parse" 'jq empty "$d/element-config.json" "$d/wellknown/matrix/server" "$d/wellknown/matrix/client"'
    ok "verify-config.sh passes" '(cd "$d" && bash "$REPO/verify-config.sh")'
    ok "native MatrixRTC: [global.livekit], no lk-jwt" 'grep -q "^\[global.livekit\]" "$d/tuwunel.toml" && ! grep -q "livekit-jwt\|lk-jwt" "$d/docker-compose.yml" "$d/Caddyfile"'
    ok "m.server and tuwunel federation port are 8448" 'grep -q "ci.matrix.test:8448" "$d/wellknown/matrix/server" && grep -q "^server = \"ci.matrix.test:8448\"" "$d/tuwunel.toml"'
    ok "coturn runs as root then drops to nobody" 'grep -q "user: \"0:0\"" "$d/docker-compose.yml" && grep -q "^proc-user=nobody" "$d/coturn.conf"'
    # :443's TLS policy, read from Caddy's adapted JSON
    curves=$(jq -c '[.. | objects | select(has("curves")) | .curves] | unique' "$d/caddy.json" 2>/dev/null)
    if [[ $pq == true ]]; then
        ok ":443 limited to x25519mlkem768 + TLS 1.3" '[[ $curves == "[[\"x25519mlkem768\"]]" ]] && grep -q "^no-tlsv1_2" "$d/coturn.conf"'
    else
        ok ":443 keeps Caddy's default groups" '[[ $curves == "[]" ]] && ! grep -q "^no-tlsv1_2" "$d/coturn.conf"'
    fi
    if [[ $keycloak == true ]]; then
        ok "Keycloak identity provider is configured" 'grep -q "^\[\[global.identity_provider\]\]" "$d/tuwunel.toml"'
    else
        ok "no identity provider" '! grep -q "^\[\[global.identity_provider\]\]" "$d/tuwunel.toml"'
    fi
    if [[ -n $ca ]]; then
        ok "Caddy issues from the local CA; coturn reads its certificate" 'jq -e "[.. | objects | select(.module? == \"internal\")] | length > 0" "$d/caddy.json" && grep -q "certificates/local/ci.matrix.test/" "$d/coturn.conf"'
    else
        ok "Let's Encrypt (ACME) certificates for Caddy and coturn" '! grep -q "local_certs" "$d/Caddyfile" && grep -q "acme-v02.api.letsencrypt.org-directory/ci.matrix.test/" "$d/coturn.conf"'
    fi
done
done
done

echo
if (( FAILS )); then echo "$FAILS check(s) failed (rendered files in $OUT)"; else echo "all renders valid ($OUT)"; fi
exit "$FAILS"
