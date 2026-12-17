# meshage threat model

Honest and concrete. The design's core claim (PLAN §1/§2): **the tunnel was
never the security boundary — identity is.** Identity is a P-256 keypair in the
Secure Enclave; messages are end-to-end encrypted; relays are untrusted by
design because anyone can run one. This document states what each party can
and cannot see, which attacks the design stops, and which it does not.
Protocol details: [protocol-spec.md](protocol-spec.md). Deployment modes:
[self-host-guide.md](self-host-guide.md).

## Parties and what they see

| Party | Sees | Cannot see |
|---|---|---|
| **Relay operator** (default or self-hosted — same code, same image) | recipient fingerprint (from `to`), sender fingerprint (from `sender`), message ID, body size, timestamps, source IP; inbox contents as opaque ciphertext | plaintext of any envelope body (HPKE-sealed to the recipient's agreement key); signatures make injection detectable; blob store holds ciphertext only |
| **Mesh operator** (Tailscale/NetBird coordination, or whoever sees your tunnel) | your endpoints (IPs/100.x names), connection timing, the fact that peers contact each other | message plaintext; direct links carry pinned-TLS + E2E regardless of what the tunnel can observe |
| **LAN attacker** (ARP spoofing, rogue AP, traffic sniffing) | connection metadata to peer IP:47474 | nothing readable — TLS fails closed because the presented SPKI must hash to the fingerprint pinned from the contact card |
| **Push gateway operator** | recipient fingerprint + "which relay to poll", device token | any content, sender identity, or timing detail beyond the ping moment |
| **Apple (APNs)** | device token, notification delivery metadata | the ping is content-free ("New message", and sound-only for VoIP call wake-ups), per PLAN §8 |
| **TURN operator** (coturn in the compose stack) | that two fingerprints are exchanging SRTP media, packet sizes/timing, allocation credentials | media plaintext — TURN relays SRTP ciphertext only; DTLS keys are authenticated against the pinned identity through the signed signaling envelope ([protocol-spec §16](protocol-spec.md#16-call-signaling-m6)) |

Note on "pairing": a relay necessarily learns which *fingerprint pairs*
exchange envelopes — that is its routing function. It cannot map fingerprints
to humans: real names/aliases exist only inside contact cards exchanged
peer-to-peer, and relay registrations are bare keys. Pairing inference beyond
fingerprints (e.g. linking one person's two contacts) is a traffic-analysis
problem, listed below under what is **not** protected.

## Identity bootstrap: why transport-independence matters

Trust is established by scanning a contact card (QR / link, PLAN §2), not by
any server: the card carries the identity pubkey + fingerprint, and that
fingerprint becomes (a) the TLS SPKI pin for every future direct connection
and (b) the key used to verify every envelope signature. Because trust
originates in the card exchange, it does not matter which network the peers
share — Tailscale, NetBird, plain WireGuard, LAN, or none (relay-only). The
endpoints in a card are connection *hints*; compromising one delivery channel
of the card compromises nothing beyond that copy being visible.

## Pinned self-signed TLS vs. WebPKI

Direct connections use a self-signed certificate whose key **is** the identity
signing key, verified by SPKI-hash pinning from the contact card
([protocol-spec.md §8](protocol-spec.md)). WebPKI would prove "this hostname
is in a CA's ledger"; pinning proves "this is the exact key I scanned from my
contact's QR." The second is the property a messenger needs; the first would
actually be weaker here (it would make identity subordinate to a CA and
hostname ownership, and would block dialing raw IPs, 100.x addresses, and
MagicDNS names). Hostname-independent pinning is deliberate (PLAN §4).

Relay connections use standard Let's Encrypt TLS plus the protocol-level
identity check (signed `hello`); the relay is untrusted infrastructure, not an
authenticated peer — [protocol-spec.md §7](protocol-spec.md).

## Attack scenarios

| Scenario | Effect without mitigation | Mitigation in v1 |
|---|---|---|
| **Malicious relay drops envelopes** | silent message loss while "online" | per-sender `seq` gap detection triggers history re-fetch (PLAN §9); outbox retries; users can point the app at a different relay |
| **Malicious relay duplicates / replays** | duplicate messages, possibly out of order | envelope `id` dedupe + `seq` watermark classifies replays as `duplicate` (protocol-spec §9); signatures bind content, so a replay is recognizable and inert |
| **Relay injects or tampers with messages** | forged messages delivered to victims | every envelope carries `sig` over deterministic `signingBytes`; receivers verify against the contact's bundle — forgery fails signature verification. Body substitution is additionally blocked by HPKE ciphertext integrity |
| **Relay quota abuse / spam registration** | disk/bandwidth exhaustion of a public relay | signed registration by identity key, per-identity daily message limit (`RELAY_DAILY_MESSAGE_LIMIT`), inbox caps (`RELAY_MAX_INBOX`), TTL cleanup (`RELAY_TTL_DAYS`), rate limits (PLAN §7, abuse controls from day one) |
| **Endpoint spoofing** (attacker publishes fake reachability hints to divert future direct dials) | victim dials attacker instead of peer | `endpoints` envelopes are signed **and** sealed E2E (protocol-spec §11); receivers accept endpoint updates only from the verified contact identity |
| **MITM on LAN / hostile Wi-Fi** | traffic interception or connection hijack | SPKI pinning from the contact card — handshake fails on any key mismatch, hostname-independent |
| **Call signaling MITM / malicious relay injecting media path** | attacker substitutes DTLS fingerprints to wire themselves into a call's media | the `offer`/`answer` signal carries the sender's DTLS fingerprint inside the **signed** envelope; the receiver aborts unless every `a=fingerprint` in the received SDP matches that authenticated value (protocol-spec §16, M6 D3) — the media-path analogue of SPKI pinning |
| **Compromised blob store** | attacker reads/stores attachments | blobs are client-encrypted; the receiver verifies the assembled ciphertext SHA-256 against `attachment-meta.sha256` before decrypting |
| **Malicious mesh operator** | endpoint/timing visibility | tunnel is not the boundary: E2E + pinning hold on any layer ([network-modes.md](network-modes.md)) |
| **Push gateway abuse** | spam pings to devices | shared secrets on both endpoints (`RELAY_PUSH_SHARED_SECRET`, `GATEWAY_SHARED_SECRET`); pings are content-free so a compromised gateway reveals nothing but "someone messaged someone" |
| **Device theft / key loss** | permanent identity loss, unreadable old history | Secure Enclave keys are non-exportable — v1 has **no key backup**; this is an accepted risk and an open decision (Briar-style local backup vs. optional iCloud-encrypted escrow, decide by M1 — PLAN §13). Losing the device loses the identity; contacts must re-scan a new card |
| **QR shoulder-surfing / MITM'd card delivery** | attacker substitutes their identity at bootstrap | the fingerprint comparison screen (grouped hex, protocol-spec §12) is the out-of-band check for high-risk introspection; card exchange through a link still assumes a channel that does not rewrite the payload |

## What is NOT protected

State these plainly:

- **Metadata:** message timing, size, frequency, and fingerprint-level pairing
  are visible to relays and to any network observer. E2E encrypts content, not
  existence. Mitigation is operational (own relay, fewer shared relays), not
  cryptographic.
- **IP visibility:** your relay, the default relay operator, and the mesh
  coordination operator see your IP/endpoints. Funnel traffic additionally
  traverses Tailscale's relay infrastructure.
- **Device compromise:** Secure Enclave protects key *export*, not a
  compromised OS. Screen-level malware, jailbreaks, and classic access to
  unlocked-device storage are out of scope for any client-side design.
- **Forward secrecy:** v1 seals each message to the recipient's static
  agreement key (HPKE base mode). Compromise of a long-term key exposes
  past relayed ciphertext it can decrypt. Double Ratchet is the documented
  upgrade (PLAN §6) and is not built in v1.
- **Groups:** v1 groups (~20) use sender keys distributed over pairwise
  channels; membership churn semantics are simpler than MLS. MLS is a later
  upgrade, not a v1 dependency.
- **Unencrypted surface:** contact-card `alias` and `endpoints` are plaintext
  by design — they are connection hints, not secrets; a QR is as copyable as
  paper.
- **Delivery guarantees:** store-and-forward depends on relay operator
  goodwill and TTLs; a hostile or abandoned relay degrades to "offline peers
  may miss messages," always detectable via `seq`, never silently corrupt.

## Comparable deployments

The centralization and metadata tradeoffs here match precedented systems: the
push gateway is the Matrix/Sygnal pattern (PLAN §8); self-hosted untrusted
store-and-forward relays with E2E is the SimpleX/Session pattern; both are on
the App Store (PLAN §14). Nothing in this model depends on Tailscale or any
specific mesh product being installed.
