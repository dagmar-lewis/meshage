# Load testing the relay

`loadgen` is the protocol-accurate load generator for the relay
(PLAN-v5 §5.7 "Capacity: targets, then proof"). It is an executable target in
the `relay` package, so it reuses **MeshCore directly**: every virtual client
owns a real `SoftwareIdentityKeystore` and speaks the real hub protocol over a
real WebSocket (websocket-kit) — a generic HTTP/WS load tool cannot produce
this protocol's signatures, which is exactly why k6 alone is not enough here.

```bash
cd relay
swift run loadgen --scenario S2 --url ws://127.0.0.1:8080/ws --admin-token <token>
```

The image does NOT ship the generator: the Dockerfile builds `--product Relay`
only.

## Scenarios (PLAN-v5 §5.7)

| Scenario | What it does | Pass criteria (defaults) |
|---|---|---|
| `S1` idle | N authenticated connections, no traffic; then everyone disconnects | all N connect; connect p95 < 5 s; `/admin/stats` sessions back to 0 within 90 s |
| `S2` chat | each client sends to its ring neighbour at `--rate` and waits for `relayReceived` | zero non-rate errors; zero loss; `relayReceived` p95 < 100 ms |
| `S3` reconnect storm | all clients connect, buffer mail without acking, drop at once, reconnect within a window, then drain (fetch paging + batched acks) | all reconnect within 10 s; inboxes drained within 30 s; no `rate` errors; no non-rate errors |
| `S4` backlog | queue `--backlog` envelopes per OFFLINE recipient, then connect all recipients and drain via cursor paging + acks | zero loss (every queued id delivered, duplicates counted separately); drained within 60 s |
| `S5` blobs | concurrent signed `PUT /blob/:id` + `GET` | no 5xx; every PUT accepted (201); every GET returns the full body |

Scenario defaults are the plan's TARGET loads (e.g. S1 = 10,000 connections,
S2 = 1,000 senders × 10 msg/min, S4 = 500 queued × 1,000 recipients). Override
everything with flags; the exit code is 0 only when the pass criteria hold.
`--json` prints the machine-readable summary (same table plus latency series,
counters and checks).

## Measured signals

- `connect` — challenge → signed hello → `relayWelcome` (S1 reports p50/p95/p99).
- `relayReceived` — send → durable confirmation (the §4.1 "sent" bubble), S2's headline metric.
- `endToEnd` — send → delivered to the receiving client (both live in one process; the generator correlates envelope ids).
- Drain time — S3/S4, from reconnect/first-connect until every client reports `relayFetched{remaining:0}` with nothing awaiting an ack (which also proves the relay deleted the acked rows).
- Every `relayError` is counted by code, with rate rejections reported separately from everything else.
- With `--admin-token`, `/admin/stats` is printed before and after the run (S1 uses it to measure session eviction).

## Protocol fidelity

- Handshake: receives the relay's signed challenge (`Envelope(type: .hello)`),
  verifies the relay signature when present, solves proof of work when the
  challenge carries `pow` (`ProofOfWork.solve`), answers with
  `RelayHandshake.hello(...)` + `sign` as one TEXT frame, waits for `relayWelcome`.
- Sending: signed `.msg` envelopes with a real recipient bundle
  (`to`), random body bytes (`--msg-bytes`, default 256 B), measured until
  `relayReceived(id:)`.
- Receiving: pages the inbox with `relayFetch{limit, cursor}` on connect
  (cursor from `relayFetched`), dedupes by envelope id, and acks in batches
  (`relayAck`) after `--persist-delay` (default 0).
- S5 registers uploaders with the signed `POST /register` (signature over
  `"register"`) and signs each blob upload with `X-Chat-Sender` /
  `X-Chat-Sig` over `PUT:<id>`.

## Flags

```
--url ws://127.0.0.1:8080/ws   --clients N            --duration SECONDS
--rate MSG_PER_CLIENT_PER_MIN  --msg-bytes N          --blob-bytes N
--concurrency N                --timeout SECONDS      --admin-token TOKEN
--ignore-limits                --json
--fetch-limit N                --persist-delay SECONDS
--max-frame-size N             --xff auto|on|off
--recipients N                 --backlog N            --uploads-per-client N
--connect-p95-ms N             --received-p95-ms N    --drain-budget SECONDS
--reconnect-window SECONDS     --drain-timeout SECONDS --blob-p95-ms N
```

