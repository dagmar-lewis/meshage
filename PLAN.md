# Meshage over Tailscale — Plan (v4)

Public iOS app (native Swift). Messages are end-to-end encrypted. Direct device-to-device
delivery when two devices are **reachable through any network layer** — Tailscale, NetBird,
plain WireGuard configs, or just the same Wi-Fi — with a relay layer for everything else
(offline delivery, group chat, unreachable peers). **Network-agnostic: bring your own mesh.**
All server components are Docker containers (one relay image, self-hostable by anyone).

Core insight the design rides on: the tunnel was never the security boundary. Identity is the
pinned TLS cert key and messages are E2E — so *whatever* makes a peer IP reachable is fine.
The app doesn't need to know it's talking "over Tailscale"; it dials endpoint candidates and
verifies the identity key.

## Status legend
- **SETTLED** — decided, build against it
- **VERIFY** — cheap test scheduled before it can bite
- **OPEN** — decision needed, non-blocking until noted

---

## 1. Architecture

```
┌────────────────────────────────────┐
│ Push Gateway (Swift/Vapor, Docker) │──▶ APNs ──▶ iOS device
│ runs next to default relay         │
└──────────────▲─────────────────────┘
               │ content-free "new message" ping (no plaintext)

   Alice's device                       Bob's device
┌──────────────────┐                ┌──────────────────┐
│ Alice iPhone     │◀──direct P2P──▶│ Bob iPhone        │  ← ONE listener, many ways
│ listener :47474  │  (any layer)   │ listener :47474   │    to be reachable:
└───────┬──────────┘                └───────┬──────────┘  Tailscale / NetBird /
        │                                   │             plain WireGuard / same
        │  endpoint candidates, raced       │             LAN (Bonjour) / public IP
        ▼───────────────────────────────────▼
┌─────────────────────────────────────────────┐
│ Relay layer (sees ciphertext + routing only)│
│ ONE Docker image (Swift/Vapor on Linux)     │
│ • Default instance: developer-operated VPS  │
│ • Self-hosted: anyone's server / home box   │
└─────────────────────────────────────────────┘
```

Two node roles, one wire protocol, one codebase for servers:

