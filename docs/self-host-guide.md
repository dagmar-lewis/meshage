# meshage self-host guide

The guide a non-author must be able to complete — this is the M5 exit
criterion (PLAN §7/§10). Everything here has been written against the configs
in [deploy/](../deploy/) and the protocol in [protocol-spec.md](protocol-spec.md);
security background lives in [threat-model.md](threat-model.md).

You are deploying **one Docker image, the relay**, plus — optionally — the
push gateway that sits next to it. The relay provides: per-identity inboxes
(store-and-forward, pull-based), group fan-out, the attachment blob store
(TTL), signed registration + quotas, and the endpoint-update mailbox.

## Prerequisites

- A host: any VPS (~$5–10/mo, 1 vCPU/1 GB is plenty) or a home box / NAS.
- Docker Engine + Docker Compose v2 (`docker compose version` must work).
- Optional: a domain you control (Options A and C). Option B needs none.
- Optional (push only): Apple Developer Program membership ($99/yr).
- The app installed on your iPhone (TestFlight or local build).

Pick **one** exposure mode:

| | Option A | Option B | Option C |
|---|---|---|---|
| Host | VPS | home box | VPS or home box |
| Domain | required | none (ts.net name) | required |
| Port forwarding | no (cloud ports open) | **none** | router: 80+443 → host |
| TLS | Let's Encrypt via Caddy | Tailscale-managed cert | Let's Encrypt via Caddy |
| Best for | standard deployment (recommended) | zero router config | you already forward ports |

## Option A — VPS + domain + Caddy (recommended)

1. **Provision** a VPS (Ubuntu/Debian), install Docker:
   ```sh
   curl -fsSL https://get.docker.com | sh
   sudo usermod -aG docker "$USER"   # then log out and back in
   ```

2. **DNS**: create an A (and/or AAAA) record, e.g. `chat.example.com → your.vps.ip`.
   Propagation must complete before Let's Encrypt will issue.

3. **Firewall**: allow 22, 80, 443. Port 80 is required for Caddy's ACME
   HTTP-01 challenge. Leave 8080 closed — see step 8.

   ```sh
   sudo ufw allow 22,80,443/tcp && sudo ufw enable
   ```

4. **Get the code** and configure:
   ```sh
   git clone <this-repo> && cd meshage
   cp deploy/.env.example deploy/.env
   ```
   Edit `deploy/.env`:
   - `RELAY_PUBLIC_URL=https://chat.example.com`
   - Generate **two independent secrets** and paste them in:
     ```sh
     openssl rand -hex 32   # → RELAY_PUSH_SHARED_SECRET
     openssl rand -hex 32   # → GATEWAY_SHARED_SECRET
     ```

5. **Caddyfile**: replace `chat.example.com` in `deploy/Caddyfile` with your
   domain (two occurrences: the site block; the commented gateway block if
   you use it).

