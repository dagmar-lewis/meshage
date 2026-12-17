# Meshage overhaul plan (v5)

**Status:** proposed — waiting on the decisions in §10.
**Date:** 2026-12-16. **Baseline:** `main` at `2b3b812` plus the uncommitted M6 (calls) work in the tree.
**Scope:** delivery reliability, one relay URL for everything, relay capacity, the iOS client, app design.

[PLAN.md](PLAN.md) (v4) is untouched and remains the record of what was built. This file is the
forward plan; once the decisions in §10 are made it can be folded into PLAN.md as v5.

**How I read the brief** — correct me if this is wrong: *"the call part should be part of the main
relay so only one URL is needed"* means the relay URL a person already enters should be the only
thing the app ever needs. Call signaling, call wake-ups, push registration and call media relay
(STUN/TURN) are all discovered from it, and nothing else is typed into Settings.

---

## 0. Evidence standard

Nothing in the repository was changed to produce this plan (apart from creating this file and
build artefacts in ignored directories). Every claim below carries one of these labels:

| Label | Meaning |
|---|---|
| **[code]** | Read in this repository; line numbers are from today's working tree |
| **[run]** | Executed on this machine today |
| **[src]** | I fetched the primary source and read the quoted text |
| **[agent]** | A research agent fetched the source; I did not re-fetch it |
| **[GK]** | General knowledge — verify before relying on it |

Limits of the research, stated plainly: the web-search tool was rate-limited for this account
(resets 2026-12-24), so verification was done by fetching known URLs directly. The visual
reference libraries the `dagmar-design` skill names (Mobbin, Refero, 21st.dev, Dribbble) are
login-walled or bot-walled and **could not be viewed**; the design section is calibrated from
Apple's HIG, public support/docs from Signal, SimpleX, Briar and Session, and this repo's own
screenshots. No performance number in this document is a measurement of Meshage.

---

## 1. Baseline today **[run]**

| Component | Command | Result |
|---|---|---|
| `MeshCore` | `swift test` | 48 tests, 9 suites — **pass** |
| `relay` | `swift test` | 44 tests, 7 suites — **pass** |
| `app` | `xcodebuild … -destination 'generic/platform=iOS Simulator'` | **builds** |
| `push-gateway` | `swift test` | **does not compile** |

The push gateway failure blocks the whole Docker stack, because `relay` has `depends_on: push-gateway`
(`deploy/docker-compose.yml:38-39`), so `docker compose up --build` cannot produce a running relay today.
Two errors in `push-gateway/Sources/push-gateway/PushSender.swift`:

- line 88 — `.voIP` is not a member of `APNSPushType`; the library's case is `.voip` **[code]**
  (`APNSwift/Sources/APNSCore/APNSPushType.swift:21`).
- line 96 — `generic parameter 'some APNSMessage' could not be inferred`, a knock-on of the
  ternary at line 87 returning two different payload types.

What the existing tests do not cover at all: heartbeats, reconnects, outbox retries, foreground
validation, push-token registration, more than one client IP, or any load.

---

## 2. Why messages hang — root causes, ranked