Invalid numeric values fall back to the defaults (same policy as
`RelayConfig.fromEnvironment`).

## Rate limits and one host (read this before a "real" run)

The relay enforces per-identity buckets (burst 60, refill 20/s) and a per-IP
backstop (`RELAY_WS_MESSAGE_BURST_PER_MINUTE`, default 6,000 tokens/min) on
all WebSocket frames. From one machine every client shares one source IP, so
the backstop — not the identity limits — can bind aggregate throughput for
large runs unless the clients look like distinct sources.

By default (`--xff auto`, when clients > 1) the generator sends a distinct
`X-Forwarded-For` per client. The relay honours XFF from trusted-proxy peers
(loopback/private ranges, `isTrustedProxy`), which is exactly the production
shape — many people behind Caddy/Funnel — and gives each virtual client its
own per-IP bucket. Use `--xff off` to test the single-source-IP behaviour on
purpose; expect `rate` errors at more than ~60 msg/min aggregate.

`--ignore-limits` removes the generator's own pacing (S4 paces each sender
past the 60-token burst). The relay still enforces its own buckets; S2/S3
report rate rejections separately, and S4 excludes relay-rejected sends from
the loss count (they were never queued).

## Running a plan-scale test

```bash
# 1. A big VPS or several, relay with its production env:
RELAY_HOST=0.0.0.0 RELAY_PORT=8080 RELAY_ADMIN_TOKEN=... relay serve

# 2. Generator (needs file descriptors for N sockets: ulimit -n 10240):
swift run loadgen --scenario S1 --url ws://RELAY-HOST:8080/ws --clients 10000 --admin-token ...
swift run loadgen --scenario S2 --url ws://RELAY-HOST:8080/ws --clients 1000 --rate 10 --duration 60 --admin-token ...
swift run loadgen --scenario S3 --url ws://RELAY-HOST:8080/ws --clients 5000 --admin-token ...
swift run loadgen --scenario S4 --url ws://RELAY-HOST:8080/ws --recipients 1000 --backlog 500 --admin-token ...
swift run loadgen --scenario S5 --url ws://RELAY-HOST:8080/ws --clients 50 --blob-bytes 10485760 --admin-token ...
```

Notes for plan-scale runs:

- The generator is single-process; plan-scale S4 (500 × 1,000 envelopes) at
  the relay's default per-IP pacing takes ~10 min to queue from one host.
  Spread the generator, or accept that the queue phase is the long pole.
- S1/S3 at 5,000–10,000 sockets need `ulimit -n` raised on the generator host.
- S5 stores ~1 GiB of blobs (50 × 2 × 10 MiB) until TTL; point
  `RELAY_DATA_DIR` at a volume with headroom (`RELAY_MIN_FREE_BYTES` refuses
  writes below 1 GiB free).
- RSS criteria (PLAN §5.7: S1 < 2 GB, S5 < 1 GB) are measured on the relay
  host, not by the generator — sample the relay process (e.g. `ps -o rss`)
  during the run.
- `--blob-bytes`/`--backlog` interact with `RELAY_MAX_MESSAGE_BYTES` (frame
  cap, default 1 MiB) and `RELAY_MAX_INBOX` (default 500): S4 with
  `--backlog 500` fills the inbox exactly; use `drop-oldest` or a smaller
  backlog if you want headroom.

Known relay limits the generator exposes (as of this writing):

- Blob uploads larger than 16 KiB are rejected with HTTP 413: the Vapor
  server's default `maxBodySize` is never raised, and it caps the request body
  before the streaming `PUT /blob/:id` handler can apply
  `RELAY_MAX_MESSAGE_BYTES`/`RELAY_MAX_BLOB_BYTES`. A registered identity PUT
  of 20,000 bytes gets 413; 8,000 bytes gets 201. Until fixed, keep
  `--blob-bytes` under 16,384.

## Local smoke

```bash
RELAY_HOST=127.0.0.1 RELAY_PORT=8099 RELAY_DATA_DIR=$(mktemp -d) \
  RELAY_ADMIN_TOKEN=smoke RELAY_LOG_LEVEL=warning .build/debug/Relay serve &
curl -s http://127.0.0.1:8099/health
swift run loadgen --scenario S1 --url ws://127.0.0.1:8099/ws --clients 50 --duration 10 --admin-token smoke
```