6. **Push (optional now, add later):** create an APNs Auth Key (.p8) in the
   [Apple Developer portal](https://developer.apple.com/account/resources/identifiers/list),
   save it as `deploy/apns/AuthKey.p8`, and fill `APNS_KEY_ID`, `APNS_TEAM_ID`
   in `.env`. The file **must exist before `docker compose up`** — with no
   file present, Docker silently mounts an empty directory and the gateway
   fails to load the key. Skipping push is documented and fine (§Push below).

7. **Start**:
   ```sh
   docker compose -f deploy/docker-compose.yml up -d --build
   docker compose -f deploy/docker-compose.yml logs -f caddy
   ```
   Within ~a minute Caddy logs `certificate obtained successfully` for your
   domain (Ctrl-C exits the log stream).

8. **Verify and harden**:
   ```sh
   curl https://chat.example.com/health      # → relay health response
   ```
   The debug port is already loopback-bound (`"127.0.0.1:8080:8080"` in
   `deploy/docker-compose.yml`), so it is unreachable from outside — leave it,
   or delete the `ports:` block entirely if you never debug from the host,
   then `docker compose -f deploy/docker-compose.yml up -d`.

## Option B — Tailscale Funnel (home box, no port forwarding)

No router changes, no domain. The relay becomes reachable as
`https://<node>.<tailnet>.ts.net` with a valid publicly-trusted certificate,
via Tailscale Funnel (free; full WebSocket support — PLAN §7).

1. Install Tailscale on the host and log in: `https://tailscale.com/download`,
   then `tailscale up`.

2. In the [Tailscale admin console](https://login.tailscale.com/admin/settings):
   enable **HTTPS certificates** and approve **Funnel** for your tailnet
   (first-time use requires an explicit approval there).

3. Run the shipped script (it is idempotent — safe to re-run):
   ```sh
   cd meshage
   docker compose -f deploy/docker-compose.yml up -d --build   # relay + gateway, no Caddy needed
   deploy/funnel-setup.sh 8080
   ```
   The script checks the relay's `/health`, enables Serve+Funnel on 443 →
   `http://127.0.0.1:8080`, and prints your relay URL.

4. **Verify**: paste the printed `https://<node>.<tailnet>.ts.net` URL into a
   browser from a device *outside* your tailnet — you should get the relay's
   `/health` response. Cellular data (not Wi-Fi) is a good test.

5. Paste that URL into the app (Settings → Relay).

Notes: Funnel serves only ports 443/8443/10000 (the script uses 443); traffic
traverses Tailscale's relay infrastructure and is sized for personal-scale
use — for a busy server prefer Option A. Disable anytime with
`tailscale funnel --https=443 off`. Caddy in the compose stack is harmless but
unused in this mode; you may remove the `caddy` service.

## Option C — port-forward + Caddy

Same stack as Option A, hosted at home:

1. Complete Option A steps 4–5 (clone, `.env`, Caddyfile).
2. Router: forward **TCP 80 and 443** to the host's LAN IP; give the host a
   static LAN IP or DHCP reservation.
3. DNS A record → your home IP (use a dynamic-DNS provider if the IP changes;
   Caddy re-issues certificates automatically on DNS updates).
4. `docker compose -f deploy/docker-compose.yml up -d --build`, then verify
   `curl https://chat.example.com/health` from outside your network.

ISP blocks inbound 80/443? Use Option B instead.

## Bare IP / plain HTTP (quick and dirty)

For a home lab or a friend's box with no domain and no certificate, the app
accepts the relay however you have it — `192.168.1.10:8080`,
`http://100.64.0.5:8080`, `my-imac.local:8080`, with or without a scheme.
A URL typed without a scheme is assumed to be **https**; if the TLS handshake
fails there (no certificate), the app retries once over plain **http** and
remembers that for the session. Message content is end-to-end encrypted in
every case.

**What plain HTTP costs you:** anyone on the network path sees *metadata* —
who talks to whom (fingerprints), message sizes, timing. Content stays safe.
For anything beyond a trusted LAN/tailnet, put TLS in front (Option A or B).

## Register the relay in the app

1. iOS app → **Settings → Relay** → paste the URL
   (`https://chat.example.com` or your ts.net URL), no trailing slash.
2. The URL lands in your contact card, so contacts route to *your* relay for
   store-and-forward to you. Envelope `v`/types are identical across relays —
   anyone can talk to anyone regardless of whose relay they use.
3. To move between relays, change the setting and re-share your card.

## Verify with /health (and /ready)

| Check | Command / where | Expected |
|---|---|---|
| Relay alive | `curl https://chat.example.com/health` | 200 + `{"ok":true,"version":1}` |
| Relay ready (DB + disk watermark) | `curl https://chat.example.com/ready` | 200 `{"ready":true,...}` (503 with `reasons` when degraded) |
| Push gateway reachable | `docker compose -f deploy/docker-compose.yml exec caddy wget -qO- http://push-gateway:8081/health` (busybox wget lives in the caddy image; the Swift slim images ship no HTTP client) | 200 |
| Caddy certs valid | `docker compose -f deploy/docker-compose.yml logs caddy \| grep -i certificate` | obtained successfully, renewal scheduled |
| End-to-end | send a message from a second device whose contact card points at your relay while the first device is offline | message arrives on reopen; offline-delivery test (M2 criterion) |

## Operations: readiness, metrics, admin

**`GET /health` vs `GET /ready`.** `/health` is liveness — the process is
serving (always `{"ok":true}` when you can reach it). `/ready` is what
orchestrators and monitoring should ask: it takes a write lock on the SQLite
database and checks the free-space watermark, answering
`{"ready":<bool>,"reasons":[...]}` — HTTP 503 with the reasons when the relay
should not receive traffic. The container `healthcheck` in docker-compose.yml
runs `relay --healthcheck`, which probes `/ready` on `RELAY_PORT` and exits
non-zero so Docker restarts a wedged relay; compose also sets memory/CPU
limits and 10 MiB × 5-file JSON log rotation for every service.

**Metrics: `GET /metrics`** returns the relay counters/gauges in Prometheus
text format (counters for connects/envelopes/fetches/rejects, gauges for
sessions and storage). Access requires the admin token (`X-Admin-Token`
header) unless `RELAY_METRICS_PUBLIC=true` in `.env` — then it is public, so
only do that on a network you trust or screen it with Caddy.

**Administration: `RELAY_ADMIN_TOKEN` + `/admin/*`.** Set
`RELAY_ADMIN_TOKEN` in `.env` (generate: `openssl rand -hex 32`) and restart;
unset, the admin surface does not exist at all. All endpoints require the
token in the `X-Admin-Token` header (curl examples assume
`export ADMIN_TOKEN=...`). Optionally set `RELAY_ADMIN_READ_TOKEN` for
monitoring/dashboards: it can call read-only GETs and `/metrics` but cannot
mutate. Every mutation writes an entry to `GET /admin/audit`:

| Endpoint | Body / path | Effect |
|---|---|---|
| `GET /admin/stats` | — | JSON: uptime, sessions, connected identities, registrations, per-inbox depths, inbox/blob bytes, free space, bans, signed-challenge/PoW status, metric snapshot |
| `POST /admin/ban` | `{"routingID":"<64 hex>","reason":"...","durationSeconds":3600?}` (reason/duration optional) | Bans the identity (403s new registrations/uploads, closes live sessions); returns `{"routingID":...,"banned":true,"closedSessions":n,"expiresAt":...}` |
| `POST /admin/unban` | `{"routingID":"<64 hex>"}` | Lifts a ban; 404 if it was not banned |
| `GET /admin/bans` | — | JSON list of `{"routingID","reason","createdAt"}` |
| `POST /admin/prune` | — | Runs the TTL sweep now (expired envelopes/blobs, stale rate buckets, status tombstones, expired temp bans); returns deleted counts |
| `DELETE /admin/registrations/{routingID}` | — | Forgets a registration; 204, or 404 if unknown |
| `POST /admin/shadow-ban` / `POST /admin/shadow-unban` | `{"routingID":...,"reason":"..."}` | Accept-and-drop for that sender (sender still gets `relayReceived`, socket stays open) |
| `GET /admin/shadow-bans` | — | Current shadow bans |
| `GET /admin/reports` | `?status=open&limit=100` | Signed abuse reports (reporter, accused, message ids, reason, status) |
| `POST /admin/reports/{id}/resolve` | `{"status":"resolved"\|"dismissed"}` | Marks a report resolved/dismissed |
| `GET /admin/audit` | `?limit=100` | Operator audit trail (bans, settings, rotation, prune, quotas, reports) |
| `GET /admin/config` | — | Effective config/limits (secrets redacted) |
| `GET /admin/inbox/{routingID}` | — | Inbox count/bytes/quarantined count/per-sender breakdown/oldest age |
| `GET /admin/sessions` | — | Connected routing IDs and count |
| `GET/POST /admin/settings` | `{"powDifficulty":12,"inboxEviction":"drop-oldest"}` | Runtime PoW/eviction overrides (no restart) |
| `POST /admin/drain` / `POST /admin/resume` | — | Maintenance drain: `/ready` 503, refuses new sockets, closes live sessions with a retry hint (stored mail remains) |
| `GET/PUT/DELETE /admin/quotas/{routingID}` | `{"maxInbox":...,"maxInboxBytes":...,"maxPerSenderUnacked":...,"dailyMessageLimit":...}` | Per-identity quota overrides (GET `/admin/quotas` lists) |
| `POST /admin/rotate-identity` | — | Generates a successor relay key + signed rotation chain in the challenge; pinned clients follow automatically (refused if `RELAY_IDENTITY_KEY` is set) |

```sh
curl -s -H "X-Admin-Token: $ADMIN_TOKEN" https://chat.example.com/admin/stats
curl -s -H "X-Admin-Token: $ADMIN_TOKEN" -H 'Content-Type: application/json' \
  -d '{"routingID":"<64-char lowercase hex>","reason":"abuse"}' \
  https://chat.example.com/admin/ban
```

`routingID` is always the 64-char lowercase hex identity fingerprint (shown
in `/admin/stats` inbox depths and bans). Banning takes effect on live
connections immediately.

## Storage: relay.db, blobs, and the relay identity

Relay state now lives in **one SQLite database** (`/data/relay.db`, WAL mode)
plus the blob directory — inside the `meshage_relay-data` volume:

| File | Contents |
|---|---|
| `relay.db` + `relay.db-wal` | registrations, inboxes, bans, quota counters |
| `blobs/` | attachment blobs (TTL / delete-after-fetch cleared) |
| `relay-identity.json` | the relay's P-256 signing key |

**What to back up**: either stop the relay first
(`docker compose -f deploy/docker-compose.yml stop relay`) or copy all of
`relay.db` **and** `relay.db-wal` **and** `blobs/` **and**
`relay-identity.json` together (the WAL file holds committed-but-not-yet-
checkpointed writes — `relay.db` alone can be stale).

**Guard `relay-identity.json`.** The relay signs its WebSocket challenge
with this key; clients that pinned the relay refuse to connect after the key
changes (a MITM guard). Losing the file means every pin-aware client shows a
relay-identity warning and will not reconnect until the user resets the pin
in the app — so back the file up. For a deliberate key change use
`POST /admin/rotate-identity` (fails when `RELAY_IDENTITY_KEY` is set): the
challenge carries a signed `relayRotations` chain and updated clients follow
the new key automatically; older clients still need a manual pin reset.
`RELAY_IDENTITY_KEY` in `.env` (base64 raw P-256 key) overrides the file;
leave it unset to use the persisted one.

**Online backup / verified restore (recommended).** The relay binary has a
maintenance CLI that snapshots the SQLite database with the online backup API
(consistent while the relay is serving, includes WAL state), copies `blobs/`
and `relay-identity.json`, and writes a SHA-256 manifest:

```sh
# Inside the running relay container (writes to the data volume):
docker compose -f deploy/docker-compose.yml exec relay \
  relay --backup /data/backup-snapshots/$(date +%Y%m%d-%H%M%S)
docker compose -f deploy/docker-compose.yml exec relay \
  relay --verify /data/backup-snapshots/20261226-120000

# Restore into the relay volume (stop the relay first; --force overwrites relay.db):
docker compose -f deploy/docker-compose.yml stop relay
docker run --rm -v meshage_relay-data:/data meshage-relay:local \
  relay --restore /data/backup-snapshots/20261226-120000 --force
docker compose -f deploy/docker-compose.yml start relay
```

Copy snapshot directories off the volume for off-box retention (the `tar`
method below remains valid when the relay is stopped). `relay --backup`,
`--restore`, `--verify` and `--healthcheck` are handled before Vapor boots.

**Upgrading from a pre-SQLite relay**: on first start the new relay imports
existing legacy files (file-per-envelope inboxes, blob sidecars) from the
data directory into `relay.db` automatically — no manual migration step. Keep
one working backup before upgrading anyway.

**Quota/watermark knobs** (all in `.env`, defaults in `deploy/.env.example`):
`RELAY_MAX_BLOB_BYTES_PER_IDENTITY` (per-identity stored blob bytes, default
256 MiB → 507s), `RELAY_MIN_FREE_BYTES` (refuse storage below a free-space
watermark, default 1 GiB → 507s), `RELAY_MAX_INBOX_BYTES` (per-inbox byte cap,
default 50 MiB), `RELAY_MAX_PER_SENDER_UNACKED` (one sender's unacked cap,
default 100), `RELAY_UNKNOWN_SENDER_POLICY=quarantine` with
`RELAY_REQUEST_*` request-bucket caps, `RELAY_BLOB_DELETE_AFTER_FETCH_SECONDS`
(delete blobs N seconds after first download, default 3600, 0 = TTL only),
plus the classic `RELAY_MAX_INBOX` / `RELAY_TTL_DAYS` / `RELAY_MAX_BLOB_BYTES`.
Admin per-identity overrides live at `/admin/quotas/{routingID}`.

**Blob v2 authentication**: uploads require `X-Chat-Sender`,
`X-Chat-Recipient`, `X-Chat-Content-SHA256` and an `X-Chat-Sig` over
`PUT:<id>:<sha256>:<recipientRoutingID>:<ttlSeconds>:<oneShot>`; downloads
require `X-Chat-Sig` over `GET:<id>` by the recipient (or uploader). Resumable
uploads use `X-Chat-Offset` / `X-Chat-Upload-Total` / `X-Chat-Upload-Complete`
with `PUTR:` signatures and `GET /blob/:id/upload` for the staged offset.
Recipients `POST /blob/:id/ack` after persisting; the relay deletes its copy.

**Observability assets**: import `deploy/observability/grafana-dashboard.json`
into Grafana and load `deploy/observability/alerts.yml` into Prometheus. Scrape
`/metrics` with `X-Admin-Token: $RELAY_ADMIN_READ_TOKEN` (or set
`RELAY_METRICS_PUBLIC=true` on a trusted network).

## Push gateway setup

Why it exists: iOS cannot wake a killed app without APNs, so notifications
require a small gateway operated by you — the Matrix/Sygnal pattern (PLAN §8).

1. **Apple Developer portal** → Certificates, Identifiers & Profiles → Keys →
   create an **APNs Auth Key (.p8)**. Note the **Key ID** (10 chars) and your
   **Team ID** (Membership page).
2. Save the key file at `deploy/apns/AuthKey.p8` (before `docker compose up`).
3. Fill in `deploy/.env`:

   | Var | Value |
   |---|---|
   | `APNS_KEY_ID` | from the portal |
   | `APNS_TEAM_ID` | your team ID |
   | `APNS_TOPIC` | `app.meshage` (the app's bundle ID — change only if the bundle ID changes) |
   | `APNS_ENVIRONMENT` | `sandbox` for Xcode/debug builds; `production` for TestFlight/App Store |
   | `APNS_KEY_PATH` | leave as `/apns/AuthKey.p8` (set by compose) |

4. Restart: `docker compose -f deploy/docker-compose.yml up -d`.
5. The app registers its device token with the gateway via the relay;
   delivery path thereafter: relay → gateway → APNs → background pull.

**Tradeoff when skipped** (no .p8, or no Apple Developer account): contacts
get messages when they open the app; a killed app produces no notification
until the next open. This is the documented, accepted behavior — the same as
Matrix homeservers without Sygnal (PLAN §8). To skip: leave the APNs block in
`.env` as placeholders, comment out the `AuthKey.p8` mount line in
`docker-compose.yml`, and remove the `push-gateway` service if you prefer.

## Calls (STUN/TURN, coturn)

Voice/video calls (M6) connect peer-to-peer over SRTP whenever the two
devices can reach each other: same LAN, a WireGuard overlay (Tailscale,
NetBird), or any direct path ICE finds. When neither side can receive inbound
UDP, calls need a **TURN relay** — the compose stack ships one (coturn).

**There is nothing to type into the app.** Apps never see a TURN password:
the relay mints *time-limited* credentials (the standard TURN REST API
scheme) from the shared secret and delivers them to both call parties inside
the `relayWelcome` frame; coturn validates the minted credentials with
`--use-auth-secret`. (Older instructions mentioned static
`CALL_TURN_USERNAME`/`CALL_TURN_PASSWORD` typed into Settings → Calls — that
mechanism is gone.)

What the operator configures in `deploy/.env`:

| Var | Value |
|---|---|
| `TURN_REALM` | conventionally your domain, e.g. `chat.example.com` |
| `TURN_SECRET` | shared secret between relay (minting) and coturn (validation) — generate separately (`openssl rand -hex 32`) |

Compose forwards `TURN_SECRET` to the relay as `RELAY_TURN_SECRET`
automatically — set it in exactly one place (`.env`). Credential lifetime is
`RELAY_TURN_TTL_SECONDS` (default 600 s).

Firewall: **3478/tcp+udp** (STUN/TURN listener) and **49160–49200/udp** (TURN
allocation range). On a VPS with a directly-attached public IP, coturn
autodetects its address; on a NATed host (Options B/C), override the coturn
`command` in `docker-compose.yml` to add
`--external-ip=<public-ip>/<private-ip>`.

**Option B (Tailscale Funnel) caveat**: Funnel exposes only TCP 443 — coturn's
UDP 3478 and relay range are unreachable from outside, so TURN effectively
does not exist behind a Funnel-only deployment. Calls still work whenever ICE
finds a direct path (LAN, overlays); a hard-NAT-only path over cellular may
fail to connect. For reliable calls on hard NATs, use Option A.

STUN needs no app configuration — the app derives `stun:<relay-host>:3478`
from the relay URL, and TURN URLs arrive in the welcome frame.

**Privacy note**: media through TURN is SRTP ciphertext end-to-end; the relay
operator (like the message relay) never sees plaintext. TURN credentials
exist only to prevent your server becoming an open relay — they grant no
access to call content. If you skip coturn entirely, calls still work on LAN
and overlays; only hard-NAT-only paths lose media.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Caddy: `certificate obtained` never appears | DNS not propagated, or port 80 blocked | `dig +short chat.example.com`; open 80/tcp |
| `curl /health` from outside fails, works inside | firewall / wrong DNS | `ufw status`; test from cellular, not LAN |
| Gateway logs: key load failure, `/apns/AuthKey.p8 is a directory` | the bind-mount source was missing at `up` time, so Docker created `deploy/apns/AuthKey.p8` as an empty **directory** | `rm -rf deploy/apns/AuthKey.p8` (removes the directory), place the real file, `docker compose -f deploy/docker-compose.yml up -d --force-recreate` |
| APNs errors (400/403) | wrong `APNS_ENVIRONMENT` for the build type, or wrong Key/Team ID | sandbox ↔ production must match the build; re-check key ID/team ID |
| App shows `relay unreachable` | URL typo (trailing slash), TLS failure, or relay down | `curl https://<url>/health` from the phone's Safari; check `docker compose -f deploy/docker-compose.yml ps` |
| Messages not arriving offline | inbox full (`RELAY_MAX_INBOX=500`) or TTL elapsed (`RELAY_TTL_DAYS`) | raise caps in `.env` and restart; both defaults per PLAN §7/§13 |
| Relay returns 429s | per-identity daily limit hit (`RELAY_DAILY_MESSAGE_LIMIT=5000`) | expected abuse control; raise only if you operate for many users |
| Funnel command fails | Funnel not approved / HTTPS certs not enabled in admin console | complete both toggles in the Tailscale admin console (Option B step 2) |
| Calls connect but no audio/video | both sides behind hard NATs, no TURN reachable | open 3478/udp + 49160–49200/udp; confirm `TURN_SECRET` is set (relay-minted creds are delivered in the welcome frame — nothing to type in the app); NATed hosts need `--external-ip`; Funnel-only setups expose no TURN (see Option B caveat) |
| Relay disk grows | blobs accumulate faster than TTL cleanup | check `docker compose -f deploy/docker-compose.yml logs relay`; lower `RELAY_TTL_DAYS` or `RELAY_MAX_BLOB_BYTES`, set `RELAY_MAX_BLOB_BYTES_PER_IDENTITY`/`RELAY_MIN_FREE_BYTES`, or `POST /admin/prune` |

## Backup and restore

State lives in named volumes (`meshage_relay-data`, `meshage_push-data`,
`meshage_caddy_data`) — rationale and per-volume guidance in
[deploy/README.md](../deploy/README.md#data-and-backup). The relay volume
holds the SQLite database (`relay.db` + `relay.db-wal`), `blobs/` and the
relay signing identity (`relay-identity.json`) — copy **all of them
together**, and prefer stopping the relay first so the WAL is quiescent (see
[Storage](#storage-relaydb-blobs-and-the-relay-identity) above; losing
`relay-identity.json` breaks pin-aware clients until they reset the pin).
One-shot backup:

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

Restore: stop the stack, recreate empty volumes with the same names, untar
into them, start. Note what backup does and does not mean: relay volumes hold
ciphertext inboxes/blobs — losing them loses queued-until-TTL messages, never
plaintext history (that lives on devices, encrypted).

## Security checklist

- [ ] Firewall: only 22/80/443 exposed; debug port 8080 loopback-bound (compose default) or unmapped
- [ ] `deploy/.env` not committed (`.gitignore` covers `.env`; verify before pushing) and contains *distinct* 32-hex values for `RELAY_PUSH_SHARED_SECRET`/`GATEWAY_SHARED_SECRET`, `TURN_SECRET` and `RELAY_ADMIN_TOKEN`
- [ ] `RELAY_ADMIN_TOKEN` set (so `/admin/*` exists and is token-guarded) or deliberately left unset; `/metrics` not public unless you mean it
- [ ] `deploy/apns/` (your .p8) not committed — add to `.gitignore` if you commit `deploy/`
- [ ] Push gateway has no public port (compose default); Caddyfile gateway block left commented unless you deliberately need it, with strong `GATEWAY_SHARED_SECRET`
- [ ] `relay-identity.json` included in backups (losing it breaks pin-aware clients — see Storage above)
- [ ] OS + Docker updated; images rebuilt on upstream releases (`git pull && docker compose -f deploy/docker-compose.yml up -d --build`)
- [ ] Disk monitored — TTL cleanup keeps volumes bounded, verify with `docker system df -v`
- [ ] Option B only: understood that Funnel exposes the relay through Tailscale infrastructure and the ts.net URL is public
- [ ] Backups scheduled (push-data and the relay volume — `relay.db` + WAL + `relay-identity.json`)

## Validation checklist (mirrors the M5 exit criteria, PLAN §10)

A setup is complete when someone who is **not the author** can check every
box using only this guide:

- [ ] Self-host setup completed end-to-end from these docs alone (Option A, B, or C)
- [ ] `GET /health` returns 200 over the public relay URL
- [ ] The relay URL registered in Settings → Relay sends/receives messages
- [ ] Offline delivery works through this relay: recipient offline → send → recipient opens app → message arrives
- [ ] Offline delivery also works through the *default* relay (two relays in play, M2 criterion)
- [ ] If push configured: killed app → push → background fetch → message renders (M3 criterion)
- [ ] Attachment transfer works via the blob store (send + receive an image through the relay)
- [ ] Direct P2P still works alongside self-hosting (contact with mesh/LAN endpoints dials direct, per [network-modes.md](network-modes.md))
- [ ] Network-compat: real NetBird network and a plain-WireGuard `.conf` between two devices dial direct (M5 criterion, [network-modes.md](network-modes.md))