| # | Cause | Evidence | What you see | Fixed in |
|---|---|---|---|---|
| R1 | **Everyone shares one rate-limit bucket.** WS messages are limited per IP to 60/min, refilling 1/s. Behind Caddy (compose default) or Tailscale Funnel, every client appears as the proxy's address, so the *entire relay* gets 60 messages then 1/second. `fetch` uses the same bucket. | `relay/Sources/relay/RelayConfig.swift:40`, `Routes.swift:157`, `WebSocketHub.swift:212,245` **[code]** | With 3+ active people, messages stop arriving; the sender still sees "Sent" | P0, P1 |
| R2 | **The app ignores relay errors.** `{"relayError":…}` frames fail envelope decoding and are logged as "tolerated". Rate, quota, bad-recipient and bad-signature rejections are all silent. | `app/Sources/Core/RelayClient.swift:133-138` **[code]** | Rejected messages show as sent | P1 |
| R3 | **Live delivery is send-to-socket *or* store, never both, and nothing checks the socket is alive.** A recipient whose phone was suspended still has a session entry; the message is written into a dead socket and is never stored or pushed. | `WebSocketHub.swift:265-273` **[code]**; no ping anywhere in `relay/Sources` **[code]** | Message lost for good | P0, P1 |
| R4 | **"Sent" means "written to the local socket".** There is no relay acknowledgement, and the sealed envelope is not persisted, so a failed message cannot be retried. | `MessageService.swift:334-336`, `Models.swift:97-124` **[code]** | "Sent" forever, never delivered | P1 |
| R5 | **The outbox is written and never drained.** Rows are inserted on commit; `pendingOutbox` and `updateOutbox` have no callers. | `ChatStore.swift:233-240, 263-283` **[code]** | Nothing retries after a drop | P1 |
| R6 | **Half-open sockets on the phone.** No client heartbeat. On foreground the app only reconnects if its cached state is not `.connected`, so a socket that died while suspended is reused. | `RelayClient.swift` (no `sendPing`), `MessageService.swift:92`, `MeshageApp.swift:131-137` **[code]** | "Connected" shown, nothing arrives, sends go nowhere | P1 |
| R7 | **Reconnect gives up after 5 attempts (~62 s)** until the next foreground. No network-path monitoring, no jitter. | `RelayClient.swift:83-97` **[code]** | "Failed" until the app is relaunched | P1 |
| R8 | **The relay is acked before the message is saved.** Acks are sent on receipt; persistence happens later in fire-and-forget tasks. Suspend the app in between and the relay has already deleted the message. | `RelayClient.swift:157-165`, `MessageService.swift:67-69` **[code]** | Rare, permanent loss | P1 |
| R9 | **Push cannot work end to end.** There is no app delegate, so the APNs token is never captured (`handleAPNsToken` has no callers). Tokens are posted to a `push.gatewayURL` setting that nothing ever sets, to a gateway that is not exposed and requires a shared secret the app does not send. | `MeshageApp.swift:143-147`, `PushService.swift:45-63`, Caddyfile `:18-27` **[code]** | Nothing arrives until the app is opened | P0, P2 |
| R10 | **Out-of-order delivery loses the earlier message.** A later `seq` advances the watermark past a gap; the missing message is then rejected as old when it arrives. | `MessageService.swift:459, 476-482` **[code]** | Silent loss in rare reorderings | P1 |
| R11 | **Server WebSocket frames are capped at 16 KiB** (Vapor's default; the route does not override it), so the hub's 2 MiB check is unreachable and `chunk` envelopes (~349 KiB) cannot cross the relay, contrary to protocol-spec §3/§10. | `Routes.swift:155`; Vapor `RoutesBuilder+WebSocket.swift:13-15` **[code]** | Latent; attachments use HTTP today | P0 |
| R12 | **The push gateway does not compile** (§1). | **[run]** | Stack cannot be built | P0 |

Calls have their own defects **[code]**:

| # | Cause | Evidence | Effect |
|---|---|---|---|
| C1 | Signaling dials direct first (3 s + 8 s timeouts) and only then falls back to relay. | `MessageService.swift:424-442` | Up to 11 s before an offer is even sent when peers are apart |
| C2 | Every direct call signal waits 8 s for an ack that call envelopes can never produce. | `MessageService.swift:297, 306-316` | Hang-up and decline take 8 s to tear down locally |
| C3 | CallKit is reported only after the relay fetch delivers the offer. Apple says to report from the push payload immediately and connect in parallel. | `MeshageApp.swift:65-68`, `CallService.swift:233`; Apple PushKit article **[src]** | Risk of the system killing the app on wake |
| C4 | TURN needs a second URL, username and password typed by hand. | `SettingsView.swift:308-366`, `WebRTCCallSession.swift:284-306` | The "second URL" problem |
| C5 | Non-trickle ICE with a 2 s gather cap; late candidates are discarded. | `WebRTCCallSession.swift:264-280, 335-337` | Calls fail on hard NATs |

---

## 3. Target architecture: one URL

```
        ┌──────────────────────────── iPhone ────────────────────────────┐
        │  RelayConnection (one socket, heartbeat, backoff, outbox)      │
        │  Notification Service Extension (decrypts previews only)       │
        └───────────────┬───────────────────────────────┬─────────────────┘
             wss://relay/ws                  SRTP media (STUN/TURN, same host)
                        │                                      │
        ┌───────────────▼──────────────────┐        ┌─────────▼─────────┐
        │ RELAY  (the only URL the app     │        │ coturn            │
        │ knows)                           │        │ use-auth-secret   │
        │  • auth + welcome (heartbeat,    │        │ (shares a secret  │
        │    ICE servers, capabilities)    │        │  with the relay)  │
        │  • store-first inbox             │        └───────────────────┘
        │  • TURN credentials (REST scheme)│
        └───────────────┬──────────────────┘
                        │ internal, never exposed
        ┌───────────────▼──────────────────┐
        │ PUSH GATEWAY  →  APNs            │
        └──────────────────────────────────┘
```

| The app needs | Today | Target |
|---|---|---|
| Message signaling | relay socket | unchanged |
| Call signaling | dial direct first, then relay | the hot relay socket; direct only if a session already exists |
| Register for push | app → gateway `/register` (never works) | `relayPushToken` on the authenticated relay socket; relay forwards internally with the shared secret |
| Notification text | none — "New message / Open to fetch" | an end-to-end-sealed preview in the push, decrypted on device (decision D2) |
| Incoming-call wake | content-free VoIP push, CallKit reported late | VoIP push carrying a sealed call header; CallKit reported immediately |
| STUN / TURN | STUN guessed from the relay host; TURN typed by hand | `welcome.iceServers`, with short-lived TURN credentials minted by the relay |
| Heartbeat policy | none | `welcome.heartbeatIntervalMs` |
| Clock for call staleness | device clock only | `welcome.serverTimeMs` |
| What the relay supports | unknown | `welcome.features` (push, turn, …) so the app degrades gracefully |

The TURN credential scheme is the standard "TURN REST API": username is the expiry timestamp,
password is `base64(HMAC-SHA1(secret, username))`, and "the only interaction needed between the
web service and the TURN service is to share a secret key" **[src]** (draft-uberti-behave-turn-rest-00
§2.2). coturn enables it with `use-auth-secret` and `static-auth-secret` **[src]** (coturn example
`turnserver.conf`). A Swift-native TURN server does not exist **[agent]**, so coturn stays a
sidecar on the same host; the *user* never sees its address.

---

## 4. The delivery contract

This is the core change. Everything in P1 implements it.

### 4.1 Client message states

| State | Means | Glyph |
|---|---|---|
| `sending` | sealed envelope saved in the outbox, not yet confirmed | clock |
| `sent` | relay (or direct peer) confirmed it durably | one check |
| `delivered` | recipient device saved it and sent a sealed receipt | two checks |
| `read` | recipient read it (setting) | two checks, filled |
| `failed` | relay rejected it, or retries exhausted — **tap to retry** | red `!` + banner |

Today `sent` is set on socket write and nothing ever reaches `delivered` on the relay path: the
receipt code is direct-only and the relay path was never built (`MessageService.swift:530-531`) **[code]**.

### 4.2 Relay rules (at-least-once)

