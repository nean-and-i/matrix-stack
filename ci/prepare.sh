#!/bin/bash
# Prepares a throw-away CI host (GitHub runner) for an end-to-end run of the stack.
#
#   sudo ci/prepare.sh [SRC]
#
# SRC (optional): a stack tree (this repo, or an older release) to install into
#   MATRIX_DIR the way the README does: copy, fill in the YOUR_* placeholders,
#   and point Caddy/coturn at the private CA below. Leave it out when Ansible
#   renders the configs (caddy_local_ca_dir does the same there).
# Always: DOMAIN -> 127.0.0.1 in /etc/hosts, a private CA in MATRIX_DIR/ci-ca
#   (no Let's Encrypt in CI) trusted by the host, Tuwunel and LiveKit through
#   docker-compose.override.yml, which compose loads next to docker-compose.yml.
#
# Env: DOMAIN (ci.matrix.test), MATRIX_DIR (/opt/matrix), ADMIN_EMAIL
set -euo pipefail

DOMAIN=${DOMAIN:-ci.matrix.test}
MATRIX_DIR=${MATRIX_DIR:-/opt/matrix}
ADMIN_EMAIL=${ADMIN_EMAIL:-ci@example.org}
SRC=${1:-}
CA=$MATRIX_DIR/ci-ca

ipv4=$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')
mkdir -p "$MATRIX_DIR"

if [[ -n $SRC ]]; then
    cp -a "$SRC/." "$MATRIX_DIR/"
    rm -rf "$MATRIX_DIR/.git"
    chmod +x "$MATRIX_DIR"/*.sh   # README "Quick Start" step 4
    # README "Quick Start" step 3, on the top-level files and the well-knowns
    find "$MATRIX_DIR" -maxdepth 1 -type f -print0 | xargs -0 sed -i \
        -e "s/YOUR_DOMAIN/$DOMAIN/g" -e "s/YOUR_IPV4/$ipv4/g" -e "s/YOUR_IPV6/::1/g" -e "s/YOUR_EMAIL/$ADMIN_EMAIL/g"
    sed -i "s/YOUR_DOMAIN/$DOMAIN/g" "$MATRIX_DIR"/wellknown/matrix/*
    # Caddy issues from the CI CA (the Ansible template does this for caddy_local_ca_dir)
    awk '{print} /^\temail / {
        print "\tlocal_certs"; print "\tskip_install_trust"
        print "\tpki {"; print "\t\tca local {"; print "\t\t\troot {"
        print "\t\t\t\tcert /ci-ca/root.crt"; print "\t\t\t\tkey /ci-ca/root.key"
        print "\t\t\t}"; print "\t\t}"; print "\t}"; n++ }
        END {exit !n}' "$MATRIX_DIR/Caddyfile" > "$MATRIX_DIR/Caddyfile.ci"
    mv "$MATRIX_DIR/Caddyfile.ci" "$MATRIX_DIR/Caddyfile"
    sed -i 's|/acme-v02.api.letsencrypt.org-directory/|/local/|' "$MATRIX_DIR/coturn.conf"
fi

grep -q " $DOMAIN\$" /etc/hosts || echo "127.0.0.1 $DOMAIN" >> /etc/hosts

if [[ ! -f $CA/root.crt ]]; then
    mkdir -p "$CA"
    # longer than the 7-day intermediate Caddy derives from it
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 \
        -subj "/CN=Matrix stack CI root" -keyout "$CA/root.key" -out "$CA/root.crt" \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign 2>/dev/null
    chmod 600 "$CA/root.key"
    cat /etc/ssl/certs/ca-certificates.crt "$CA/root.crt" > "$CA/bundle.crt"
    cp "$CA/root.crt" /usr/local/share/ca-certificates/matrix-ci.crt
    update-ca-certificates >/dev/null
fi

cat > "$MATRIX_DIR/docker-compose.override.yml" <<'EOF'
# CI only (ci/prepare.sh): certificates come from a private CA, not Let's Encrypt
services:
  caddy:
    volumes:
      - ./ci-ca:/ci-ca:ro
  tuwunel:   # calls the LiveKit API through Caddy
    environment:
      SSL_CERT_FILE: /etc/ssl/certs/ca-certificates.crt
    volumes:
      - ./ci-ca/bundle.crt:/etc/ssl/certs/ca-certificates.crt:ro
  livekit:   # sends its webhook through Caddy
    environment:
      SSL_CERT_FILE: /etc/ssl/certs/ca-certificates.crt
    volumes:
      - ./ci-ca/bundle.crt:/etc/ssl/certs/ca-certificates.crt:ro
EOF

echo "prepared $MATRIX_DIR for $DOMAIN (IPv4 $ipv4, CA $CA/root.crt)"
