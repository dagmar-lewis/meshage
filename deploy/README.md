# deploy/ — self-hosting configs for meshage

Everything an operator needs to run the relay (and optionally the push
gateway): one Docker image serves as both the default relay and your own
self-hosted instance (PLAN §7). Docs live in [docs/self-host-guide.md](../docs/self-host-guide.md)
— the step-by-step guide — with the wire-level background in
[docs/protocol-spec.md](../docs/protocol-spec.md).

| File | Purpose |
|---|---|
| `docker-compose.yml` | relay + push-gateway + Caddy + coturn (STUN/TURN for calls, M6), built from the repo root |
| `Caddyfile` | Let's Encrypt TLS for a domain, reverse-proxying the relay |
| `funnel-setup.sh` | Tailscale Funnel path for home boxes without port forwarding |
| `.env.example` | every environment variable, with defaults and comments |
| `apns/AuthKey.p8` | (you create this) APNs token-signing key, mounted read-only |

## Exposure modes

All three expose the same relay; pick one. The app only ever sees an HTTPS
relay URL — exposure mode is invisible to the protocol.

| Mode | Host | Requires | Choose when | Reference |
|---|---|---|---|---|
| **1. VPS + domain + Caddy** (recommended) | ~$5–10/mo VPS | a domain you control, ports 80/443 open | Standard server, any scale, simplest TLS | [self-host guide, Option A](../docs/self-host-guide.md#option-a--vps--domain--caddy-recommended) |
| **2. Tailscale Funnel** | home box / NAS | Tailscale installed; **no port forwarding**; ports limited to 443/8443/10000 | Home server, zero router config | [self-host guide, Option B](../docs/self-host-guide.md#option-b--tailscale-funnel-home-box-no-port-forwarding) |
| **3. Port-forward + Caddy** | home box / VPS | router port-forward of 80/443 + a domain | You already forward ports or have no Funnel | [self-host guide, Option C](../docs/self-host-guide.md#option-c--port-forward--caddy) |

Mode 1 is what the compose stack and Caddyfile are tuned for; modes 2 and 3
reuse the same `.env` and images.

## Known limits (pre-v5)

- **Per-IP buckets are shared by all clients behind one proxy — but they are
  only a backstop now.** Post-auth message limits key on the *routing ID*
  (`RELAY_IDENTITY_MESSAGE_BURST` / `..._REFILL_PER_SEC`, plus per-identity
  fetch/ephemeral buckets and the daily cap), so clients behind Caddy or
  Funnel are limited individually. The relay honors `X-Forwarded-For` from
  trusted proxies (loopback/private by default; extend with
  `RELAY_TRUSTED_PROXIES`, e.g. `100.64.`). The remaining coarse per-IP
  buckets (`POST /register`, blob GET/PUT, pre-auth WebSocket frames) still
  share one bucket per proxy IP — raise them in `deploy/.env` if a busy relay
  trips them (PLAN-v5 §5.3).

## Quickstart (Option A)

All paths resolve against `deploy/` (the compose file's directory), so operator
state stays in this folder regardless of your cwd. Run Compose from the
**repository root** so the build context `..` is unambiguous:

```sh
git clone <this-repo> && cd meshage

# 1. Configure
cp deploy/.env.example deploy/.env
$EDITOR deploy/.env            # set RELAY_PUBLIC_URL, generate the secrets (see REQUIRED block in the file)
$EDITOR deploy/Caddyfile       # replace chat.example.com with your domain

# 2. Point DNS at the server (A/AAAA record), open firewall ports 80 + 443

# 3. Build and start
docker compose -f deploy/docker-compose.yml up -d --build

# 4. Watch Caddy issue the Let's Encrypt certificate
docker compose -f deploy/docker-compose.yml logs -f caddy

# 5. Verify
curl https://chat.example.com/health
```

Paste the relay URL into the app (Settings → Relay). Full step-by-step
instructions, Option B/C, and troubleshooting: [docs/self-host-guide.md](../docs/self-host-guide.md).

## Push notifications (optional)

iOS cannot deliver notifications to a killed app without APNs, so push needs
a small gateway next to the relay (PLAN §8). The compose stack runs it
automatically; it requires one Apple Developer artifact:

1. In the [Apple Developer portal](https://developer.apple.com/account/resources/identifiers/list) create an **APNs Auth Key (.p8)** and note its **Key ID** and your **Team ID**.
2. Put the key at `deploy/apns/AuthKey.p8` — the mount **fails confusingly if the file is missing** (Docker creates a directory instead), so create it before `docker compose up`.
3. Fill the `APNS_*` values in `deploy/.env` (`APNS_TOPIC` defaults to `app.meshage`; `APNS_ENVIRONMENT` is `sandbox` for Xcode builds, `production` for TestFlight/App Store).

Skipping push is fine and documented: users get messages when they open the
app — the same tradeoff as Matrix homeservers without Sygnal (PLAN §8). If
you skip it, comment out the `AuthKey.p8` mount in `docker-compose.yml`.

## Operations: readiness, metrics, admin

**`/health` vs `/ready`.** `GET /health` is liveness — the process serves.
`GET /ready` is readiness — it takes a SQLite write and checks the free-space
watermark, returning `{"ready":<bool>,"reasons":[...]}` (HTTP 503 when
degraded). The compose `healthcheck` for the relay runs `relay --healthcheck`
(probes `/ready` on `RELAY_PORT`, exit code is the verdict), so Docker
restarts a wedged relay; caddy runs `caddy validate --config
/etc/caddy/Caddyfile`. The push gateway has **no** healthcheck — the Swift
slim runtime image contains neither `curl` nor `wget` and we do not edit its
Dockerfile to add one; probe it manually with the caddy container's busybox
`wget` if needed:

```sh
docker compose -f deploy/docker-compose.yml exec caddy \
  wget -qO- http://push-gateway:8081/health
```

Every service also runs under conservative resource limits (`mem_limit`:
relay 1g, gateway 256m, caddy 128m, coturn 128m — tune per box) and JSON log
rotation (`max-size: 10m`, `max-file: 5`) so a flood cannot fill the disk
with logs. coturn is pinned to a specific upstream version tag; bump it
deliberately.

**Metrics and dashboard:** `GET /metrics` — Prometheus text format. Needs
`X-Admin-Token: $RELAY_ADMIN_TOKEN` or `$RELAY_ADMIN_READ_TOKEN` unless
`RELAY_METRICS_PUBLIC=true`. Import
`observability/grafana-dashboard.json` into Grafana and load
`observability/alerts.yml` into Prometheus; point Prometheus at `/metrics`
with the read token header (or scrape via a small proxy).

**Admin: `RELAY_ADMIN_TOKEN` + `/admin/*`** — unset, the surface does not
exist. `RELAY_ADMIN_TOKEN` is read/write; optional
`RELAY_ADMIN_READ_TOKEN` is read-only (GET + `/metrics`, no mutations).
Every mutation writes an audit row (`GET /admin/audit`):

| Endpoint | Body | Effect |
|---|---|---|
| `GET /admin/stats` | — | uptime, sessions, registrations, inbox depths/bytes, blob bytes, free space, bans, blocks, open reports, PoW/signed-challenge status, draining |
| `POST /admin/ban` | `{"routingID":"<64 hex>","reason":"...","durationSeconds":3600?}` | bans the identity (optional temporary), closes its live sessions |
| `POST /admin/unban` | `{"routingID":"<64 hex>"}` | lifts a ban (404 if absent) |
| `GET /admin/bans` | — | current (including unexpired temporary) bans |
| `POST /admin/shadow-ban` / `shadow-unban` + `GET /admin/shadow-bans` | `{"routingID":"<64 hex>","reason":"..."}` | accept-and-drop sender: sender still sees `relayReceived`; nothing stored/pushed, socket stays open |
| `GET /admin/reports` + `POST /admin/reports/{id}/resolve` | `{"status":"resolved"\|"dismissed"}` | signed abuse-report queue |
| `GET /admin/audit`, `/admin/config`, `/admin/sessions`, `/admin/inbox/{routingID}` | — | operator audit trail, redacted effective config, live routing IDs, per-inbox inspection (bytes/quarantined/per-sender/oldest age) |
| `GET/POST /admin/settings` | `{"powDifficulty":12,"inboxEviction":"drop-oldest"}` | runtime PoW/eviction overrides (no restart) |
| `POST /admin/drain` / `POST /admin/resume` | — | maintenance drain: `/ready` 503, refuses new sockets, closes live sessions with retry hint |
| `GET/PUT/DELETE /admin/quotas/{routingID}` | `{"maxInbox":...,"maxInboxBytes":...,"maxPerSenderUnacked":...,"dailyMessageLimit":...}` | per-identity quota overrides (`GET /admin/quotas` lists) |
| `POST /admin/rotate-identity` | — | rotates relay identity at runtime; challenge carries signed `relayRotations` chain so pinned clients follow |
| `POST /admin/prune` | — | runs the TTL sweep now, returns deleted counts |
| `DELETE /admin/registrations/{routingID}` | — | forgets a registration (204/404) |

```sh
curl -s -H "X-Admin-Token: $RELAY_ADMIN_TOKEN" https://chat.example.com/admin/stats
curl -s -X POST -H "X-Admin-Token: $RELAY_ADMIN_TOKEN" https://chat.example.com/admin/drain
curl -s -X POST -H "X-Admin-Token: $RELAY_ADMIN_TOKEN" https://chat.example.com/admin/resume
```

**Maintenance CLI (online, before Vapor boots):**

```sh
# consistent snapshot while the relay is serving (SQLite online backup API,
# blobs, relay-identity.json, SHA-256 manifest):
docker compose -f deploy/docker-compose.yml exec relay \
  relay --backup /data/backup-snapshots/$(date +%Y%m%d-%H%M%S)
# verify checksums:
docker compose -f deploy/docker-compose.yml exec relay \
  relay --verify /data/backup-snapshots/20261226-120000
# restore into the volume (stop the relay first; --force overwrites relay.db):
docker compose -f deploy/docker-compose.yml stop relay
docker run --rm -v meshage_relay-data:/data meshage-relay:local \
  relay --restore /data/backup-snapshots/20261226-120000 --force
docker compose -f deploy/docker-compose.yml start relay
```

**Signed HTTP fallback API** (`/api/send`, `/api/inbox`, `/api/ack`,
`/api/status`) and **hosted contact cards** (`PUT /card/:routingID`,
`GET /c/:routingID`) are documented in
[docs/protocol-spec.md](../docs/protocol-spec.md#21-relay-features-and-hardening-additive-v1).

**Observability:** see [`observability/`](observability/) — Grafana dashboard
JSON and Prometheus alert rules for relay down/readiness, free space, inbox
depth, route latency, rejections and push-hook failures.

## Data and backup

State lives in three named volumes (project name is pinned to `meshage` in
the compose file):

| Volume | Contents | Back up? |
|---|---|---|
| `meshage_relay-data` | `relay.db` (+ `relay.db-wal`), `blobs/`, `relay-identity.json` — see below | yes, and keep `relay-identity.json` |
| `meshage_push-data` | device-token registrations (fingerprint → APNs token) | recommended |
| `meshage_caddy_data` | Let's Encrypt certs + ACME account | optional — Caddy re-issues automatically |

What is inside the relay volume:

- **`relay.db` + `relay.db-wal`** — one SQLite database (WAL mode) holding
  registrations, inboxes, bans and quota counters. On first start after
  upgrading from a pre-SQLite relay, legacy files are imported into the
  database automatically — no manual migration.
- **`blobs/`** — attachment blobs, TTL-cleared (7 days default) and
  optionally deleted N seconds after first download
  (`RELAY_BLOB_DELETE_AFTER_FETCH_SECONDS`).
- **`relay-identity.json`** — the relay's P-256 signing key. The relay signs
  its WebSocket challenge with it; clients that pinned the key **refuse to
  connect** if it changes, until the user resets the pin in the app. Losing
  this file is the expensive failure mode — back it up.

Back up the relay volume with the relay **stopped** (so the WAL is quiescent)
and always copy `relay.db` *and* `relay.db-wal` *and* `blobs/` *and*
`relay-identity.json` together:

```sh
docker compose -f deploy/docker-compose.yml stop relay
docker run --rm \
  -v meshage_relay-data:/backup/relay:ro \
  -v meshage_push-data:/backup/push:ro \
  -v meshage_caddy_data:/backup/caddy:ro \
  -v "$PWD":/out \
  alpine tar czf /out/meshage-volumes.tar.gz /backup
docker compose -f deploy/docker-compose.yml start relay
```

Inboxes and blobs are recoverable in the loose sense that the *server* can't
read them — a lost relay volume means messages queued while peers were
offline are gone, exactly like any store-and-forward server. Clients still
hold delivered history.

Restore by untarring into fresh volumes with the same names before
`docker compose up`. Verify the names first: `docker volume ls | grep meshage`.

## Upgrades

```sh
git pull
docker compose -f deploy/docker-compose.yml up -d --build
```

Data volumes persist across rebuilds; the relay migrates/starts with existing
inboxes — upgrading from a pre-SQLite relay imports the legacy file-based
inboxes into `relay.db` on first start (see Data and backup above; take a
backup first). `--build` is required after a `git pull` — the images are built
locally, not pulled from a registry. Watch for protocol-version notes in
release messages: envelopes carry `v: 1` and clients/relays reject mismatched
versions (see [docs/protocol-spec.md](../docs/protocol-spec.md), protocol
versioning).

Rollback: `git checkout <previous-tag>` then the same `up -d --build`.

## Hardening notes

- Firewall everything except 22/80/443. The relay's non-TLS debug port 8080
  is loopback-bound by default (`"127.0.0.1:8080:8080"` in
  `docker-compose.yml`) — Caddy is the public entry; delete the mapping if
  you don't debug from the host.
- Keep `deploy/.env` and `deploy/apns/` out of git (`.env` is already
  git-ignored; consider adding `deploy/apns/` before committing).
- The push gateway has no public port; don't add one (see the comment in
  `docker-compose.yml`).
- The secrets in `.env` (`RELAY_PUSH_SHARED_SECRET`/`GATEWAY_SHARED_SECRET`
  pair, `TURN_SECRET`, and `RELAY_ADMIN_TOKEN` if you enable the admin
  surface) must each be independent 32-hex values (`openssl rand -hex 32`).
- Set `RELAY_ADMIN_TOKEN` before pointing monitoring at `/metrics` or using
  `/admin/*`; unset, neither is callable.
