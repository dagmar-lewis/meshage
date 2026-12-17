# meshage

End-to-end encrypted P2P messaging for iOS, network-agnostic by design: direct
device-to-device over Tailscale, NetBird, plain WireGuard, or the same Wi-Fi —
with a self-hostable relay layer (Docker) for offline delivery, groups, and
unreachable peers.

> **meshage** is a working title — rename freely before anything user-facing exists.

- **Full plan:** [PLAN.md](PLAN.md) (v4 — architecture, transport options, milestones, App Store compliance)
- **Status:** M1–M3 codebase implemented (app + relay + push gateway + deploy + docs); M6 (1:1 voice/video calls) implemented, pending two-device verification; M0 device spike and M4/M5 hardening remain
- **Layout & build:** see below; **self-hosting:** [docs/self-host-guide.md](docs/self-host-guide.md)

## Repo layout

| Path | What | Build |
|---|---|---|
| `app/` | SwiftUI iOS app (Secure Enclave identity, contact cards, endpoint dialer, GRDB, Bonjour LAN mode, relay client, CallKit voice/video calls over WebRTC) | `cd app && xcodegen generate && xcodebuild -project Meshage.xcodeproj -scheme Meshage build` |
| `MeshCore/` | SPM package: envelope codec, P-256+HPKE crypto, pairwise sessions (hash ratchet), contact cards, endpoint dialer — shared by everything | `cd MeshCore && swift test` |
| `relay/` | Vapor relay — the ONE Docker image (default + self-host): inboxes, blob store, signed registration, quotas, TTL | `cd relay && swift test`; image: `docker build -f relay/Dockerfile .` from repo root |
| `push-gateway/` | Vapor APNs gateway (Docker, next to default relay): content-free pushes, token registry | `cd push-gateway && swift test`; image: `docker build -f push-gateway/Dockerfile .` from repo root |
| `deploy/` | docker-compose (relay + push gateway + Caddy + coturn STUN/TURN), Caddyfile, Tailscale Funnel script, env template | `docker compose -f deploy/docker-compose.yml up -d --build` (from repo root) |
| `docs/` | Protocol spec, threat model, self-host guide, network-modes guide | — |

## Protocol in one paragraph

Identity = P-256 keypair in the Secure Enclave; the signing key pairs into a
self-signed TLS cert whose SPKI hash is the identity fingerprint peers pin
(hostname-independent). Messages are HPKE/ratchet-encrypted JSON envelopes
(`MeshCore`), signed by the sender key, ordered per conversation by per-sender
sequence numbers. Relays see only recipient fingerprint, message ID, size,
timestamps. Details: [docs/protocol-spec.md](docs/protocol-spec.md).

## Milestones

M0 transport spike → M1 1:1 E2E chat → M2 relay → M3 push → M4 groups → M5 harden & ship.
Details and exit criteria in [PLAN.md](PLAN.md) §10. Current state: M1–M3 scope is
implemented and unit-tested end to end (`swift test` in each package); the M0
*Tailscale device spike* still needs two real devices (PLAN §10), and M4/M5
(groups, attachment polish, App Store pass) are not started.
