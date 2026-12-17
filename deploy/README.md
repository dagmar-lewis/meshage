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

- **Per-IP message limits are shared by all clients behind one proxy.** Until the
  per-identity limiting rework lands, the relay's WebSocket rate limit
  (`RELAY_*_PER_MINUTE` buckets) keys on the connection IP. Behind Caddy or
  Tailscale Funnel every client presents the proxy's address, so many people on
  one relay share a single ~60 messages/minute bucket. For small deployments
  this is invisible; for anything busier, raise the bucket in `deploy/.env` and
  expect a proper fix in the v5 overhaul (PLAN-v5.md §5.3).

## Quickstart (Option A)

All paths resolve against `deploy/` (the compose file's directory), so operator
state stays in this folder regardless of your cwd. Run Compose from the
**repository root** so the build context `..` is unambiguous:

```sh
git clone <this-repo> && cd meshage

# 1. Configure
cp deploy/.env.example deploy/.env
$EDITOR deploy/.env            # set RELAY_PUBLIC_URL, generate both secrets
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

## Data and backup

State lives in three named volumes (project name is pinned to `meshage` in
the compose file):

| Volume | Contents | Back up? |
|---|---|---|
| `meshage_relay-data` | inboxes + attachment blobs, TTL-cleared (7 days default) | optional — content is undecryptable ciphertext without recipients' keys |
| `meshage_push-data` | device-token registrations (fingerprint → APNs token) | recommended |
| `meshage_caddy_data` | Let's Encrypt certs + ACME account | optional — Caddy re-issues automatically |

Inboxes and blobs are recoverable in the loose sense that the *server* can't
read them — a lost relay volume means messages queued while peers were
offline are gone, exactly like any store-and-forward server. Clients still
hold delivered history.

Backup everything in one shot:

```sh
docker run --rm \
  -v meshage_relay-data:/backup/relay:ro \
  -v meshage_push-data:/backup/push:ro \
  -v meshage_caddy_data:/backup/caddy:ro \
  -v "$PWD":/out \
  alpine tar czf /out/meshage-volumes.tar.gz /backup
```

Restore by untarring into fresh volumes with the same names before
`docker compose up`. Verify the names first: `docker volume ls | grep meshage`.

## Upgrades

```sh
git pull
docker compose -f deploy/docker-compose.yml up -d --build
```

Data volumes persist across rebuilds; the relay migrates/starts with existing
inboxes. `--build` is required after a `git pull` — the images are built
locally, not pulled from a registry. Watch for protocol-version notes in
release messages: envelopes carry `v: 1` and clients/relays reject mismatched
versions (see [docs/protocol-spec.md](../docs/protocol-spec.md), protocol
versioning).

Rollback: `git checkout <previous-tag>` then the same `up -d --build`.

## Hardening notes

- Firewall everything except 22/80/443; once the stack works, unmap or
  loopback-bind the debug port (`"127.0.0.1:8080:8080"` in `docker-compose.yml`).
- Keep `deploy/.env` and `deploy/apns/` out of git (`.env` is already
  git-ignored; consider adding `deploy/apns/` before committing).
- The push gateway has no public port; don't add one (see the comment in
  `docker-compose.yml`).
- Both shared secrets in `.env` must be independent, 32-hex values
  (`openssl rand -hex 32`).
