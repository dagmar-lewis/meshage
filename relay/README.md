# meshage relay — the ONE Docker image (PLAN §7)

Vapor 4 relay for the meshage P2P messenger: store-and-forward inboxes,
attachment blob store (TTL / delete-after-fetch), signed registration, the
signed-hello WebSocket transport, per-identity quotas and rate limits,
operator bans, and a fire-and-forget push hook. The relay speaks the shared
MeshCore envelope protocol (PLAN §5); it sees only ciphertext, recipient
fingerprints, sizes and timestamps — never plaintext.

## Architecture: RelayCore vs relay

Two Swift packages, split so the exact same relay logic can run inside the
server and inside the iOS app's test suite:

### `RelayCore` — the transport-free heart (no Vapor)

Everything protocol- and policy-related, with no HTTP server dependency
(compiles for macOS and iOS; [../RelayCore](../RelayCore)):

| Piece | Role |
|---|---|
| `WebSocketHub` | the relay's brain: challenge auth (relay-signed, proof-of-work aware), envelope routing, fetch/ack, bans, per-identity limits, live push |
| `RelayDatabase` + stores | one SQLite database (`relay.db`, WAL) backing `InboxStore` (quotas, quarantine bucket, status tombstones), `RegistrationStore`, `BlocklistStore` (blocks, allowlist, temp + shadow bans), `PushPrefsStore`, `ReportStore`, `AuditStore`, `CardStore`, `QuotaStore` |
| `BlobStore` | UUID-addressed content-bound blobs with TTL, delete-after-fetch, one-shot grace, recipient ack, resumable upload staging, per-identity quota and free-space watermark |
| `RelayBackup` | online SQLite backup / SHA-256 manifest / verified restore (also `relay --backup/--restore/--verify`) |
| `RateLimiter` | per-IP backstop buckets + per-identity token buckets |
| `RelayIdentity` | the relay's own P-256 signing key (`relay-identity.json`), used to sign the handshake challenge so clients can pin the relay |
| `RelayMetrics` | counters/gauges rendered in Prometheus text format |
| `RelayConfig` | every `RELAY_*` environment variable, with defaults |

### `relay` — the Vapor shell (this package)

Transport and I/O only: HTTP routes (`Sources/relay/Routes.swift`), streamed
blob upload/download (`req.fileio` / body drain — a 25 MiB video never sits
in memory), the push HTTP hook (`PushHook.swift`, fire-and-forget to the
gateway), the periodic TTL sweep (`CleanupJob.swift`) and `entry.swift`
(`@main`, bootstrap, `relay --healthcheck`).

## HTTP endpoints

| Route | Auth | Purpose |
|---|---|---|
| `GET /health` | — | Liveness: `{"ok":true,"version":1}` |
| `GET /ready` | — | Readiness: SQLite write + free-space watermark; 503 `{"ready":false,"reasons":[...]}` when degraded. What the Docker healthcheck (`relay --healthcheck`) probes |
| `GET /metrics` | admin token (unless `RELAY_METRICS_PUBLIC`) | Prometheus text format; header `X-Admin-Token: $RELAY_ADMIN_TOKEN` |
| `POST /register` | signed body `{"pub": <IdentityPublicBundle.base64>, "sig": <base64 ECDSA over "register">}` | Signed registration; `{"ok":true,"routingID":"<hex>"}`; 403 when banned |
| `GET /blob/:id` | signed `X-Chat-Sender` + `X-Chat-Sig` over `GET:<id>`; recipient or uploader after recipient binding | Streams the blob (`application/octet-stream`, Range-aware); 401 unsigned, 403 not recipient/uploader, 404 absent/expired |
| `PUT /blob/:id` | signed v2 upload (`X-Chat-Recipient`, `X-Chat-Content-SHA256`, `X-Chat-Sig` over `PUT:...`; resumable via `X-Chat-Offset`/`Upload-Total`/`Upload-Complete` + `PUTR:` sig) | Streams + hashes upload; 201 created, 202 resumable chunk, 400 hash/offset mismatch, 413 too large, 507 quota/watermark, 503 load shedding |
| `POST /blob/:id/ack` | signed `ACK:<id>` | Recipient confirms persistence; relay deletes blob (204) |
| `GET /blob/:id/upload` | signed `UPLOAD-STATUS:<id>` | Resumable upload staged offset `{"offset":n}` |
| `PUT /card/:routingID` / `GET /c/:routingID` | signed `PUT-CARD:<id>:<sha256(body)>` / public GET | Hosted signed contact cards + short links |
| `POST /api/send`, `GET /api/inbox`, `POST /api/ack`, `POST /api/status` | signed HTTP fallback headers (see protocol spec §21.12) | Same hub routing for WebSocket-blocked networks/integrations |
| `GET /ws` | challenge → signed hello (below) | Envelope transport; relay sends `relayWelcome` with limits/features/ICE and `relayNotify{pending}` |

Blob IDs must be canonical lowercase UUIDs — anything else (`..`, `/`,
uppercase, braces) is rejected before any filesystem access.