| Role | Runs on | Reachability | TLS verification |
|---|---|---|---|
| Peer device (chat listener) | iOS app's embedded listener, default TCP `47474` | **Any** of: mesh VPN IP (Tailscale/NetBird), WireGuard config IP, same LAN, public IP | Self-signed cert whose key IS the identity key → pin SPKI hash from contact card |
| Relay (default or self-hosted — same image) | Docker on VPS / home box | Public HTTPS: DNS + Caddy (VPS, recommended) / Tailscale Funnel (home boxes, no port forwarding) / port-forward + Caddy | Public CA (Let's Encrypt) + relay identity key signed into protocol handshake |

## 2. Trust model & identity — SETTLED

- **No accounts.** Identity = P-256 keypair in the **Secure Enclave**; the same key pairs into a
  self-signed TLS cert, so TLS possession proves identity. Display alias is cosmetic.
- **Relays are untrusted by design** (anyone can run one) → **E2E encryption is mandatory**.
  Relays see only: recipient key fingerprint, message ID, size, timestamps.
- **Identity bootstrap is transport-independent.** The QR/contact-card exchange proves who you're
  talking to and carries the E2E keys — this happens the same way whether the peers will ever be
  connected via Tailscale, NetBird, plain WireGuard, or only the same coffee-shop Wi-Fi.
  Endpoints in the card are *connection hints*, not identity.
- **Contact card v2** (QR / short link):
  - identity pubkey + fingerprint
  - display alias
  - relay URL
  - **endpoints[]**: list of `{kind, host, port}` — see §3
  - optional: Tailscale share-invite link for the chat node (only if using Tailscale)
- Single-device MVP. Secure Enclave keys are non-exportable → multi-device/migration is a later
  protocol extension, not v1.

## 3. Transport options — SETTLED (network-agnostic)

| Kind | What it is | Setup flow (guided in-app) | Notes |
|---|---|---|---|
| `tailnet` | Tailscale 100.x IP / ts.net name | Install Tailscale, pairwise **node share** (two-way invite links from contact cards) — the best invite UX | Free Personal plan (6 users, unlimited devices); sharing on all plans, no invitee cap |
| `netbird` | NetBird-managed WireGuard IP / DNS name | Install NetBird, join the group's network via setup key / invite | Official **iOS client verified**; open-source, self-hostable management |
| `wireguard` | IP from a plain WireGuard config | One person exports a `.conf` (or QR), everyone imports into the official WireGuard app | Zero management plane; fine for families/small groups; no DNS — cards carry IPs |
| `lan` | Same Wi-Fi / Ethernet, **no VPN at all** | Nothing — zero config | Bonjour: app advertises `_chat._tcp` on :47474 with identity-fingerprint prefix in TXT; app browses, matches against known contacts, dials |
| `public` | Port-forwarded / VPS-hosted listener | Optional power-user setup | Also how a desktop "always-on node" could later serve as a personal server |

- **Dialer strategy:** try candidates in order (last-good first, then race the rest),
  remember what worked per contact, retry on failure. Relay is the permanent fallback.
- **Address churn:** mesh IPs can change (re-joins, new networks). Peers publish new endpoints
  via a signed `endpoints` envelope delivered through the relay inbox (§5) — cards stay fresh
  without re-scanning QRs.
- **iOS multi-VPN reality:** only one VPN profile is active at a time. Direct P2P requires both
  contacts reachable on a *common* layer (same mesh network/config, or same LAN). Two people on
  different mesh products connect via relays — E2E security unaffected. Documented in onboarding.
- **Local Network permission:** `lan` mode triggers the iOS prompt (routine, App Store-standard)
  — `NSLocalNetworkUsageDescription` + Bonjour service declaration in Info.plist. **VERIFY in M0**
  that tailnet 100.x connections do *not* trigger it (expected: no, CGNAT range via utun).
- **Plan limits:** now triply a non-issue — every transport has a free path, and Tailscale gates
  nothing core.

## 4. Networking — SETTLED

- One transport everywhere: **WebSocket over TLS** (`URLSessionWebSocketTask` with pinned-cert
  challenge handling). Direct and relayed traffic differ only in cert verification strategy.
- **ATS/pinning note (M1):** direct-to-IP TLS with pinned self-signed certs needs custom challenge
  handling; hostnames are optional everywhere (pinning is hostname-independent by design).
- Reachability states surfaced in UI per contact: `direct (tailnet/netbird/wireguard/lan)` /
  `relayed` / `relay unreachable`.
- Direct links additionally ride the tunnel's WireGuard encryption where a tunnel exists; on bare
  LAN there is no tunnel — the pinned-TLS + E2E layers are the security. Same code path either way.
- On same LAN, direct transfer = LAN speed for attachments (no relay hop).

## 5. Wire protocol — SETTLED (keep it portable)

- **Pure Swift end-to-end**: app, relay, push gateway all use `MeshCore`. Codec kept trivially
  portable (JSON + base64) so a future Kotlin/Android client is a ~100-line port.
- JSON UTF-8 envelopes, one per WebSocket message; binary fields base64.
- Attachments: chunked binary messages, ~256 KiB chunks, stored as blobs with TTL.

| Field | Type | Notes |
|---|---|---|
| `v` | int | protocol version |
| `type` | string | `hello` / `msg` / `ack` / `receipt` / `typing` / `fetch` / `chunk` / **`endpoints`** |
| `id` | string | UUID, used for dedupe |
| `conv` | string | conversation ID (or `null` for control envelopes) |
| `seq` | int | per-conversation per-sender sequence number → ordering + gap detection |
| `ts` | int | sender timestamp, ms |
| `sender` | b64 | identity pubkey |
| `body` | b64 | E2E ciphertext — opaque to relays |
| `sig` | b64 | signature over envelope by sender key |

## 6. Crypto — SETTLED (approach)

- Pairwise: X25519/P-256 session establishment; start with sealed boxes + hash ratchet,
  upgrade path to Double Ratchet.
- Groups: **sender keys** distributed over pairwise encrypted channels (Signal-style).
  MVP group cap ~20 members; MLS is a later upgrade, not a v1 dependency.
- All crypto in `MeshCore` (SwiftCrypto) — shared by app, relay, and push gateway.

## 7. Relays — SETTLED

Roles: per-user inbox (store-and-forward, pull-based), group fan-out, attachment blob store
(TTL), registration/quota enforcement, endpoint-update mailbox (`endpoints` envelopes).

- **One Docker image: Swift/Vapor on Linux.** Two deployments of the same thing:
  - **Default relay** — developer-operated VPS, so the app works on first launch
    (also an App Store requirement, §14).
  - **Self-hosted** — any owner's VPS/home box. `docker compose up`, pick exposure mode, paste
    relay URL in the app. Setup guide validated by a non-author is an M5 exit criterion.
- **Exposure modes (pluggable, documented in the guide):**
  - VPS: domain + Caddy + Let's Encrypt (recommended — simplest, standard certs).
  - Home box without port forwarding: **Tailscale Funnel** (free, full WebSocket support,
    valid TLS on `name.tailnet.ts.net`).
  - VPS with port-forward + Caddy — fine too; Caddy config ships in the repo.
- **Storage:** relay disk (Docker volume) for inboxes + attachment blobs, TTL cleanup job
  (default 7 days for blobs, inbox cap per user).
- **Abuse controls from day one:** signed registration by identity key, invite codes or PoW
  quota, rate limits.
- **VERIFY in M0:** shared-node addressing as seen by the invitee (owner-tailnet 100.x +
  MagicDNS name is what contact cards should carry — test between two real personal tailnets).

## 8. Push & offline — SETTLED (one accepted centralization)

- iOS reality: no APNs → no notifications when the app is killed → a **single small push
  gateway operated by you** is unavoidable (Matrix/Sygnal pattern).
- Implementation: **Swift/Vapor in Docker**, deployed next to the default relay. Receives
  `recipient fingerprint + which relay to poll` from relays, sends **content-free** APNs pushes
  ("New message") using token-based .p8 auth. App wakes, pulls from relay, decrypts in background.
  Vapor handles APNs' HTTP/2 natively — no feasibility question.
- Self-hosters without push: their users get delivery when the app opens; documented tradeoff
  (same as Matrix homeservers without Sygnal).

## 9. Storage (app) — SETTLED

- **GRDB** (SQLite), append-only message log:
  `messages(id, conv, sender_key, seq, ts, ciphertext, state, direction)` + `outbox` for retries,
  `contacts`, `conversations`, `sessions` (crypto state), `peers` (endpoint candidates +
  last-good per contact).
- History sync: gap detection on `seq` triggers range re-fetch from peer or relay.
- **MVP feature for App Store compliance:** block-user (§14 Guideline 1.2) — M1/M4 scope.

## 10. Milestones

| Phase | Scope | Exit criteria |
|---|---|---|
| **M0 — Spike (wk 1)** | Two devices exchange plaintext over a **Tailscale pairwise node share** between two personal tailnets; contact-card QR flow; pinned-TLS listener (`Network.framework`); **VERIFY** shared-node addressing + local-network-permission behavior | Direct 100.x message round-trip via node share; addressing semantics documented |
| **M1 — 1:1 E2E chat (wk 2–3)** | Secure Enclave identity, contact cards v2 (endpoint lists), **endpoint-candidate dialer** (last-good caching, race), GRDB persistence, SwiftUI UI, block-user; **`lan` mode: Bonjour advertise/browse + direct on same Wi-Fi** | Two devices chat E2E directly over Tailscale *and* over plain same-LAN with no VPN installed |
| **M2 — Relay (wk 3–5)** | The one Vapor relay image: inbox API, group fan-out, signed registration + quotas, TTL cleanup, `endpoints` envelope mailbox; docker-compose + Caddy config; Funnel mode docs; deploy default relay to your VPS | Offline delivery via default relay AND a friend's self-hosted relay both work |
| **M3 — Push (wk 5–6)** | Push gateway (Vapor, same VPS), APNs integration, background pull on push | Killed app → push → background fetch → message renders |
| **M4 — Groups (wk 6–8)** | Sender-key distribution, group fan-out via relays, opportunistic direct links, group UI (cap ~20) | 5-person group, mixed online/offline members |
| **M5 — Harden & ship** | Attachments (chunked, encrypted, LAN-fast direct transfer), abuse controls tuned, **network-compat checklist: real NetBird network + plain-WireGuard conf test between two devices**, App Store compliance pass (§14), self-host guide validated, TestFlight | Public TestFlight + non-author completes self-host setup; NetBird + plain-WG dialing confirmed |
| **M6 — Calls (1:1 voice + video)** | `.call` signaling envelopes (HPKE "call" context, no ratchet interaction, protocol-spec §16); WebRTC media with identity-bound DTLS fingerprints; CallKit + PushKit VoIP wake-ups (content-free, §14); coturn STUN/TURN in the compose stack; call log in the timeline | Two-device matrix: LAN + Tailscale audio/video calls; killed-app incoming call rings via VoIP push and answers over CallKit; DTLS-fingerprint mismatch aborts; self-host guide covers coturn ports |

Repo layout:

```
app/           SwiftUI iOS app
MeshCore/      SPM package: envelope codec, crypto, endpoint/dialer traits (shared everywhere)
relay/         Vapor relay — the ONE Docker image (default + self-host)
push-gateway/  Vapor APNs gateway (Docker, same VPS as default relay)
deploy/        docker-compose, Caddyfile, Funnel setup script
docs/          self-host guide, protocol spec, threat model, network-modes guide
```

## 11. Costs

| Item | Cost |
|---|---|
| Tailscale (everyone on Personal) | $0 |
| NetBird (cloud free tier or self-hosted) / plain WireGuard | $0 |
| VPS for default relay + push gateway | ~$5–10/mo |
| Domain(s) for default relay + gateway | ~$10/yr |
| Self-hosters' own server + optional domain | their cost (~$5/mo VPS or a home box) |
| APNs | free with Apple Developer Program ($99/yr, required anyway) |

## 12. Risks

1. **Shared-node addressing semantics** — unknown until M0 test (contact cards depend on it). Cheap test.
2. **Mesh-product fragmentation** — contacts on *different* mesh products can't reach each other
   directly (one active VPN profile on iOS; products don't interconnect). Mitigations already
   structural: relay fallback, `lan` mode, and each transport's free path. Onboarding must set
   expectations: same network → direct, otherwise → relayed.
3. **Default relay ops burden is on you** — one VPS, abuse controls from day one (signed
   registrations, quotas). Nothing in the protocol assumes more than one relay instance.
4. **Key loss = identity loss.** **OPEN:** no backup (Briar-style) vs. optional iCloud-encrypted
   key escrow. Decide by M1.
5. **Relay abuse** — public endpoints get scanned. Signed registrations + quotas from day one.
6. **VPN contention on iOS** — one active tunnel; app must degrade gracefully to relay + surface state.
7. **Endpoint churn** — mesh IPs change on re-join. Handled: last-good caching + signed
   `endpoints` updates via relay inbox (§5).
8. **App Store compliance** — **low risk**, checklist exists (§14) and the category is well
   precedented; v4 strengthens it further (the app works with *no* VPN product at all —
   LAN + relay modes need nothing).

## 13. Open decisions (non-blocking)

| Decision | Lean | Decide by |
|---|---|---|
| Key backup strategy | none for v1, iCloud escrow later | M1 |
| Username/discovery registry vs QR-only | QR-only MVP | M2 |
| Report-abuse UX for E2E app | in-app block + relay-level report of spam registrations | M2 |
| NetBird/`wireguard` onboarding depth (full guided vs "paste endpoint" advanced screen) | guided for Tailscale + LAN; advanced screen for the rest | M2 |
| Group size cap for sender-key MVP | 20 | M4 |
| Attachment max size / TTL on relays | 25 MB / 7 days | M5 |

## 14. App Store compliance — VERIFIED LOW RISK

No Apple guideline prohibits P2P/mesh/decentralized messaging apps, and the category ships today:
**SimpleX Chat** (no accounts, self-hosted relay servers, E2E), **Session**, **Element/Matrix**
(self-hostable homeservers), **Bridgefy** (BLE mesh), and **Tailscale** itself are all on the
App Store. Requirements that DO apply, and how this plan meets them:

| Guideline | Requirement | How we comply |
|---|---|---|
| **4.2.3(i)** — "Your app should work on its own without requiring installation of another app to function" | Tailscale/NetBird/WireGuard apps must stay **optional** | Now satisfied *three times over*: relay path + `lan` mode work with zero other apps installed; mesh apps are opt-in upgrades |
| **1.2** — UGC apps need filtering/reporting/blocking + published contact info | Block users, report mechanism, contact info | Block-user is MVP scope (M1); report-abuse = relay-level spam-registration reporting; support contact in app + metadata. Content filtering is N/A for E2E-private messages (precedent: SimpleX/Session) |
| **1.2.1** — age restriction for UGC apps | Age rating set in App Store Connect | Standard rating questionnaire at submission |
| Export compliance | Declare encryption | Standard algorithms only (CryptoKit/SwiftCrypto: P-256, X25519, AES-GCM, SHA-2) → mass-market/exempt classification; `ITSAppUsesNonExemptEncryption` set accordingly; semiannual BIS self-classification report if Cat. 5 Part 2 mass market (routine — Signal/SimpleX do it) |
| Local Network privacy (iOS 14+) | Purpose string for Bonjour/local network use | `NSLocalNetworkUsageDescription` scoped to "find nearby contacts for direct offline chat" (`lan` mode) |

Also in our favor: no payments, no accounts (no 3.1/SSO issues), privacy nutrition label can honestly say "no data collected" — reviewed as plausible because relays see only ciphertext. **Update (M6):** calls ship, so the "no VoIP" exemption is gone — 1.1.6/CallKit obligations are now handled explicitly: calls report to CallKit and wake via PushKit VoIP pushes (content-free), per protocol-spec §16.
