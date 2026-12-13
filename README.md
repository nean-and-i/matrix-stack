# Matrix Homeserver — Tuwunel + Caddy + LiveKit + Coturn

Production-ready Matrix chat and **group video** platform using Docker Compose
with Tuwunel (Rust-based Matrix homeserver), Caddy (reverse proxy with automatic
HTTPS), LiveKit (SFU for group video/voice via Element Call), and Coturn (TURN
relay for 1:1 WebRTC calls).

Two defaults apply to new installations, and `update.sh` moves older ones to
them:
- **Native MatrixRTC:** Tuwunel issues the LiveKit call tokens itself; there is
  no lk-jwt-service.
- **Post-quantum TLS:** port 443 accepts only TLS 1.3 with hybrid
  X25519MLKEM768 key exchange. Federation and TURNS run TLS 1.3 and keep
  classical key exchange, so every other server can still connect.

## Architecture

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Architecture-dark.svg">
  <img alt="Architecture: clients reach Caddy over HTTPS; Caddy routes to Tuwunel, Element Web and LiveKit; Tuwunel issues LiveKit call tokens and receives LiveKit's webhook; call media goes straight to LiveKit, 1:1 relays to Coturn" src="Architecture.svg">
</picture>

<details><summary>Diagram source (click to expand)</summary>

