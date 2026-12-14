# p2p-chat relay — the ONE Docker image (PLAN §7)

Vapor 4 relay for the p2p-chat P2P messenger. Store-and-forward inboxes,
attachment blob store (TTL), signed registration, quota + rate-limit abuse
controls, and a fire-and-forget hook to the push gateway. Speaks the shared
ChatCore envelope protocol (PLAN §5); sees only ciphertext, recipient
fingerprints, sizes and timestamps — never plaintext.

## HTTP + WebSocket API

| Route | Auth | Purpose |
|---|---|---|
| `GET /health` | — | `{"ok":true,"version":1}` |
| `POST /register` | body `{"pub": <IdentityPublicBundle.base64>, "sig": <base64 ECDSA over "register">}` | Signed registration; returns `{"ok":true,"routingID":"<hex>"}` |
| `GET /blob/:id` | rate-limited | Fetch attachment blob (`application/octet-stream`), 404 if absent/expired |
| `PUT /blob/:id` | `X-Chat-Sender: <bundle b64>` + `X-Chat-Sig: <sig over "PUT:<id>">`, must be registered | Upload blob up to `RELAY_MAX_BLOB_BYTES` (413 above), 201 on success |
| `GET /ws` | challenge → signed hello (below) | Envelope transport |

Blob IDs must be canonical lowercase UUIDs — anything else (`..`, `/`,
uppercase, braces) is rejected before any filesystem access.

### WebSocket protocol (relay-internal, one ChatCore JSON envelope per frame)

1. Server sends `Envelope(type: .hello, body: <32 random bytes as hex>)`.
2. Client replies `Envelope(type: .hello, sender: <bundle b64>, body: <challenge body echoed>, sig: <DER>)`
   — the signature covers `signingBytes()` which includes the echoed nonce, proving
   key possession. The signed hello doubles as registration. On failure the
   relay sends `{"relayError":"auth"}` and closes; on success there is no
   reply — the socket simply stays open and is authenticated as
   `Fingerprint.routingID(for:)` (64-char hex).
3. Authenticated messages:
   - `.msg` / `.chunk` / `.endpoints` (signed) → routed verbatim to the
     recipient if connected, else queued in the recipient inbox
     (max `RELAY_MAX_INBOX`, else `{"relayError":"quota"}` on the sending
     socket). The push hook fires only when queueing, never on live delivery.
   - `.fetch` → streams ALL queued envelopes verbatim, then a sentinel
     `Envelope(type: .fetch, body: "done")`. Envelopes remain queued until acked.
   - `.ack` (bare, `id` = envelope id, no `to`) → deletes that queued envelope.
   - `.receipt` / `.typing` / routed `.ack` (with `to`) → direct-transport-only,
     answered with `{"relayError":"unsupported-type"}`.

Relay-only error frames are plain JSON `{"relayError":"<code>","detail":"..."}`:
`auth`, `bad-envelope`, `bad-sig`, `bad-recipient`, `unsupported-type`,
`quota`, `rate`, `too-large`, `already-authed`.

`fetch`/`ack` are session-scoped control messages (transport-level auth only);
routed `.msg`/`.chunk`/`.endpoints` envelopes are always signature-verified
before routing.

## Environment variables

| Var | Default | Meaning |
|---|---|---|
| `RELAY_HOST` | `0.0.0.0` | Listen address — must stay 0.0.0.0 in Docker |
| `RELAY_PORT` | `8080` | HTTP/WebSocket listen port |
| `RELAY_DATA_DIR` | `/data` | Root for `inboxes/`, `blobs/`, `registered/` |
| `RELAY_MAX_INBOX` | `500` | Queued envelopes per identity before "quota" |
| `RELAY_TTL_DAYS` | `7` | Retention for inbox envelopes and blobs |
| `RELAY_MAX_MESSAGE_BYTES` | `1048576` | Max WebSocket frame (envelope JSON) size |
| `RELAY_MAX_BLOB_BYTES` | `26214400` | Max blob size (PLAN §13: 25 MB) |
| `RELAY_DAILY_MESSAGE_LIMIT` | `5000` | Per-identity routed-message cap per UTC day |
| `RELAY_PUSH_GATEWAY_URL` | unset | Base URL of the push gateway (PLAN §8); unset = no push hook |
| `RELAY_PUSH_SHARED_SECRET` | unset | Sent as `X-Shared-Secret` to the gateway |
| `RELAY_PUBLIC_URL` | unset | Public https URL advertised in push payloads |

Abuse-control token buckets (code defaults, PLAN §12): register 10/min/IP,
blob 60/min/IP, WebSocket messages 60/min/IP; per-identity daily cap as above.
A TTL sweep runs every 10 minutes (expired envelopes, expired blobs, stale
buckets).

## Run locally

```sh
cd relay
RELAY_DATA_DIR=$(mktemp -d) RELAY_PORT=8080 swift run Relay
```

## Docker

The build context must be the repo root (the image copies in `../ChatCore`):

```sh
docker build -f relay/Dockerfile .
docker run -p 8080:8080 -v relay-data:/data <image>
```

Exposure (HTTPS/WebSocket fronting — Caddy + Let's Encrypt on a VPS, or
Tailscale Funnel on a home box) is documented in `deploy/` and the self-host
guide (PLAN §7).

## Layout

| File | Role |
|---|---|
| `Sources/relay/entry.swift` | `@main`, `configure(...)`, service container |
| `Sources/relay/RelayConfig.swift` | `RELAY_*` env parsing |
| `Sources/relay/InboxStore.swift` | actor, file-per-envelope inboxes, TTL purge |
| `Sources/relay/BlobStore.swift` | actor, UUID blobs + meta sidecars, TTL purge |
| `Sources/relay/Registration.swift` | signed registrations + daily counters |
| `Sources/relay/RateLimiter.swift` | per-IP token buckets |
| `Sources/relay/WebSocketHub.swift` | challenge auth, routing, fetch/ack, limits |
| `Sources/relay/Routes.swift` | HTTP routes + Vapor socket adapter |
| `Sources/relay/CleanupJob.swift` | periodic TTL sweep |
| `Sources/relay/PushHook.swift` | fire-and-forget gateway notification (PLAN §8) |