```
Sender                      Relay                               Recipient
  │ msg{id,seq,sig,body}      │                                   │
  ├──────────────────────────►│ verify signature · limits          │
  │                           │ 1. COMMIT to the recipient inbox   │
  │◄── relayReceived{id} ─────┤ 2. session live? push the frame ──►│ verify · decrypt · COMMIT to DB
  │      (state → sent)       │ 3. otherwise: push notification    │
  │                           │◄──────────────── relayAck[id] ─────┤  (only after the commit)
  │                           │ DELETE the inbox row               │
  │◄── receipt{delivered} ────┤ (sealed; routed like any message)  │
```

1. **Store first.** Every envelope is committed before anything else happens. A dead socket can
   no longer lose a message; the next `fetch` returns it.
2. **`received` means durable.** The relay answers the sender only after the commit. Retries carry
   the same envelope `id`, and `(recipient, envelope id)` is unique in the inbox, so a retry is
   idempotent and gets the same `received`.
3. **Ack after save.** The recipient acks only once the message is in its database.
4. **Dedupe by `id`** on the client (already exists).

### 4.3 Wire additions

Relay control frames are JSON objects with a `relay` prefix, not `Envelope`s, so the envelope
format and its signature rules stay exactly as they are. Old clients already tolerate unknown
JSON on the socket (`RelayClient.swift:133-138`) **[code]**, so old app ↔ new relay and new app ↔
old relay both keep working; the new app simply falls back to today's behaviour when no
`relayWelcome` arrives.

| Direction | Frame | Purpose |
|---|---|---|
| relay → app | `{"relayWelcome":{…}}` | sent after a valid signed hello; today the relay confirms nothing and the client sets `.connected` on its own (`RelayClient.swift:122`, `WebSocketHub.swift:181-184`) **[code]** |
| relay → app | `{"relayReceived":"<id>"}` | durable acknowledgement to the sender |
| relay → app | `{"relayError":"quota","ref":"<id>","detail":"…","retryAfterMs":30000}` | existing frame, plus `ref` and `retryAfterMs` so the app can map it to a message |
| relay → app | `{"relayNotify":{"pending":12}}` | mail waiting; sent after `welcome` and when a live write fails |
| relay → app | `{"relayFetched":{"remaining":0}}` | end of a fetch page |
| app → relay | `{"relayFetch":{"limit":100,"cursor":null}}` | paginated catch-up instead of "stream everything" |
| app → relay | `{"relayAck":["id","id"]}` | batched ack; the bare `ack` envelope keeps working for old clients |
| app → relay | `{"relayPushToken":{"kind":"alert","token":"…"}}` | bound to the authenticated identity — nobody can register a token for someone else |
| app ↔ relay | `{"relayPing":1}` / `{"relayPong":1}` | app-level liveness, because `URLSessionWebSocketTask` gives no callback for server ping frames |

The codec lives in MeshCore as `RelayFrame.swift`, shared by app and relay.

---

## 5. Relay redesign

### 5.1 Connection layer

- **Heartbeat.** WebSocketKit already ships `pingInterval`, which pings and closes the socket with
  1006 if no pong arrives before the next ping; the relay never sets it **[code]**
  (`websocket-kit/Sources/WebSocketKit/WebSocket.swift:93`, `:310-339`). Set it to 30 s (env
  `RELAY_HEARTBEAT_INTERVAL_SECONDS`) and record `lastPong` through `onPong`. Worst-case removal of
  a dead session is then 60 s. Chosen below the 60 s idle timeouts that are common in front of
  servers (nginx `proxy_read_timeout`, AWS ALB) **[agent]**, and in line with what large apps do:
  Signal 30 s foreground, Discord 45 s, Telegram ~60 s **[agent]**.
- **Auth deadline.** Close sockets that do not authenticate within 10 s. Today they stay in
  `sessions` forever **[code]**.
- **Frame size.** Pass `maxFrameSize: config.maxMessageBytes` on the `/ws` route (fixes R11).
- **Ordered, bounded processing per connection.** Replace the unstructured `Task` per frame
  (`Routes.swift:161-167`) with one serial consumer per connection and a bounded buffer; a client
  that outruns its buffer is slowed, not allowed to grow memory without limit.
- **Backpressure on writes.** `send` currently passes `promise: nil` (`Routes.swift:188`), which
  gives no completion signal; WebSocketKit documents the promise as "completed when the write is
  complete" **[code]**. Await it with a timeout, cap buffered outbound bytes per connection, and
  drop the session when the cap is exceeded.
- **State where it belongs.** Keep per-connection state in a per-connection value owned by its
  event loop. The hub shrinks to a routing table sharded by routing ID (e.g. 64 shards), so no
  single actor's mailbox sits under every frame. Blocking an event loop stalls every channel on it
  **[agent]** (swift-nio README), so signature checks move off the loop.

### 5.2 Routing and inbox

- Store-first routing per §4.2.
- Paginated `fetch` (100 per page) and batched `relayAck`; today `fetchAll` returns the whole inbox
  and `ack` is a linear search **[code]** (`InboxStore.swift:63-80`).
- A session counts as "live" only if `lastPong` is within two intervals.
- `.call` envelopes are never delayed or coalesced.

### 5.3 Limits that survive proxies and carrier NAT