The drawings are generated with [Archify](https://github.com/tt-a1i/archify) from
[`Architecture.archify.json`](Architecture.archify.json),
[`CallFlow.archify.json`](CallFlow.archify.json),
[`Migration.archify.json`](Migration.archify.json) and
[`PqcMigration.archify.json`](PqcMigration.archify.json). After editing one,
regenerate its interactive page and both images:

```bash
A=~/.claude/skills/archify   # installed Archify skill
node $A/bin/archify.mjs finalize architecture Architecture.archify.json .archify/matrix-stack.html --quality showcase --json
node $A/bin/export-svg.mjs .archify/matrix-stack.html Architecture.svg light
node $A/bin/export-svg.mjs .archify/matrix-stack.html Architecture-dark.svg dark
# CallFlow: finalize sequence CallFlow.archify.json .archify/callflow.html, export to CallFlow{,-dark}.svg
# Migration: finalize workflow Migration.archify.json .archify/migration.html, export to Migration{,-dark}.svg
# PqcMigration: finalize workflow PqcMigration.archify.json .archify/pqc-migration.html, export to PqcMigration{,-dark}.svg
```

</details>

### Request Routing

```
Client ─── HTTPS :443 ───► Caddy ─┬─ /_matrix/*         ──► Tuwunel :8008
     (TLS 1.3, X25519MLKEM768 only)
                                  ├─ /_synapse/*        ──► Tuwunel :8008 (server IPs only)
                                  ├─ /_tuwunel/*        ──► Tuwunel :8008 (LiveKit webhook, OIDC)
                                  ├─ /livekit-sfu/*     ──► LiveKit :7880 (host)
                                  ├─ /.well-known/*     ──► static files
                                  └─ /*                 ──► Element Web :80

Fed    ─── HTTPS :8448 ──► Caddy ─── /_matrix/*         ──► Tuwunel :8008
     (TLS 1.3, hybrid preferred, classical kept)
```

### Call Flows

**Group calls** (native MatrixRTC): Tuwunel checks room membership, creates the
LiveKit room and signs the call token. No lk-jwt-service is involved.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="CallFlow-dark.svg">
  <img alt="Group call sequence: the client asks Tuwunel for RTC transports and a call token; Tuwunel checks room membership, creates the LiveKit room with its API key and returns a signed token; the client joins LiveKit at /livekit-sfu and sends media over UDP 50000-60000 (TCP 7881 fallback); LiveKit's webhook reports room events to Tuwunel" src="CallFlow.svg">
</picture>

**1:1 calls** go peer to peer over WebRTC, relayed by Coturn TURN/TURNS
(:3478 / :5349) when a direct path fails.

### Key Connections

| From | To | Via | Purpose |
|------|----|----|---------|
| Client | Caddy :443 | HTTPS | All API, call tokens, web UI, SFU signaling |
| Fed servers | Caddy :8448 | HTTPS | Matrix federation |
| Caddy | Tuwunel :8008 | Bridge | `/_matrix/*` `/_tuwunel/*` `/_synapse/*` |
| Caddy | Element Web :80 | Bridge | `/*` (fallback) |
| Caddy | LiveKit :7880 | host.docker.internal | `/livekit-sfu/*` |
| Caddy | .well-known files | File server | `/.well-known/*` |
| Tuwunel | Caddy → LiveKit | host-gateway → :443 | CreateRoom, membership-checked call tokens |
| LiveKit | Caddy → Tuwunel | host → :443 | Webhook: removes callers who left or were banned |
| Client | LiveKit | Direct UDP | Group call media :50000-60000 |
| Client | Coturn | Direct UDP/TCP | 1:1 call TURN relay :3478 / TURNS :5349 |

Every connection to :443 must use TLS 1.3 with X25519MLKEM768. That includes
the two server-to-server paths: Tuwunel → LiveKit (rustls with aws-lc-rs) and
LiveKit → Tuwunel (Go). Both negotiate it by default.

> **SSO / native OIDC**: SSO is **off by default** (`keycloak_enabled: false`).
> When enabled, Tuwunel's native OIDC server activates. The Caddyfile always routes
> `/.well-known/openid-configuration` and `/_tuwunel/*` (also the LiveKit webhook)
> to Tuwunel **ahead of** the static `/.well-known/*` file server (first-match-wins). See
> [docs/keycloak-integration.md](docs/keycloak-integration.md).


### Key Security Measures

- **Post-quantum TLS on :443** — TLS 1.3 + hybrid X25519MLKEM768 only (`tls_pq_strict` in the Caddyfile)
- **TLS 1.3 on :8448 and TURNS :5349** — hybrid preferred, classical groups kept for other servers and TURN clients
- **STUN disabled** (`no-stun` in coturn) — prevents UDP amplification attacks
- **TURNS (TLS)** on :5349 — encrypted TURN relay using Caddy's Let's Encrypt certs
- **Coturn** starts as root only to read `coturn.conf` (640) and the certificate, then runs as `nobody` (`proc-user`)
- **`/_synapse/` admin API** restricted to server IPs only (127.0.0.1, ::1, server public IPs)
- **CORS** narrowed to `/_matrix/*` and `/.well-known/*` paths only
- **LiveKit API (7880)** only reachable from Docker bridge network (172.16.0.0/12)
- **Registration** requires a token (not open)
- **All secrets** file-mounted with 600 permissions
- **HTTPS-only** via Caddy auto-TLS (Let's Encrypt)
- **Docker log rotation** — `json-file` driver with size caps to prevent disk fill
- **Weekly coturn restart** cron for TLS cert renewal

## Prerequisites

- Linux server (Ubuntu 24.04 LTS recommended) with a public IPv4 address
  (IPv6 is optional — the defaults are IPv4-only; `matrix_server_ipv6` is
  commented out in the Ansible vars and coturn ships without an IPv6
  `external-ip`)
- Root or sudo access
- A domain name with a DNS A record pointing to your server (add an AAAA record
  only if you enable IPv6)
- Ports open to the internet: 80, 443, 8448, 3478, 5349, 50000-60000, 60001-65535
- Federation on port 8448, the default. Servers without post-quantum TLS can't
  read `/.well-known/matrix/server` on :443 and fall back to :8448. Any other
  federation port needs a DNS SRV record `_matrix-fed._tcp.YOUR_DOMAIN`.
- Clients with X25519MLKEM768 support for port 443: current Chrome, Firefox
  and Safari (iOS/macOS 26+). Test your Element X devices. Tools that use
  OpenSSL < 3.5 (Ubuntu 24.04's curl, macOS's curl) can't connect; see
  [Health Checks](#health-checks).
- At least 2 GB RAM and 10 GB disk space

### Pre-Deployment Checks

Run these checks before `setup.sh` or `ansible-playbook`:

```bash
# 1) DNS resolution should already match your server
dig +short YOUR_DOMAIN A
dig +short YOUR_DOMAIN AAAA

# 2) Required public ports must not be occupied by another service
#    (the scripts' TLS checks pull curlimages/curl, which has OpenSSL >= 3.5)
sudo ss -lntup | grep -E ':(80|443|8448|3478|5349|7881)\b'

# 3) Server IP sanity
curl -4 ifconfig.me
curl -6 ifconfig.me
```

If you do not use IPv6, remove IPv6-specific values consistently in all config
files instead of leaving `YOUR_IPV6` placeholders.

## Configuration

All configuration uses placeholders that **must be customized** before deployment. Edit these files:

- `setup.sh` (the script also has `DOMAIN`, `SERVER_IP_V4`, `SERVER_IP_V6`, and `ADMIN_EMAIL` variables)
- `Caddyfile`, `docker-compose.yml`, `tuwunel.toml`, `coturn.conf`, `livekit.yaml`, `element-config.json`
- `ansible/inventory/hosts.yml` and `ansible/inventory/group_vars/matrix_servers.yml` (if using Ansible)

`config.env.example` is a reference template only. It is not auto-loaded by
`setup.sh` or `update.sh`.

### Option 1: Manual Setup (Root configs)

1. Edit all files and replace placeholders:

```bash
# Replace YOUR_DOMAIN, YOUR_IPV4, YOUR_IPV6, YOUR_EMAIL throughout:
find . -type f \( -name "*.yml" -o -name "*.conf" -o -name "*.toml" -o -name "Caddyfile" -o -name "*config.json" \) \
  -exec sed -i 's/YOUR_DOMAIN/example.com/g' {} \;
sed -i 's/YOUR_IPV4/1.2.3.4/g' $(find . -type f)
sed -i 's/YOUR_IPV6/2001:db8::1/g' $(find . -type f)
sed -i 's/YOUR_EMAIL/admin@example.com/g' $(find . -type f)
```

2. Deploy:

```bash
sudo ./setup.sh
```

3. Verify deployment with the checks in the Health Checks section below.

### Option 2: Ansible (Recommended for updates)

1. Edit Ansible variables:

```bash
# ansible/inventory/hosts.yml — set your server host, IP, SSH user
# ansible/inventory/group_vars/matrix_servers.yml — set domain, IPs, email
```

   `tls_post_quantum_only: true` (the default) makes :443 post-quantum only.
   For a server that already federates on :443, deploy once with `false`, which
   moves `m.server` to `caddy_federation_port`. Wait 48 hours, then deploy with
   `true`, so remote servers have dropped their cached well-known.

   `caddy_local_ca_dir` (lab and CI only, empty by default) makes Caddy issue
   certificates from a private CA instead of Let's Encrypt; see `ci/prepare.sh`.

2. Deploy:

```bash
cd ansible
ansible-playbook site.yml
```

3. Common rerun patterns:

```bash
# Re-render templates only (requires secrets facts to be available in the run)
ansible-playbook site.yml --tags secrets,config

# Restart and health checks only
ansible-playbook site.yml --tags deploy
```

### What Ansible Automates

- Installs dependencies and Docker
- Generates and preserves Matrix/LIVEKIT/TURN secrets
- Renders all major config files from templates
- Applies UFW firewall rules
- Deploys and health-checks Docker services
- Installs weekly coturn restart cron for TLS certificate refresh
- Checks that :443 negotiates X25519MLKEM768 and refuses classical-only clients

Still manual:
- DNS setup (A/AAAA and optional federation SRV)
- External Keycloak realm/client provisioning (if enabled)

## Quick Start

```bash
# 1. Copy files to the server
scp -r ./* user@your-server:/tmp/matrix-deploy/

# 2. SSH in and prepare
ssh user@your-server
sudo mkdir -p /opt/matrix
sudo cp -r /tmp/matrix-deploy/* /opt/matrix/
cd /opt/matrix

# 3. Parameterize (replace YOUR_* placeholders)
sudo sed -i 's/YOUR_DOMAIN/example.com/g' ./* ./ansible/inventory/*.yml
sudo sed -i 's/YOUR_IPV4/1.2.3.4/g' ./* ./ansible/inventory/*.yml

# 4. Make scripts executable
sudo chmod +x setup.sh firewall.sh update.sh verify-config.sh

# 5. Deploy
sudo ./setup.sh
```

## Services

| Service | Image | Network | Purpose |
|---------|-------|---------|---------|
| **Tuwunel** | `ghcr.io/matrix-construct/tuwunel:latest` | Bridge | Matrix homeserver (Rust), issues LiveKit call tokens |
| **Caddy** | `caddy:latest` | Bridge | Reverse proxy, auto-TLS |
| **Element Web** | `vectorim/element-web:latest` | Bridge | Matrix web client |
| **LiveKit** | `livekit/livekit-server:latest` | Host | SFU for group video/voice |
| **Coturn** | `coturn/coturn:latest` | Host | TURN relay for 1:1 calls |

## Ports

| Port | Protocol | Access | Service |
|------|----------|--------|---------|
| 80 | TCP | Public | Caddy HTTP → HTTPS redirect |
| 443 | TCP+UDP | Public | Caddy HTTPS + QUIC — TLS 1.3, X25519MLKEM768 only |
| 8448 | TCP | Public | Matrix Federation — TLS 1.3, classical kept |
| 3478 | TCP+UDP | Public | Coturn TURN (STUN disabled) |
| 5349 | TCP+UDP | Public | Coturn TURNS — TLS 1.3, classical kept |
| 7880 | TCP | Docker only | LiveKit API/WebSocket |
| 7881 | TCP | Public | LiveKit WebRTC TCP fallback |
| 50000-60000 | UDP | Public | LiveKit SFU media |
| 60001-65535 | UDP | Public | Coturn relay ports |

## File Structure

```
/opt/matrix/
├── docker-compose.yml          # Docker services
├── tuwunel.toml                # Matrix homeserver config
├── Caddyfile                   # Reverse proxy config
├── livekit.yaml                # LiveKit SFU config
├── coturn.conf                 # TURN server config (no-stun)
├── element-config.json         # Element Web client config
├── tuwunel.example.toml        # Upstream Tuwunel reference config
├── config.env.example          # Reference env template (not auto-loaded)
├── setup.sh                    # Initial server setup
├── update.sh                   # Image update: breaking-change probe, backup, auto-rollback, migrations
├── Architecture.archify.json   # Diagram source (Archify) → Architecture.svg / Architecture-dark.svg
├── CallFlow.archify.json       # Diagram source → CallFlow.svg / CallFlow-dark.svg (group call)
├── Migration.archify.json      # Diagram source → Migration.svg / Migration-dark.svg (livekit-native.sh)
├── PqcMigration.archify.json   # Diagram source → PqcMigration.svg / PqcMigration-dark.svg (pqc-migrate.sh)
├── pqc-migrate.sh              # Post-quantum TLS: status, migration of older installs, revert
├── livekit-native.sh           # Migrate stacks set up with lk-jwt-service to native MatrixRTC
├── firewall.sh                 # UFW firewall management
├── verify-config.sh            # Pre-deploy config validator
├── check-turn-config.sh        # TURN config runtime check
├── test-turn.sh                # TURN relay allocation test
├── test-stun-check.py          # STUN-hardening check (expects no response)
├── turn_shared_secret          # Generated TURN secret (600)
├── registration_token          # Generated registration token (600)
├── livekit_api_key             # Generated LiveKit API key (600)
├── livekit_api_secret          # Generated LiveKit API secret (600)
├── wellknown/
│   └── matrix/
│       ├── server              # Federation delegation
│       └── client              # Client discovery
├── docs/
│   └── keycloak-integration.md # External Keycloak SSO guide
├── tests/                      # Script tests with a fake docker CLI (bash tests/*.test.sh)
├── ci/                         # End-to-end test kit used by .github/workflows/ci.yml
├── .github/workflows/ci.yml    # CI pipeline (see "Continuous Integration")
├── TODO.md                     # Roadmap / known limitations
└── ansible/                    # Ansible automation
    ├── site.yml                # Main playbook
    ├── inventory/
    │   ├── hosts.yml
    │   └── group_vars/
    │       └── matrix_servers.yml
    └── roles/
        ├── common/             # System packages
        ├── docker/             # Docker install
        ├── secrets/            # Secret generation
        ├── firewall/           # UFW rules
        ├── matrix_config/      # Template rendering
        └── deploy/             # Docker Compose deploy
```

## Continuous Integration

`.github/workflows/ci.yml` runs on every push to `main`, on pull requests and on
demand:

| Job | What it checks |
|-----|----------------|
| `lint` | bash syntax, ShellCheck (errors block), actionlint, JSON/TOML/YAML parsing, `docker compose config`, `caddy adapt`, `verify-config.sh`, Ansible syntax |
| `unit` | `tests/*.test.sh` with a fake docker CLI |
| `render` | Ansible templates for every combination of `tls_post_quantum_only`, `keycloak_enabled` and `caddy_local_ca_dir`, each validated (`ci/render-ansible.sh`) |
| `e2e-fresh` | `setup.sh` on a new runner, then `update.sh --yes` |
| `e2e-upgrade` | an older release (lk-jwt-service, TLS without post-quantum, old coturn config) brought up to date by `update.sh`, then `pqc-migrate.sh enforce --now`, `revert` and `enforce` again |
| `e2e-ansible` | `ansible-playbook site.yml` on the runner, run twice (secrets must stay the same) |

The e2e jobs run the real containers on the runner. `DOMAIN` (`ci.matrix.test`)
resolves to 127.0.0.1, and a private CA replaces Let's Encrypt (`ci/prepare.sh`).
After each install `ci/e2e-check.sh` tests the stack as a client would:

- every container runs, and coturn runs as nobody
- TLS on each port: :443 accepts only post-quantum TLS 1.3; :8448 and :5349
  accept TLS 1.3 only, classical key exchange allowed
- the well-known files, CORS and security headers, and Element Web
- registration needs the token; login, rooms and messages work
- native MatrixRTC: transports, LiveKit token for room members only, the LiveKit
  room exists, and the webhook rejects unsigned calls
- TURN allocations over UDP, TCP and TLS with the credentials Tuwunel issues,
  and unauthenticated STUN gets no answer
- the federation endpoints, plus `verify-config.sh`, `firewall.sh check`,
  `pqc-migrate.sh status/auto` and `update.sh check`

Run it on any disposable Ubuntu 24.04 VM:
`sudo ci/prepare.sh "$PWD" && (cd /opt/matrix && sudo ./setup.sh) && sudo -E ci/e2e-check.sh`.

## Operations

### View Logs
```bash
cd /opt/matrix
docker compose logs -f                # All services
docker compose logs -f tuwunel        # Homeserver
docker compose logs -f caddy          # Reverse proxy
docker compose logs -f livekit        # SFU
docker compose logs -f coturn         # TURN server
```

### Service Management
```bash
docker compose up -d          # Start
docker compose down           # Stop
docker compose restart        # Restart all
docker compose ps             # Status
docker compose pull           # Update images
```

### Safe Updates

Use `update.sh` to move every container to its latest image (and after replacing
config files from a newer repository revision):

```bash
cd /opt/matrix
sudo ./update.sh check            # pull + breaking-change probe only, restarts nothing
sudo ./update.sh                  # update; rolls back automatically if health checks fail
sudo ./update.sh rollback [DIR]   # restore the newest (or given) backup
```

`update.sh` creates a timestamped backup under `/opt/matrix/backups/` (configs,
secrets, the Caddy volumes and, when the tuwunel image changes, a snapshot of
`tuwunel_data` taken with tuwunel stopped), pins the running images as
`matrix-rollback/<service>:<timestamp>`, preserves existing secrets and
regenerates missing ones, and validates the configuration. It then pulls and
starts each changed image next to the old one, with no network access and the
live config. A config warning or error that only the new image logs (unknown,
renamed or missing keys, a failed `caddy validate`) or a major version change
stops the update until you pass `--force`. After deploying, it checks every
container, the internal and public client API and LiveKit, and rolls back on
failure (`--no-rollback` keeps the new version).

A rollback that restores `tuwunel_data` discards anything written since the
backup. Backups and pinned images are kept until you delete them.

After a healthy update, `update.sh` brings an older installation to the
current defaults. Each step checks its result and reverts on failure without
undoing the update:

1. **Coturn repair**, applied with the update itself and covered by its
   rollback. Coturn starts as root and drops to `nobody`, and a stray
   `tcp-proxy-port` is removed. Without this, the coturn image (which runs as
   `nobody`) couldn't read `coturn.conf` and silently ran on defaults: no TURN
   secret, STUN on, no TURNS. A second `external-ip` line and `no-cli`, which
   coturn 4.18+ rejects, are removed too.
2. **Native MatrixRTC.** If lk-jwt-service is still configured, it runs
   `livekit-native.sh apply --yes`. The update's health check ignores
   lk-jwt-service meanwhile: current images crash-loop on the old settings.
3. **Post-quantum TLS.** It runs `pqc-migrate.sh auto`, which takes the next
   pending step: it moves federation to :8448 on one update and enforces
   post-quantum TLS on the first update at least 48 hours later. After a
   manual `pqc-migrate.sh revert`, it leaves post-quantum TLS off.

`--no-migrate` skips steps 2 and 3. The scripts must sit next to `update.sh`.

### Post-Quantum TLS

New installations are post-quantum from the start. The Caddyfile imports
`tls_pq_strict` on :443, the federation block and `coturn.conf`
(`no-tlsv1_2`) set TLS 1.3, and `m.server` points at :8448. An older
installation gets there through `update.sh`, or by hand with
`pqc-migrate.sh`:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="PqcMigration-dark.svg">
  <img alt="Post-quantum migration: update.sh runs pqc-migrate.sh auto; while federation still uses :443, the federation step moves m.server to :8448 and verifies it; 48 hours later enforce checks the SRV rule and the native MatrixRTC paths, makes :443 TLS 1.3 + X25519MLKEM768 only and :8448 / TURNS TLS 1.3, then verifies; a failed check restores the files; a manual revert keeps post-quantum off until enforce is run again" src="PqcMigration.svg">
</picture>

```bash
sudo ./pqc-migrate.sh status       # key exchanges each TLS port accepts (read-only)
sudo ./pqc-migrate.sh auto         # the next pending step (what update.sh runs)
sudo ./pqc-migrate.sh federation   # step 1: m.server -> federation port, then wait 48h
sudo ./pqc-migrate.sh enforce      # step 2: :443 TLS 1.3 + hybrid only; :8448 and TURNS TLS 1.3
sudo ./pqc-migrate.sh revert       # undo the last step; update.sh then leaves PQ off
```

- **Federation port.** Read from the Caddyfile's `YOUR_DOMAIN:<port>` site
  block (8448 by default, `caddy_federation_port` in Ansible). Federation moves
  there first because that port keeps classical key exchange, so servers
  without post-quantum support can still federate.
- **48-hour wait.** Remote servers may cache `/.well-known/matrix/server` for
  up to 48 hours.
- **Non-default port.** `enforce` refuses a federation port other than 8448
  unless a matching SRV record `_matrix-fed._tcp.YOUR_DOMAIN` exists.
- **Backups and automatic revert.** Each step backs up the files it edits,
  checks the result from a client's point of view, and reverts if a check
  fails.
- **Clients.** After `enforce`, clients whose TLS library lacks X25519MLKEM768
  (older mobile OS versions, OpenSSL < 3.5 tools) can no longer reach port
  443. Test Element X and Element Call.

| Key exchange | :443 after `enforce` | :8448, TURNS :5349 |
|---|---|---|
| Hybrid X25519MLKEM768 | only option | preferred |
| Hybrid SecP256r1MLKEM768 / SecP384r1MLKEM1024 | not possible: Caddy can't select them | not possible |
| Pure ML-KEM (MLKEM768 / MLKEM1024) | not possible: Go crypto/tls has no such group | not possible |
| Classical X25519 / P-256 | refused | accepted |
| TLS 1.2 | refused | refused |

`status` probes each of these on the live server. The probes of TURNS turn off
ALPN (`--no-alpn`), because coturn refuses curl's HTTP ALPN with an alert that
would look like a refused handshake.

With native MatrixRTC, two server-to-server paths also cross port 443:
Tuwunel → LiveKit API (rustls with aws-lc-rs, prefers X25519MLKEM768) and
LiveKit → Tuwunel webhook (Go, X25519MLKEM768 by default). `enforce` checks
both before switching. Afterwards it checks that both still connect with the
hybrid group and refuse classical-only key exchange. `revert` undoes only this
script's own edits in `tuwunel.toml` and the Caddyfile, so reverting an old
backup never brings back the lk-jwt-service config.

Post-quantum certificates, call media (DTLS-SRTP) and Matrix end-to-end
encryption are not covered: no client supports them yet, or they are outside
the server's control.

### Secret Rotation Notes

By default, reruns preserve existing secrets. To rotate a specific secret,
replace the corresponding file and redeploy:

- `turn_shared_secret`
- `registration_token`
- `livekit_api_key`
- `livekit_api_secret`

After rotation, restart affected services (`tuwunel`, `coturn`, `livekit`)
or run `docker compose up -d`. The LiveKit key and secret are also written
into `tuwunel.toml` (`[global.livekit]`) and the key into the `webhook` of
`livekit.yaml`: replace them there too, and restart (a reload is refused).

### Firewall Management
```bash
sudo ./firewall.sh            # Apply all rules
sudo ./firewall.sh status     # Show current rules
sudo ./firewall.sh check      # Verify required rules
```

## Health Checks

Port 443 needs a TLS client with X25519MLKEM768, which means OpenSSL 3.5+ or
a current browser. The curl of Ubuntu 24.04 and macOS fails the handshake.
`pqcurl` below runs a current curl in Docker:

```bash
alias pqcurl='docker run --rm --network host curlimages/curl:latest'
pqcurl -s https://YOUR_DOMAIN/_matrix/client/versions | jq
pqcurl -s https://YOUR_DOMAIN:8448/_matrix/federation/v1/version | jq
pqcurl -s https://YOUR_DOMAIN/.well-known/matrix/server | jq
pqcurl -s https://YOUR_DOMAIN/.well-known/matrix/client | jq
sudo ./pqc-migrate.sh status      # key exchanges and TLS versions per port
```

### Validation Workflow

Run these in order after first deploy or after major config changes:

```bash
cd /opt/matrix

# Static config sanity
sudo ./verify-config.sh

# Firewall rule validation
sudo ./firewall.sh check

# TURN runtime checks
sudo ./check-turn-config.sh
sudo ./test-turn.sh

# STUN hardening check (expect no STUN response)
python3 ./test-stun-check.py
```

## Configuration Notes

### Element Call (MatrixRTC)
Tuwunel issues the call tokens itself (native MatrixRTC, Tuwunel 2.1+);
LiveKit is the SFU. The call flow:
1. The client asks Tuwunel for the call transports (`/_matrix/client/.../rtc/transports`;
   `org.matrix.msc4195.stable` in `/_matrix/client/versions` says native mode is on)
2. The client requests a LiveKit token from Tuwunel; Tuwunel checks that the
   user is joined to the room, creates the LiveKit room and signs the token
3. The client connects to the LiveKit SFU (`wss://YOUR_DOMAIN/livekit-sfu`) for media
4. LiveKit reports room events to Tuwunel (`webhook` in `livekit.yaml` →
   `/_tuwunel/livekit/webhook`), so callers who left or were banned lose access
   at once instead of when their token expires (1 hour)

The pieces: `[global.livekit]` in `tuwunel.toml` (url, api_key, api_secret;
the url must equal the `rtc_transports` entry's url), the `webhook` in
`livekit.yaml`, and `extra_hosts: YOUR_DOMAIN:host-gateway` on tuwunel in
`docker-compose.yml`, because Tuwunel calls the LiveKit API at its public URL
through Caddy. There is no lk-jwt-service and no `rtc_foci` in
`.well-known/matrix/client`.

Clients: Element Call 0.28.1+ (call.element.io is current), Element X 26.11+.
Older clients cannot join group calls.

Users of other servers can join calls and receive audio/video. To let them
send media through this SFU (your bandwidth) — needed for servers without
their own LiveKit — list their servers in `remote_publish_servers` under
`[global.livekit]`, e.g. `['^example\.org$']`, then restart tuwunel.

`use_exclusively: true` in `element-config.json` forces all calls through
Element Call (both 1:1 and group). Remove it to use legacy VoIP for 1:1 calls.

#### Migrating a stack set up with lk-jwt-service
`livekit-native.sh` switches a running server that still uses lk-jwt-service.
Nothing changes until `apply`, and a failed deploy or check restores the backup:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Migration-dark.svg">
  <img alt="Upgrade workflow: analyse checks and shows the diff; problems stop the run with nothing changed; apply backs up to backups/livekit-native_*, writes the changed configs, removes lk-jwt and restarts, then verifies msc4195 and LiveKit reachability; on success the stack runs native MatrixRTC, on a failed deploy or check the backup is restored and lk-jwt-service comes back; revert [DIR] restores manually" src="Migration.svg">
</picture>

```bash
sudo ./livekit-native.sh            # analyse: checks + the exact diff of every proposed change
sudo ./livekit-native.sh apply      # back up, change, redeploy, verify; reverts itself on failure
sudo ./livekit-native.sh revert     # restore the backup, bring lk-jwt-service back
```

It needs Tuwunel 2.1+ and the current `update.sh` next to it.

### TURN (Coturn)
Coturn provides authenticated TURN relay for NAT traversal. STUN is disabled
(`no-stun`) to prevent UDP amplification attacks (Shadowserver CVE). Clients
still get mapped-address discovery through TURN allocations.

- **Startup as root.** The coturn image runs as `nobody`, which can't read
  `coturn.conf` (640) or Caddy's certificates. `docker-compose.yml` starts
  coturn as root (`user: "0:0"`), and `proc-user` / `proc-group` in
  `coturn.conf` drop it to `nobody` after start-up.
- **Silent fallback.** If coturn can't read its config, its log says `Cannot
  find config file` and it runs on defaults.
- **Never set `tcp-proxy-port`.** It turns TCP :3478 into a PROXY-protocol
  port and silently disables the TLS listener on :5349.
- **TLS versions.** `no-tlsv1_2` makes TLS 1.3 the minimum. `no-tlsv1` and
  `no-tlsv1_1` no longer exist in coturn, and TLS 1.0/1.1 are off by default.

### Secrets
All secrets are auto-generated by `setup.sh` (or Ansible `secrets` role):
- **TURN secret** — shared between Tuwunel and Coturn via file mount
- **Registration token** — required for new user signup
- **LiveKit API key/secret** — shared by Tuwunel (`[global.livekit]`) and the LiveKit SFU

The Keycloak client secret is **not** auto-generated — it is supplied via the
`keycloak_client_secret` Ansible variable (or a mounted file for manual setups).
See [docs/keycloak-integration.md](docs/keycloak-integration.md).

### Display Names
`new_user_displayname_suffix = ""` in `tuwunel.toml` suppresses Tuwunel's
default 💕 suffix on new users' display names. Set a value to restore it.

## 👤 User Registration

To register a new user, use a Matrix client (like Element) with:
- **Homeserver**: https://YOUR_DOMAIN
- **Registration Token**: (found in `/opt/matrix/registration_token`)

Or use the command line:
```bash
# Using curl to register (replace USERNAME, PASSWORD, and TOKEN)
pqcurl -X POST "https://YOUR_DOMAIN/_matrix/client/r0/register" \
  -H "Content-Type: application/json" \
  -d '{
    "username": "yourname",
    "password": "yourpassword",
    "auth": {
      "type": "m.login.registration_token",
      "token": "YOUR_REGISTRATION_TOKEN"
    }
  }'
```

## 🌐 Federation Testing

Check if your server is visible to the Matrix federation:
```bash
# From any machine
curl https://federationtester.matrix.org/api/report?server_name=YOUR_DOMAIN
```

## 🔍 Troubleshooting

### Services won't start
```bash
# Check Docker logs
docker compose logs

# Ensure ports aren't already in use
netstat -tulpn | grep -E ":(80|443|3478|5349|8448)"

# Restart Docker
systemctl restart docker
docker compose up -d
```

### HTTPS certificate issues
```bash
# Check Caddy logs
docker compose logs caddy

# Ensure DNS records are correct
dig YOUR_DOMAIN A
dig YOUR_DOMAIN AAAA

# Verify port 80 is accessible (required for Let's Encrypt)
curl -I http://YOUR_DOMAIN
```

### TURN/STUN not working (1:1 calls)
```bash
# Check coturn logs
docker compose logs coturn

# Verify UDP ports are open
nc -u -v YOUR_DOMAIN 3478

# Check firewall
ufw status
```

### Group video calls not working
```bash
# Check LiveKit and Tuwunel logs
docker compose logs livekit
docker compose logs tuwunel | grep -i livekit

# Tuwunel has native MatrixRTC on (lists org.matrix.msc4195.stable)
pqcurl -s https://YOUR_DOMAIN/_matrix/client/versions | jq '.unstable_features["org.matrix.msc4195.stable"]'

# Verify LiveKit WebSocket proxy through Caddy (expects "OK")
pqcurl -i https://YOUR_DOMAIN/livekit-sfu/

# Webhook route reaches Tuwunel (401 without a LiveKit signature; 404 = not routed)
pqcurl -s -o /dev/null -w '%{http_code}\n' -X POST https://YOUR_DOMAIN/_tuwunel/livekit/webhook

# Both server-to-server paths still negotiate post-quantum TLS
sudo ./pqc-migrate.sh status

# Old clients (Element X < 26.11, Element Call <= 0.28.0) cannot join native
# group calls - update the app first

# Watch LiveKit logs during a call
docker compose logs -f livekit
```

### Federation not working
```bash
# Check federation port (classical TLS 1.3 is fine here)
curl https://YOUR_DOMAIN:8448/_matrix/federation/v1/version

# m.server must name the federation port
pqcurl -s https://YOUR_DOMAIN/.well-known/matrix/server

# Needed only if federation is not on 8448
dig +short SRV _matrix-fed._tcp.YOUR_DOMAIN
```

### A client or tool can't connect after post-quantum TLS
The TLS handshake on :443 fails (`handshake failure`, curl exit 35) when the
client lacks X25519MLKEM768. Update the app or OS, or use a current browser.
To allow classical key exchange again, run `sudo ./pqc-migrate.sh revert`, or
deploy with `tls_post_quantum_only: false` in Ansible.

### TURNS (:5349) refuses connections
```bash
docker logs coturn 2>&1 | grep -iE 'config file|certificate|private key'
```
- **`Cannot find config file`:** coturn can't read `coturn.conf`. Add
  `user: "0:0"` to the coturn service and `proc-user=nobody` /
  `proc-group=nogroup` to `coturn.conf`, or run `sudo ./update.sh`.
- **No error at all:** look for `tcp-proxy-port` in `coturn.conf` and remove
  it.

## Documentation

- **Keycloak SSO Integration**: [docs/keycloak-integration.md](docs/keycloak-integration.md)
- **Tuwunel**: https://github.com/matrix-construct/tuwunel
- **LiveKit**: https://docs.livekit.io/realtime/self-hosting/deployment/
- **Element Call**: https://github.com/element-hq/element-call
- **Tuwunel MatrixRTC (native LiveKit)**: https://matrix-construct.github.io/tuwunel/calls/matrix_rtc/native.html
- **Matrix Spec**: https://spec.matrix.org/
- **Caddy**: https://caddyserver.com/docs/
- **Coturn**: https://github.com/coturn/coturn
- **Docker Compose**: https://docs.docker.com/compose/

## Support

- Matrix Homeserver Admin Room: #tuwunel:matrix.org
- Matrix Spec: https://matrix.org/docs/
- Federation Tester: https://federationtester.matrix.org/

## License

This setup configuration is licensed under GPL-3.0. See LICENSE file for details.

---

Configure `YOUR_DOMAIN`, `YOUR_IPV4`, `YOUR_IPV6`, and `YOUR_EMAIL` in all
configuration files before deployment.