### Admin endpoints (`RELAY_ADMIN_TOKEN`, header `X-Admin-Token`)

Unset token = this surface does not exist. Details and curl examples:
[../deploy/README.md](../deploy/README.md#operations-readiness-metrics-admin).

| Route | Body | Effect |
|---|---|---|
| `GET /admin/stats` | — | uptime, sessions, registrations, inbox depths/bytes, blob bytes, free space, bans, blocks, reports, metric snapshot |
| `POST /admin/ban` | `{"routingID":"<64 hex>","reason":"...","durationSeconds":?}` | permanent or temporary ban + close live sessions |
| `POST /admin/unban` | `{"routingID":"<64 hex>"}` | lift ban (404 if not banned) |
| `GET /admin/bans` | — | list active bans (with optional expiry) |
| `POST /admin/shadow-ban` / `shadow-unban` · `GET /admin/shadow-bans` | `{"routingID","reason"}` | accept-and-drop sender |
| `GET/POST /admin/reports` · `POST /admin/reports/{id}/resolve` | — / `{"status":"resolved"\|"dismissed"}` | signed abuse reports |
| `GET /admin/audit`, `/admin/config`, `/admin/sessions`, `/admin/inbox/{routingID}` | — | audit trail, redacted config, sessions, inbox inspection |
| `GET/POST /admin/settings` · `POST /admin/drain` / `resume` | runtime PoW/eviction · — | runtime settings, maintenance drain |
| `GET/PUT/DELETE /admin/quotas/{routingID}` | quota override fields | per-identity quota overrides |
| `POST /admin/rotate-identity` | — | rotate relay key with signed chain for pinned clients |
| `POST /admin/prune` | — | run the TTL sweep now |
| `DELETE /admin/registrations/{routingID}` | — | forget a registration (204/404) |

`RELAY_ADMIN_READ_TOKEN` (optional) authorizes read-only GETs and `/metrics`;
mutations still require `RELAY_ADMIN_TOKEN`. See
[../docs/protocol-spec.md §21](../docs/protocol-spec.md#21-relay-features-and-hardening-additive-v1)
for wire details and [../deploy/observability/](../deploy/observability/) for
the Grafana dashboard and Prometheus alerts.

## WebSocket protocol (relay-internal, one MeshCore JSON envelope per frame)

1. Server sends `Envelope(type: .hello, body: <32 random bytes as hex>)` —
   **signed by the relay identity** when one is configured, and carrying the
   proof-of-work difficulty (`RELAY_POW_DIFFICULTY`) it demands. Clients can
   verify the signature against the key pinned from a trusted copy of the
   relay URL.
2. Client replies `Envelope(type: .hello, sender: <bundle b64>, body: <challenge body echoed>, sig: <DER>)`
   — the signature covers `signingBytes()` which includes the echoed nonce,
   proving key possession; the optional proof of work covers the nonce
   challenge. The signed hello doubles as registration. On failure the relay
   sends `{"relayError":"auth"}` (or `"pow"`) and closes; on success there is
   no reply — the socket simply stays open and is authenticated as
   `Fingerprint.routingID(for:)` (64-char hex). Sockets that never finish
   the handshake are closed after `RELAY_AUTH_TIMEOUT_SECONDS`.
3. Authenticated messages:
   - `.msg` / `.chunk` / `.endpoints` / `.call` (signed) → routed verbatim to
     the recipient if connected, else queued in the recipient inbox (per-
     identity limits and `RELAY_MAX_INBOX` apply; overflow answers
     `{"relayError":"quota"}`). The push hook fires only when queueing, never
     on live delivery. Recipients can silent-reject senders with
     `relayBlock` (persisted blocklist).
   - `.fetch` → streams queued envelopes verbatim, then a sentinel
     `Envelope(type: .fetch, body: "done")`. Envelopes remain queued until
     acked.
   - `.ack` (bare, envelope ids, no `to`) → deletes those queued envelopes.
   - `relayEphemeral` (typing) → forwarded to a connected recipient, never
     stored.
   - `relayPushToken` → forwards the device token to the push gateway
     (needs `RELAY_PUSH_REGISTER_SECRET` wired).
   - `.receipt` / `.typing` / routed `.ack` (with `to`) → answered with
     `{"relayError":"unsupported-type"}`.
4. The server-side `relayWelcome` frame carries the relay's capabilities and
   — when `RELAY_TURN_SECRET` is set — **time-limited TURN credentials**
   (TURN REST scheme, minted from the secret shared with coturn) plus the
   STUN/TURN URLs. Apps configure nothing.

Relay-only error frames are plain JSON `{"relayError":"<code>","detail":"..."}`:
`auth`, `bad-envelope`, `bad-sig`, `bad-recipient`, `unsupported-type`,
`quota`, `rate`, `too-large`, `already-authed`, `pow`.

`fetch`/`ack` are session-scoped control messages (transport-level auth only);
routed `.msg`/`.chunk`/`.endpoints`/`.call` envelopes are always
signature-verified before routing.

## Environment variables

The complete list — every `RELAY_*` variable with its default and meaning —
lives in [../deploy/.env.example](../deploy/.env.example), parsed by
`RelayConfig` ([../RelayCore/Sources/RelayCore/RelayConfig.swift](../RelayCore/Sources/RelayCore/RelayConfig.swift)).
Groups: server basics (`RELAY_HOST`/`RELAY_PORT`/`RELAY_DATA_DIR`/
`RELAY_LOG_LEVEL`), storage & retention (`RELAY_MAX_INBOX`,
`RELAY_INBOX_EVICTION`, `RELAY_TTL_DAYS`, `RELAY_CALL_TTL_SECONDS`,
`RELAY_MAX_MESSAGE_BYTES`, `RELAY_MAX_BLOB_BYTES`,
`RELAY_MAX_BLOB_BYTES_PER_IDENTITY`, `RELAY_MIN_FREE_BYTES`,
`RELAY_BLOB_DELETE_AFTER_FETCH_SECONDS`), identity & admission
(`RELAY_IDENTITY_KEY`, `RELAY_POW_DIFFICULTY`, `RELAY_ADMIN_TOKEN`,
`RELAY_METRICS_PUBLIC`), limits (`RELAY_DAILY_MESSAGE_LIMIT`,
`RELAY_HEARTBEAT_INTERVAL_SECONDS`, `RELAY_AUTH_TIMEOUT_SECONDS`,
`RELAY_IDENTITY_MESSAGE_BURST`, `RELAY_IDENTITY_MESSAGE_REFILL_PER_SEC`,
`RELAY_IDENTITY_FETCH_PER_MINUTE`, `RELAY_EPHEMERAL_PER_MINUTE`,
`RELAY_TRUSTED_PROXIES`), push wiring (`RELAY_PUBLIC_URL`,
`RELAY_PUSH_GATEWAY_URL`, `RELAY_PUSH_SHARED_SECRET`,
`RELAY_PUSH_REGISTER_SECRET`, `RELAY_PUSH_COALESCE_SECONDS`) and TURN
minting (`RELAY_TURN_SECRET`, `RELAY_TURN_TTL_SECONDS`).

Invalid or empty values silently fall back to defaults — the relay always
boots. Code-level constants that are not env-tunable (per-IP register/blob/
WebSocket buckets, cleanup interval, max ephemeral/block-list sizes) are
documented in `RelayConfig`.

## Run locally

```sh
cd relay
RELAY_DATA_DIR=$(mktemp -d) RELAY_PORT=8080 swift run Relay
```

Then `curl localhost:8080/health` — or point the app at `http://localhost:8080`
(plain HTTP is fine for local testing; message content is end-to-end
encrypted either way). `relay --healthcheck` runs the readiness probe Docker
uses and exits non-zero when `/ready` says degraded.

## Tests

`RelayCore` tests the hub/stores/limits in-process; `relay` tests the HTTP
and WebSocket layers over Vapor (XCTVapor):

```sh
cd RelayCore && swift test
cd relay && swift test
```

## Docker

The build context must be the repo root (the image copies in `../MeshCore`
and `../RelayCore`):

```sh
docker build -f relay/Dockerfile .
docker run -p 127.0.0.1:8080:8080 -v relay-data:/data <image>
```

The image ships a `HEALTHCHECK` running `relay --healthcheck` and a slim
runtime with only `libsqlite3-0` + TLS roots. Exposure (HTTPS/WebSocket
fronting — Caddy + Let's Encrypt on a VPS, or Tailscale Funnel on a home
box) is documented in `deploy/` and the self-host guide (PLAN §7).

## Layout

`RelayCore` ([../RelayCore/Sources/RelayCore](../RelayCore/Sources/RelayCore)):

| File | Role |
|---|---|
| `WebSocketHub.swift` | challenge auth, routing, fetch/ack, limits, bans |
| `RelayDatabase.swift`, `RelayDatabase+Stores.swift` | SQLite (WAL) database + store implementations |
| `InboxStore.swift`, `RegistrationStore.swift`, `BlocklistStore.swift` | inbox / registration / ban store facades over the database |
| `BlobStore.swift` | blob store: TTL, delete-after-fetch, quotas, watermark |
| `RateLimiter.swift` | per-IP and per-identity token buckets |
| `RelayIdentity.swift` | relay signing key generation/load/store |
| `RelayMetrics.swift` | counters, gauges, Prometheus rendering |
| `RelayConfig.swift` | `RELAY_*` env parsing + defaults |
| `RelayCoreServices.swift` | service container wiring |
| `ClientSocket.swift`, `PushNotifying.swift` | transport/push abstraction points |

`relay` (this package):

| File | Role |
|---|---|
| `Sources/relay/entry.swift` | `@main`, bootstrap, `relay --healthcheck` |
| `Sources/relay/Routes.swift` | HTTP routes + Vapor socket adapter |
| `Sources/relay/PushHook.swift` | fire-and-forget gateway notification (PLAN §8) |
| `Sources/relay/CleanupJob.swift` | periodic TTL sweep |