- **Real client IP.** Honour `X-Forwarded-For` only when the TCP peer is in
  `RELAY_TRUSTED_PROXIES` (default: loopback and private ranges, which covers the compose network
  and Funnel's local proxy).
- **Per-identity limits for authenticated traffic**, because many people share one address behind
  carrier NAT: message bucket (starting values: burst 60, refill 20/s), daily cap unchanged
  (5,000), generous buckets for acks and fetches (600/min).
- **Per-IP only before authentication** (connect and auth-failure rates) and as a coarse backstop
  after it (e.g. 6,000 msg/min/IP).
- Every rejection carries `ref` and `retryAfterMs`.

### 5.4 Storage

- Replace the file-per-envelope inbox and file-per-identity registration store with **SQLite in
  WAL mode**, via the system `SQLite3` module behind a small actor (one serialized writer,
  readers for fetch). WAL lets readers and the writer proceed concurrently **[agent]** (sqlite.org/wal).
  Do **not** use GRDB here: its README says Linux support "is not automatically tested, and not
  officially maintained" **[src]**, and the relay runs on Linux.
- Schema: `inbox(recipient, seq AUTOINCREMENT, envelope_id, sender, type, ts, payload)` with
  `UNIQUE(recipient, envelope_id)` and an index on `(recipient, seq)` and on `ts` for TTL deletes;
  `registrations(…)` with the daily counter in memory and flushed periodically. Today every routed
  message rewrites the identity's JSON file (`Registration.swift:80-92`) **[code]**.
- `received` is sent after commit. Under load, group concurrent inserts into one transaction
  (up to 32 inserts or 5 ms) to amortise the sync. Whether `synchronous=FULL` or `NORMAL` is
  enough is decided by the load test in §5.7.
- Spike first (half a day): confirm the `SQLite3` module builds in `swift:6.4-noble` and that
  `libsqlite3-0` is present in the `noble-slim` runtime image (`relay/Dockerfile`), else add it.
- Blobs stay on disk, but are **streamed** to and from disk instead of buffered whole
  (`Routes.swift:118-151` buffers up to 25 MiB per request, `entry.swift:34`). Add a per-identity
  byte quota and a disk watermark that refuses uploads when the volume is nearly full.
- Keep Postgres as the multi-node path: Synapse runs production on Postgres and SimpleX supports
  it **[agent]**.

### 5.5 Push pipeline

- Token registration arrives over the authenticated socket and is forwarded by the relay to the
  gateway's existing `/register` with `X-Shared-Secret`. The gateway stays unexposed, which is
  what the Caddyfile and self-host guide already describe but the app never did **[code]**.
- **Coalesce**: at most one alert push per recipient per 5 s unless their inbox has been drained.
  Today one push fires per envelope (`WebSocketHub.swift:292`, `PushHook.swift:67-69`) **[code]**.
- Use `apns-collapse-id` per recipient; alert pushes are visible with `mutable-content: 1` (for
  the extension); VoIP pushes use `apns-expiration: 0` and stay under the 5,120-byte VoIP payload
  limit (4,096 for alerts) **[agent]** (Apple: sending notification requests to APNs).
- Relays without a gateway advertise `push: false` and the app says so in Settings.

### 5.6 Observability

- `swift-metrics` with `swift-prometheus` **[agent]** (SSWG sandbox project). Metrics: connected
  sessions, unauthenticated sockets, inbox depth (total and per-recipient histogram),
  enqueue→delivery and delivery→ack latency, pong misses, write failures, push lag, blob bytes in
  flight, DB commit latency.
- `/health` (alive) and `/ready` (DB writable, disk under watermark); `/metrics` on the internal
  port only.
- The push gateway gets metrics too: sent, rejected, unregistered tokens pruned.

### 5.7 Capacity: targets, then proof

No throughput has ever been measured for this relay, so these are **targets to validate, not
predictions**. Build a load generator that speaks the real protocol — a small Swift executable
reusing MeshCore's `SoftwareIdentityKeystore` to sign envelopes and WebSocketKit as the client —
because k6 cannot produce this protocol's signatures. k6 is still useful for raw connection-count
tests **[agent]** (k6 `websockets` module).

| Scenario | Load | Pass criteria |
|---|---|---|
| S1 idle | 10,000 authenticated connections, no traffic | RSS < 2 GB; all sessions evicted within 90 s after clients vanish |
| S2 chat | 1,000 senders × 10 msg/min | `relayReceived` p95 < 100 ms; end-to-end p95 < 250 ms; **zero loss** |
| S3 reconnect storm | 5,000 clients reconnect within 10 s | all inboxes drained within 30 s; no `rate` errors |
| S4 backlog | 500 queued envelopes × 1,000 recipients | drained within 60 s; zero loss |
| S5 blobs | 50 concurrent 10 MiB uploads | RSS < 1 GB; no 5xx |

### 5.8 Scaling tiers

- **Tier 1 — one node** (§5.1–5.7). Everything above. Comfortable target: thousands of people.
- **Tier 2 — several nodes behind a load balancer.** Any node can serve any client because the
  inbox owns durability and routing state is advisory. Needed: shared storage (Postgres) and a
  presence bus (`PresenceBus` protocol: `publish(recipient, notify)` / `subscribe`) over Redis or
  NATS, plus session affinity or reconnect-to-any. Cloudflare's WebSocket guidance notes session
  affinity for load-balanced origins **[agent]**. Build the interfaces in P3; implement when S1–S3
  say so.

### 5.9 Hardening found along the way **[code]**

- Push tokens can today be registered for any routing ID by anyone (no auth on the binding) —
  closed by §5.5.
- No per-identity blob quota; disk can be filled by one identity — §5.4.
- Unauthenticated sockets are never evicted — §5.1.
- Debug logs print routing-ID prefixes; keep debug off in production and revisit what is logged.

---

## 6. iOS client redesign

### 6.1 Connection manager

- **Off the main actor.** `RelayClient` and the whole receive/decode path are `@MainActor` today
  (`RelayClient.swift:15`) **[code]**. GRDB's async reads and writes never block the main thread
  **[agent]**, so persistence moves off main as well.
- **One reader, one writer.** A single read loop feeds an `AsyncStream`; a single serialized writer
  guarantees frame order (acks and messages are sent from unstructured tasks today).
- **Heartbeat.** `sendPing` every 30 s; no pong within 10 s → tear down and reconnect now, rather
  than waiting minutes for TCP to fail. `URLSessionWebSocketTask` has no keepalive option of its
  own **[agent]**.
- **Validate on every foreground and on every network change.** Never trust cached `.connected`:
  ping with a 5 s deadline, reconnect on failure. Drive this from `NWPathMonitor` (exists in the
  installed SDK **[code]**); reconnect immediately when the path becomes satisfied again.
- **Backoff that never gives up:** full jitter `random(0, min(60 s, 1 s · 2^attempt))`, reset on
  success, paused while the path is unsatisfied. Full jitter measured best in AWS's study
  **[agent]**; Signal iOS retries with no cap **[agent]**.
- **States for the UI:** `connecting`, `connected(since:)`, `reconnecting(in:)`,
  `offline(reason:)`.

### 6.2 Send pipeline and outbox

- Persist the **sealed wire envelope** in `outbox` in the same transaction as the message row, so
  a retry resends identical bytes (same `id`, `seq`, ciphertext).
- A drain loop sends per conversation in `seq` order, triggered by: send, reconnect, foreground,
  and retry timers. `sent` only on `relayReceived` (or the peer's ack on a direct link).
- An explicit `relayError` with a `ref` marks that message `failed(reason)`; transient failures
  keep retrying. Tap-to-retry re-queues.
- Matrix's Rust SDK uses the same shape — persisted per-room queues, sent in order, idempotent
  transaction IDs **[agent]**.

### 6.3 Receive pipeline and gaps

- One serial processor per conversation: verify → decrypt → commit → ack (batched). No more
  fire-and-forget task per envelope.
- Keep skipped chain keys in a small bounded buffer so a late message inside a short gap can still
  be decrypted (the hash ratchet can derive forward, never backward). After a timeout, close the
  gap and show a "some messages were missed" divider instead of losing the later messages (R10).
- Sealed delivery and read receipts over relay, as `msg`-kind payloads per protocol-spec §3, so
  they work through old relays too.

### 6.4 Lifecycle

- **App delegate** (`@UIApplicationDelegateAdaptor`): APNs token capture, notification delegate
  (show in the foreground, open the conversation on tap). Fixes R9.
- **`.background`:** call `beginBackgroundTask` first, let in-flight sends and acks finish, close
  the socket cleanly, end the task. Apple: time is finite and the app is killed if the task is not
  ended before it expires **[agent]**.
- **`.active`:** validate or reconnect, drain the outbox, sync the inbox.
- **Notification Service Extension** (decision D2): the sender attaches an end-to-end-sealed
  preview to the envelope (optional `push` field: HPKE to the recipient's static agreement key,
  separate info string, contains message `id`, sender name, a short text or "Photo"). The relay
  copies the opaque blob into the push; the extension decrypts it and rewrites the alert.
  SimpleX's "Instant" notifications work this way: encrypted payloads through the push server,
  decrypted on device **[agent]**. Apple lists "decrypt an encrypted data block" as a use for the
  extension **[agent]**.
  - The extension **never opens the message database or touches the ratchet**. GRDB's own guide
    warns that sharing SQLite between processes is "extremely difficult on iOS … almost impossible
    to test" and that its observation cannot see another process's writes **[src]** — so this plan
    deliberately avoids the shared-database approach.
  - The agreement key is already stored `AfterFirstUnlockThisDeviceOnly` (`Keychain.swift:22`),
    which is what allows decrypting while the phone is locked; add a keychain access group shared
    with the extension.
  - If decryption fails, fall back to "New message". Apple: without the extension's result, "the
    system displays the original content" **[agent]**.
  - Known limit, to record in the threat model: the relay can replay or strip a preview. It cannot
    read or forge one, and the thread itself is always fetched and signature-verified.

### 6.5 Calls

- **Signal over the hot relay socket**; use a direct session only when one is already open. Fixes
  C1. Call signals never wait for a message ack (C2).
- **Report to CallKit immediately from the push.** The offer carries a sealed call header
  (`callID`, caller name, video flag). The VoIP push handler decrypts it, calls
  `reportNewIncomingCall` with the real caller, and fetches the SDP in parallel. Apple's text:
  "While CallKit processes your request, establish a connection to your VoIP server in parallel",
  and for an answer before the connection exists, "don't fulfill the CXAnswerCallAction …
  immediately" **[src]** (Responding to VoIP Notifications from PushKit). If the offer cannot be
  fetched, end the call with `CXCallEndedReason.failed` **[src]**. Never send a second push to
  cancel a call **[src]**.
- **ICE servers from `welcome`**: STUN on the relay host plus TURN with credentials the relay
  mints (TTL 10 min; an allocation outlives the credential **[agent]**). Remove the TURN fields
  from Settings (C4). coturn's relay port range is sized for concurrent relayed calls — the
  current 40 ports are documented as "plenty for personal use" (`docker-compose.yml:93`).
- **Trickle ICE**: send candidates as they are generated (`.ice` already exists in `CallSignal`)
  and raise the gather cap (C5).
- Funnel mode exposes only port 443, so TURN is unreachable there; calls fall back to direct and
  overlay paths. Say so in the app and the guide.

### 6.6 Performance and data

- Paginate messages (last 50, page up on scroll). Every conversation currently loads its entire
  history into memory (`ChatStore.swift:49-65`) **[code]**.
- Downsample images off the main thread with ImageIO and cache thumbnails; today full-size images
  are decoded synchronously inside the view body (`ChatView.swift:310-312`) **[code]**.
- Replace `print` with the existing `os.Logger` categories.
- Delete the stale `app/P2PChat.xcodeproj` (git-ignored, still on disk).

---

## 7. Design — following the `dagmar-design` method

The skill's method is Brief → References → Direction → Build → Review. The skill is written for
web pages; its method transfers, with one change: its `impeccable` detector scans web DOM, so for
SwiftUI its rule list becomes a manual review checklist.

### 7.1 Brief

```
Audience:   ordinary iPhone users who want private chat without accounts or phone numbers,
            and the people they persuade to install it
Goal:       send a message and trust that it arrived — feel as finished as iMessage or WhatsApp
Tone:       quiet, precise, trustworthy; plain words, no cryptography jargon
Sections:   Onboarding → Chats → Thread → Contacts / Add / My card → Settings → Calls
Constraints: SwiftUI, iOS 17+ (iOS 26 APIs behind availability checks), the existing
            Palette / Theme / Components tokens, Apple HIG
```

### 7.2 Why the current app reads as lackluster **[code]**

There is a real base to build on: the "Verdigris" tokens are sensible (tinted neutrals, one
accent, no gradients). The problems are specific:

1. **The conversation list is not a conversation list.** Rows show a name and a connection badge —
   no message preview, no timestamp (`ConversationsView.swift:65-102`). This is the loudest
   "not a real messenger" signal.
2. **"Offline" is the second-most-prominent element**, in the list and the thread header, and it
   is the default even when messaging works fine over the relay (reachability is only populated
   on send/receive, `MessageService.swift:368`). People read it as "broken".
3. **Delivery states are unreadable.** Glyphs are 9 pt, and "sent" vs "delivered" differ only by a
   circle outline; failed messages have no retry (`ChatView.swift:280-290`).
4. **Hard-coded 9–10 pt type** ignores Dynamic Type (`ChatView.swift:267, 284, 289, 293`).
5. **No app icon or asset catalog at all** (no `Assets.xcassets` exists), and an old display name
   still appears in system prompts.
6. **First run dead-ends.** Onboarding creates an identity and lands on an empty list with no
   relay configured and nothing pointing at what to do next.
7. **No craft in the thread**: no date separators, grouping, avatars, context menus, search, swipe
   actions or image viewer.
8. **The accent does three jobs** (interactive tint, "direct" state, outgoing bubble) and amber
   competes with it in the same rows.

### 7.3 References (patterns, not pixels)

| Reference | Steal | Don't copy |
|---|---|---|
| Apple HIG — Materials **[src]** | "Don't use Liquid Glass in the content layer"; "Use Liquid Glass effects sparingly"; clear variant only over rich media, with a 35% dark dimming layer over bright content | Glass on bubbles, cards or backgrounds |
| Apple HIG — Tab bars **[src]** | "Use a tab bar to support navigation, not to provide actions"; never disable or hide tabs when empty; badges only for "critical information" | Overflow tabs; hidden tabs on empty states |
| Apple HIG — Typography, Color, Buttons, Onboarding, Sheets **[agent]** | semantic text styles (17 pt body) so Dynamic Type is free; a colour never means two things; ≥ 44×44 pt targets; brief, interactive onboarding with permission priming | Custom fonts without scaling; colour-only meaning |
| Signal support — delivery icons **[agent]** | a strict glyph ladder (sending / sent to service / delivered to device / read), each distinct; failed = red `!` plus retry | Treating "sent" as "delivered" |
| Signal — safety number, Automatic Key Verification **[agent]** | one visible verified state per contact; a compare number or scan as the fallback; plain wording ("Encryption verified") | Fake certainty; security shown only in red |
| SimpleX — making connections **[agent]** | "nobody can contact you unless you share a link" framing; an end-to-end-encrypted notice at the start of a thread | Protocol jargon in UI |
| Briar — manual **[agent]** | scanning as a two-person trust ritual; a visible pending state with a clear failure | Silent pending requests |
| Session — FAQ **[agent]** | a display name can be anything; calls limited to contacts | Off-by-default toggles as core UX |
| transitions.dev **[agent]** | transitions as a small, reusable set; one crafted interaction per surface | Motion everywhere |
| impeccable.style **[agent]** | its 63 rules as a QA checklist (no indigo/violet defaults, gradient text, glow shadows, walls of identical cards) | — |

Not viewed, and why: Mobbin's screen catalogue, Refero, 21st.dev and Dribbble were all walled
(see §0). Before visual work starts, the build should spend an hour with the real apps on a phone
(Signal, iMessage, WhatsApp) to calibrate spacing and craft by eye.

### 7.4 Directions

**A — "Ledger Calm" (recommended)**
Security shown like an honest ledger: flat, quiet surfaces; cryptography appears only as precise
monospaced artefacts.
- *Type:* SF Pro for everything; SF Mono reserved for fingerprints, relay addresses, timestamps and
  state labels — monospace *means* "this is machine truth".
- *Colour:* warm-tinted neutrals (keep); verdigris for interactive elements and outgoing bubbles
  only. Checks and route states are neutral grey; amber only for "unverified"; red only for failure.
- *Signature element (the one):* the **identity ribbon** — a contact's fingerprint as a grouped
  monospaced strip with a state edge (unverified / verified / changed), identical in My card, Add
  contact and Contact detail.
- *Motion:* one choreographed animation, the delivery glyph morph (clock → check → two checks);
  everything else near-instant; reduced motion respected.

**B — "Glass Post"**
iMessage-first delight: glass chrome over vivid content, a contact card that flips between QR,
fingerprint and verified state. Most "iOS 26", least privacy-visible, and the closest to the
glass-everywhere cliché.

**C — "Mesh Atlas"**
The route a message takes becomes the brand: an animated line (device → device, or device → relay
→ device). Uniquely Meshage, but it skews technical and dark-first, and it makes "via relay" the
hero when the goal is for people not to think about it.

Recommendation: **A**, borrowing C's route line as a small detail in a connection sheet (never a
second signature).

### 7.5 Build, inside the existing system

**Tokens first** (`Design/Palette.swift`, `Theme.swift`): add `success`/`warning`/`neutral`
semantic roles and a `Mono` text style; retire the "accent means direct" overload; every size
becomes a semantic text style or scaled metric.

**Shared components before new ones**: `DeliveryGlyph`, `IdentityRibbon`, `ConversationRow`,
`MessageBubble` (grouping, tails, avatars), `DateSeparator`, `ConnectionBanner`, `ControlButton`
(glass variant behind `#available(iOS 26, *)`).

| Screen | Changes |
|---|---|
| Chats | preview line (text / "Photo" / call summary / "typing…"), timestamp, unread dot or count; swipe to pin, mute, delete; search; no connection badges in rows |
| Thread | date separators and grouping; E2E notice once at the top, dismissible; unread divider; scroll-to-bottom; context menu (Copy, Delete); failed banner "Not sent. Tap to retry."; image viewer with zoom; draft per conversation |
| Connection | one slim banner at the top of Chats when the relay is unreachable ("Connecting…"); tap for a sheet with the route line: "Direct · device to device" / "Via relay · still end-to-end encrypted" |
| Onboarding | three steps: name → how Meshage connects (two plain cards; relay preconfigured, "Change relay" link) → notification priming, then the system prompt |
| Add contact | scanner first; after a scan, "Add {name}?" with the identity ribbon in its unverified state and one sentence on why it is safe |
| My card | identity ribbon, QR, Share link, "Your identity is stored only on this device" |
| Contact detail | identity ribbon, "Verify" (compare or scan) that flips the state, block, delete |
| Settings | identity card; Relay row with status and last-connected time; Notifications; Blocked; About. TURN and push-gateway fields removed |
| Calls | audio: large avatar disc, name, status, duration, controls (mute, speaker, video, end); video: remote full-bleed, draggable local picture-in-picture, clear glass controls over video with the 35% dimming layer |
| App | icon and accent colour in a new `Assets.xcassets`; tab badge = unread count |

**Copy** in the product's voice: "Sent", "Delivered", "Read", "Not sent. Tap to retry.",
"End-to-end encrypted. Only you and {name} can read this."

### 7.6 Review before calling it done

- Light and dark both checked; no hard-coded colours.
- Dynamic Type through the accessibility sizes; VoiceOver labels on every state glyph.
- Contrast on tinted surfaces; ≥ 44 pt targets; reduced motion respected.
- The `impeccable` rule list run by hand over each screen.
- Screenshots compared, before and after, on the same device, for every screen in §7.5.

---

## 8. Feature gaps against the category

Grounded in the references above and in conventions common to iMessage, WhatsApp, Signal and
Telegram (the convention items are **[GK]** where not covered by a cited source).

**In this overhaul:** conversation previews and timestamps; honest delivery states with retry;
notifications with content; a preconfigured relay; verified state and verify flow; end-to-end
notice; date separators; image viewer; copy/delete on messages; app icon; onboarding; connection
status that tells the truth.

**Next, after the overhaul:** replies, reactions, pin/mute/delete, search, per-conversation drafts,
voice messages, video attachments, notification badge count.

**Later (unchanged from v4):** groups (M4), key backup, multi-device.

---

## 9. Delivery plan

Estimates are focus days for one engineer and are rough. The order is deliberate: P0 and P1 fix
the reported pain and every later phase builds on that connection layer. P4 (design) can start in
parallel once P1 has fixed the state model the UI shows (delivery and connection states).

Before starting: commit the uncommitted M6 work so the overhaul has a clean base.

### P0 — Stop-ship (½–1 day)

| Task | Fixes |
|---|---|
| Fix the two push-gateway compile errors; `swift test` green; `docker compose build` succeeds | R12 |
| `maxFrameSize` on `/ws` | R11 |
| Set `ws.pingInterval` and add the 10 s auth deadline | R3 (partial) |
| Record the proxy/shared-bucket finding in `deploy/README.md` as a known limit until P1 | R1 |

Exit: all three packages build and test; relay test asserts an unresponsive socket is closed.

### P1 — Delivery reliability (5–8 days)

Relay: real client IP behind trusted proxies; per-identity limits with `ref`/`retryAfterMs` on
errors (R1); store-first routing and `relayReceived` (R3); push coalescing; serial per-connection
processing; writes with completion and a buffer cap; registration counters without per-message
file writes.

App: `RelayFrame` codec in MeshCore and error mapping (R2); off-main connection manager with
heartbeat, validation, path monitor and indefinite jittered backoff (R6, R7); outbox with sealed
envelopes and a drain loop (R4, R5); ack-after-save with a serial per-conversation processor
(R8); sealed receipts over relay; app delegate and background flush (R9, in part); gap handling
(R10); remove the 8 s call-signal wait (C2).

Tests: relay — store-first delivery to a dead session, heartbeat eviction, XFF trust, per-identity
limits, idempotent retry. App (against an in-process hub double) — dead socket detected within one
interval, no ack before the row exists, outbox drains after reconnect, each error code maps to a
state.

Exit: with two phones, kill the relay container mid-conversation and restart it — no message is
lost and every bubble ends in a true state.

### P2 — One URL: push and calls (6–9 days)

`relayWelcome` with heartbeat, time and features; `relayPushToken` relayed to the gateway (R9);
coturn on `use-auth-secret` and ICE config from `welcome` (C4); call signaling over the hot
socket (C1); sealed call header and immediate CallKit report (C3); trickle ICE (C5); notification
extension with sealed previews (D2); built-in default relay (D3); remove the TURN and push-gateway
settings.

Exit: a fresh install needs exactly one URL. Killed app → message notification with sender and
text (or "New message" if D2 is declined). Killed app → incoming call rings with the caller's
name within 3 s on Wi-Fi. A call between two phones on different carriers connects.

### P3 — Relay at scale (7–10 days)

SQLite storage and migration of existing files (§5.4); paginated fetch and batched ack; sharded
hub; blob streaming and quotas; metrics and health endpoints; the Swift load generator and the
five scenarios; `PresenceBus` interface; docs (protocol-spec, self-host guide, threat model).

Exit: S1–S5 pass at their targets on a 2-vCPU VPS, with zero loss asserted by the generator.

### P4 — Design overhaul (7–10 days, parallel with P3)

Tokens and components (§7.5), then screens in this order: Chats → Thread → Onboarding → Contacts
and card → Settings → Calls → icon. Review per §7.6 after each screen.

Exit: every screen passes §7.6, in light and dark, at the largest accessibility text size.

### P5 — Harden and verify (4–5 days)

Two-device matrix: LAN direct, relay only, background and suspend, killed-app push and call,
relay restart, network switch mid-call, TURN-only path. App Store pass per PLAN.md §14. Update
README, PLAN.md and the docs to v5. TestFlight.

Total: roughly 6–8 weeks.

---

## 10. Decisions needed

| # | Decision | Options | Recommendation |
|---|---|---|---|
| D1 | Design direction | A Ledger Calm · B Glass Post · C Mesh Atlas | **A** — most native, and the identity ribbon gives Meshage the signature it lacks without any AI-default clichés |
| D2 | Notification content | sealed previews via a notification extension · keep "New message" | **sealed previews**, with a "show previews" setting. Apple documents silent pushes as throttled to "two or three per hour" **[agent]**, so a wake-then-fetch design is not viable on its own |
| D3 | Default relay | ship a built-in relay URL · keep manual entry | **built-in** — PLAN.md §7 already calls for a default relay, and without it a new user is stuck. I need the production URL |
| D4 | Scale target | one node first · design for several now | **one node first**, `PresenceBus` interface ready. Tell me roughly how many people you expect and I will size accordingly |
| D5 | Relay WebSocket client | stay on `URLSessionWebSocketTask` with an app-level heartbeat · move to `NWConnection` now | **stay for now** (Signal iOS does the same **[agent]**); Apple's TN3151 prefers Network.framework for new WebSocket code **[agent]**, so revisit in P3 if path changes prove slow to detect |

---

## 11. Risks

| Risk | Mitigation |
|---|---|
| The uncommitted M6 work is large (34 files) and in flux | Commit it first; P0 fixes two lines of it |
| Store-first adds a disk write per message | Group commit; decided by S2, not by assumption |
| Older relays and apps in the wild | Control frames are additive and tolerated by old clients (§4.3); new app falls back when `welcome` is absent |
| Notification extension cannot decrypt on a locked phone | Fallback text; agreement key is already `AfterFirstUnlock` |
| Apple rejects late CallKit reporting | C3 is fixed in P2 and verified in the killed-app call test |
| Funnel deployments cannot use TURN | Documented; calls fall back to direct and overlay paths |
| Design work proceeds without visual references | An hour with the real apps on a phone before P4 starts |
| Load targets turn out wrong for the hardware | Targets are re-baselined from S1–S3; the interface for several nodes is already in place |

---

## 12. Sources

Fetched and read directly:

- Apple — Responding to VoIP Notifications from PushKit: https://developer.apple.com/documentation/pushkit/responding-to-voip-notifications-from-pushkit
- Apple HIG — Materials: https://developer.apple.com/design/human-interface-guidelines/materials.md
- Apple HIG — Tab bars: https://developer.apple.com/design/human-interface-guidelines/tab-bars.md
- GRDB — Sharing a Database: https://swiftpackageindex.com/groue/GRDB.swift/documentation/grdb/databasesharing
- GRDB README (Linux support note), local checkout
- IETF draft-uberti-behave-turn-rest-00: https://datatracker.ietf.org/doc/html/draft-uberti-behave-turn-rest-00
- coturn example `turnserver.conf`: https://raw.githubusercontent.com/coturn/coturn/master/examples/etc/turnserver.conf
- Local dependency sources: WebSocketKit `WebSocket.swift`, Vapor `RoutesBuilder+WebSocket.swift` and `HTTPServer.swift`, APNSwift `APNSPushType.swift`; iOS SDK `Network.swiftinterface`

Fetched by research agents (not re-fetched):

- Idle timeouts and heartbeats — AWS ALB and NAT gateway docs, nginx `ngx_http_proxy_module`, Cloudflare WebSockets, Discord gateway, Telegram MTProto service messages, Signal Android `SignalWebSocketHealthMonitor.kt`
- Store-and-forward precedents — SimpleX server docs, Signal-Server `ClearExpiredFoundationDbMessagesCommand.java`, Matrix client-server spec, Sygnal
- Server side — swift-nio README, sqlite.org/wal, Synapse Postgres docs, simplexmq CHANGELOG
- TURN — coturn wiki `turnserver.md`, Twilio STUN/TURN, Cloudflare Realtime TURN, LiveKit TURN, eturnal, pion/turn
- iOS — background execution and `beginBackgroundTask`, `URLSessionWebSocketTask`, TN3151, `NWProtocolWebSocket.Options`, `NWConnection`, `NWPathMonitor`, pushing background updates, sending notification requests to APNs, `UNNotificationServiceExtension`, `CXProviderConfiguration`, `CXProviderDelegate`, HIG (Typography, Color, Buttons, Onboarding, Sheets, Notifications)
- Precedents — Signal-iOS `SSKWebSocket.swift`, Session iOS notification extension, SimpleX notifications guide, Matrix Rust SDK send queue, AWS "Exponential Backoff and Jitter"
- Design — Signal support articles, SimpleX user guide, Briar manual, Session FAQ, transitions.dev, Mobbin blog, impeccable.style

Not viewable: Mobbin's catalogue, Refero, 21st.dev, Dribbble.
