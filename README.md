# meshage

End-to-end encrypted P2P messaging for iOS, network-agnostic by design: direct
device-to-device over Tailscale, NetBird, plain WireGuard, or the same Wi-Fi —
with a self-hostable relay layer (Docker) for offline delivery and unreachable
peers.

> **meshage** is a working title — rename freely before anything user-facing exists.

- **Plan:** [PLAN.md](PLAN.md) (architecture, transport options, milestones,
  App Store compliance) and [PLAN-v5.md](PLAN-v5.md) (delivery contract, relay
  hardening, push previews).
- **Docs:** [protocol spec](docs/protocol-spec.md) · [threat model](docs/threat-model.md) ·
  [self-host guide](docs/self-host-guide.md) · [network modes](docs/network-modes.md) ·
  [always-on node](docs/always-on-node.md) · [linked devices](docs/linked-devices.md) ·
  [privacy policy](docs/privacy.md) · [App Store compliance](docs/app-store-compliance.md) ·
  [load testing](docs/load-testing.md)

## What is implemented

- **Client (`app/`)**: 1:1 E2E text and attachments; replies, reactions, edit,
  delete, disappearing-message timers; **fan-out groups** (up to 20 members —
  one sealed copy per member over existing pairwise ratchets, membership sync
  via `group-info`, group text/attachments/reactions/edits/deletes/renames,
  group info sheet with rename + leave); message requests for unknown senders;
  contact verification via safety numbers; delivery/read receipts; sealed push
  previews via the Notification Service Extension; direct-path attachments and
  relay blobs with random per-attachment keys; cross-relay routing plus
  **relay failover lists** (primary + backup relays on cards, own backups
  connected and pulled); **linked devices** (delegated companion devices with
  primary-signed `DeviceDelegation`s, QR pairing with approval, per-device
  fan-out + self-sync copies, receipt propagation across devices, group
  fan-out to members' devices, revocation/unlink, bounded history backfill
  for newly linked devices); relay identity pinning and
  proof of work; **local
  full-text message search**; **App Lock** (Face ID / passcode gate) and an
  app-switcher privacy cover; in-app **relay health check** and **relay invite
  QR**; signed abuse reports to the relay operator; CallKit/WebRTC 1:1 calls
  with a dedicated Calls tab (day-grouped local history, tap-to-call-back,
  message/delete actions, contact picker for starting calls); four local-only
  themes (Ledger, Porcelain, Clay, Nocturne) with automatic light/dark
  palettes and theme-aware chat backgrounds (procedural pattern, solid, or
  on-device photo with blur/dim) in Settings → Appearance; contact profiles
  (tap the name in a chat or a contact in Contacts) with bio, quick actions,
  safety controls, and shared media/files/voice galleries showing sent and
  received items; per-chat settings available from the profile (mute
  durations, pin, disappearing messages, theme/wallpaper, rename, clear local
  history).
- **Relay (`relay/` + `RelayCore/`)**: SQLite storage, cursor-paginated fetch,
  recipient blocklist, operator bans (temporary and shadow), byte/per-sender
  quotas, allowlist + unknown-sender request gate, `relayStatus` delivery
  states, `relayBatch`, push preferences, signed abuse reports, content-bound
  blob uploads (authenticated downloads, resumable uploads, per-blob TTL,
  one-shot, recipient ack), hosted signed contact cards, relay identity
  rotation with signed handoff, drain/runtime settings, per-identity quota
  overrides, scoped admin tokens + audit log, signed HTTP fallback API
  (`/api/send|inbox|ack|status`), online backup/restore CLI, Prometheus
  metrics + Grafana dashboard/alerts, signed challenges + optional PoW,
  adaptive load shedding, and load-testing tooling (`loadgen`; see
  [docs/load-testing.md](docs/load-testing.md)).

## Repo layout

| Path | What | Build |
|---|---|---|
| `app/` | SwiftUI iOS app (Secure Enclave identity, contact cards, endpoint dialer, GRDB, Bonjour LAN mode, relay client, notifications + NSE, calls) | `cd app && xcodegen generate && xcodebuild -project Meshage.xcodeproj -scheme Meshage build` |
| `MeshCore/` | SPM package: envelope codec, P-256+HPKE crypto, pairwise hash-ratchet sessions (with optional header-bound bodies), push preview + relay handshake/frame codecs, proof of work, contact cards, dialer | `cd MeshCore && swift test` |
| `RelayCore/` | SPM package: shared relay core — SQLite stores (inbox, blobs, registrations, blocklist), WebSocket hub, config, relay identity, metrics | `cd RelayCore && swift test` |
| `relay/` | Vapor relay — the ONE Docker image (default + self-host): inboxes, blob store, signed registration, quotas, TTL, admin; also the `loadgen` executable | `cd relay && swift test`; image: `docker build -f relay/Dockerfile .` from repo root |
| `push-gateway/` | Vapor APNs gateway (Docker, next to default relay): token registry, alert/VoIP pushes, opaque sealed preview forwarding | `cd push-gateway && swift test`; image: `docker build -f push-gateway/Dockerfile .` from repo root |
| `deploy/` | docker-compose (relay + push gateway + Caddy + coturn STUN/TURN), Caddyfile, Tailscale Funnel script, env template, always-on-node compose file | `docker compose -f deploy/docker-compose.yml up -d --build` (from repo root); personal node: `docker compose -f deploy/always-on-node.compose.yml up -d --build` |
| `docs/` | Protocol spec, threat model, self-host guide, network-modes guide, load-testing guide | — |

## Protocol in one paragraph

Identity = P-256 keypair in the Secure Enclave; the signing key pairs into a
self-signed TLS cert whose SPKI hash is the identity fingerprint peers pin
(hostname-independent). Messages are signed JSON envelopes (`MeshCore`) sealed
in pairwise hash-ratchet sessions (optionally header-bound), ordered per
conversation by per-sender sequence numbers. Relays see only routing metadata
and opaque ciphertext; they sign their handshake challenge for client pinning
and can demand proof of work. Attachments are encrypted with random
per-attachment keys; push previews are sealed to the recipient and opened by
the Notification Service Extension. Details:
[docs/protocol-spec.md](docs/protocol-spec.md).
