# p2p-chat push gateway (PLAN §8)

Vapor 4 gateway that turns relay "new message" hooks into content-free APNs
pushes. This is the one accepted centralization in the design: iOS shows no
notifications for a killed app without APNs. The push itself carries NO
message content — the app wakes, background-pulls from its relay, and
decrypts locally.

## API

| Route | Auth | Purpose |
|---|---|---|
| `GET /health` | — | `{"ok":true,"version":1}` |
| `POST /register` | `X-Shared-Secret` when configured | Body `{"routingID": "<64-char hex>", "token": "<APNs device token hex>"}` — upserts the mapping, returns `{"ok":true}` |
| `POST /push` | `X-Shared-Secret` when configured | Body `{"routingID": "...", "relayURL": "..."}` (from the relay) — sends the payload below to every registered token, returns `{"sent": n}`; tokens APNs rejects as unregistered are pruned |

The push payload is always exactly:

```json
{"aps": {"alert": {"title": "New message", "body": "Open to fetch"},
         "sound": "default", "content-available": 1}}
```

No custom data fields — the push is a knock, not a message (PLAN §8:
"the push itself carries no message content").

## Environment variables

| Var | Default | Meaning |
|---|---|---|
| `GATEWAY_PORT` | `8081` | HTTP listen port |
| `GATEWAY_DATA_DIR` | `/data` | Token registry root (`tokens.json`) |
| `APNS_KEY_PATH` | unset | Path to the .p8 (PEM) APNs auth key |
| `APNS_KEY_ID` | unset | 10-char key id from the developer portal |
| `APNS_TEAM_ID` | unset | 10-char team id |
| `APNS_TOPIC` | `app.p2pchat` | App bundle id the pushes are sent to |
| `APNS_ENVIRONMENT` | `sandbox` | `sandbox` (api.development.push.apple.com) or `production` |
| `GATEWAY_SHARED_SECRET` | unset | When set, /register and /push require the matching `X-Shared-Secret` header |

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

The build context must be the repo root (the image copies in `../ChatCore`):

```sh
docker build -f push-gateway/Dockerfile .
docker run -p 8081:8081 -v gateway-data:/data \
  -v /srv/p2pchat/AuthKey_ABCDEFGHIJ.p8:/keys/apns.p8 \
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
| `Sources/push-gateway/entry.swift` | `@main`, `configure(...)` |
| `Sources/push-gateway/GatewayConfig.swift` | `GATEWAY_*` / `APNS_*` env parsing |
| `Sources/push-gateway/TokenStore.swift` | actor over `tokens.json` (routingID → tokens) |
| `Sources/push-gateway/PushSender.swift` | sender protocol, APNs impl, logging fallback, payload |
| `Sources/push-gateway/Routes.swift` | routes, validation, shared-secret check, pruning |
