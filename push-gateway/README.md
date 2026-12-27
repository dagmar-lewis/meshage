# meshage push gateway (PLAN §8 / PLAN-v5 §5.5)

Vapor 4 gateway that turns relay "new message" hooks into APNs pushes. This is
the one accepted centralization in the design: iOS shows no notifications for
a killed app without APNs. The push itself carries NO message content — at
most the sender's *sealed* notification preview (decision D2), which only the
recipient's Notification Service Extension can decrypt. The app wakes,
background-pulls from its relay, and decrypts locally.

## API

| Route | Auth | Purpose |
|---|---|---|
| `GET /health` | — | `{"ok":true,"version":1}` |
| `POST /register` | `X-Shared-Secret` when configured | Body `{"routingID": "<64-char hex>", "token": "<APNs device token hex>", "kind": "alert"\|"voip"}` (`kind` optional, default `alert`) — upserts the mapping, returns `{"ok":true}` |
| `POST /push` | `X-Shared-Secret` when configured | Body `{"routingID": "...", "relayURL": "...", "kind": "alert"\|"voip", "preview": "...?", "conv": "...?"}` (from the relay; `kind` optional default `alert`, `preview`/`conv` optional) — sends the payload below to every registered token, returns `{"sent": n}`. Tokens APNs rejects as dead (`410 Unregistered` / `400 BadDeviceToken`) are pruned; other rejections are logged and the token kept. |

The header value is compared in constant time. When `GATEWAY_SHARED_SECRET`
is unset the endpoints are open (the default compose keeps the gateway on an
internal network); the gateway logs one clear warning about this at startup.

### Payloads

Alert, no `preview` — the content-free knock, unchanged from PLAN §8:

```json
{"aps": {"alert": {"title": "New message", "body": "Open to fetch"},
         "sound": "default", "content-available": 1}}
```

Alert, with `preview` (decision D2): `mutable-content: 1` runs the
Notification Service Extension, which decrypts the opaque `preview` (HPKE to
the recipient's static key) and rewrites the alert; the fixed copy below is
the fallback shown when decryption fails:

```json
{"preview": "<opaque base64, sealed by the sender>",
 "conv": "<conversation id, omitted when absent>",
 "aps": {"alert": {"title": "Meshage", "body": "New message"},
         "sound": "default", "content-available": 1, "mutable-content": 1}}
```

Previews longer than 3000 bytes are dropped with a warning (payload stays
well under the 4 KB alert limit); the alert degrades to the content-free
shape. `conv` longer than 256 bytes is dropped too.

VoIP (kind `voip`) — sound only; `preview` is ignored:

```json
{"conv": "<conversation id, omitted when absent>",
 "aps": {"sound": "default"}}
```

APNs headers: alert pushes set `apns-collapse-id` = routingID (a burst of
hooks coalesces into one notification per device) and
`apns-expiration: 0` (fire once — a stale knock is useless, the app pulls on
foreground anyway). VoIP pushes set `apns-expiration: 0` (never deliver a
stale ring) and no collapse id (rings must not merge). Both stay under their
payload limits (4,096 alert / 5,120 VoIP).

## Rate limits

Per-calling-IP token buckets, best-effort (reset on restart): `/push` 600
requests/min, `/register` 120 requests/min. Exceeding the budget answers
`429`; capacity and refill are configurable via env (below).

## Stale tokens

A background sweep (default daily) removes registrations not re-registered
for 60 days, so `tokens.json` does not fill with tokens APNs will only
reject. State stays in the atomic `tokens.json` write and survives restarts.

## Environment variables

| Var | Default | Meaning |
|---|---|---|
| `GATEWAY_PORT` | `8081` | HTTP listen port |
| `GATEWAY_DATA_DIR` | `/data` | Token registry root (`tokens.json`) |
| `APNS_KEY_PATH` | unset | Path to the .p8 (PEM) APNs auth key |
| `APNS_KEY_ID` | unset | 10-char key id from the developer portal |
| `APNS_TEAM_ID` | unset | 10-char team id |
| `APNS_TOPIC` | `app.meshage` | App bundle id the pushes are sent to |
| `APNS_ENVIRONMENT` | `sandbox` | `sandbox` (api.development.push.apple.com) or `production` |
| `GATEWAY_SHARED_SECRET` | unset | When set, /register and /push require the matching `X-Shared-Secret` header |
| `GATEWAY_PUSH_RATE_PER_MIN` | `600` | /push token-bucket capacity per calling IP (burst = capacity, refilled continuously) |
| `GATEWAY_REGISTER_RATE_PER_MIN` | `120` | Same for /register |
| `GATEWAY_PRUNE_INTERVAL_SECONDS` | `86400` | How often the stale-token sweep runs; `0` disables it |
| `GATEWAY_TOKEN_TTL_DAYS` | `60` | Registrations unseen this long are swept |

Logging hygiene: routing IDs and device tokens are logged as prefixes only,
and the sealed `preview` is never logged.

When `APNS_KEY_PATH` / `APNS_KEY_ID` / `APNS_TEAM_ID` are all set, a real
`APNsPushSender` (APNSwift, JWT .p8 auth over HTTP/2) is used. When unset, the
gateway runs with a logging-only sender so self-hosters who skipped push (and
the test suite) work without Apple credentials (PLAN §8 documented tradeoff).

## Run locally

```sh
cd push-gateway
GATEWAY_DATA_DIR=$(mktemp -d) GATEWAY_PORT=8081 swift run PushGateway
```

## Docker

The build context must be the repo root (the image copies in `../MeshCore`):

```sh
docker build -f push-gateway/Dockerfile .
docker run -p 8081:8081 -v gateway-data:/data \
  -v /srv/meshage/AuthKey_ABCDEFGHIJ.p8:/keys/apns.p8 \
  -e APNS_KEY_PATH=/keys/apns.p8 \
  -e APNS_KEY_ID=ABCDEFGHIJ \
  -e APNS_TEAM_ID=XXXXXXXXXX \
  <image>
```

Deploy next to the default relay on the same VPS (PLAN §8); point the relay's
`RELAY_PUSH_GATEWAY_URL` at `http://push-gateway:8081` (compose network) and
share a `GATEWAY_SHARED_SECRET` / `RELAY_PUSH_SHARED_SECRET` pair.

## Layout

| File | Role |
|---|---|
| `Sources/push-gateway/entry.swift` | `@main`, `configure(...)`, pruner wiring |
| `Sources/push-gateway/GatewayConfig.swift` | `GATEWAY_*` / `APNS_*` env parsing |
| `Sources/push-gateway/TokenStore.swift` | actor over `tokens.json` (routingID → tokens), stale sweep |
| `Sources/push-gateway/PushSender.swift` | sender protocol, APNs impl, logging fallback, payloads + request headers |
| `Sources/push-gateway/Routes.swift` | routes, validation, shared-secret + rate-limit checks, pruning |
| `Sources/push-gateway/RateLimiter.swift` | per-IP token buckets |
| `Sources/push-gateway/StaleTokenPruner.swift` | periodic stale-registration sweep |
