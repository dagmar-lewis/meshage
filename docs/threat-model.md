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
| **Relay operator** (default or self-hosted — same code, same image) | recipient fingerprint (from `to`), sender fingerprint (from `sender`), envelope type, conversation ID, message ID, body size, timestamps, source IP; inbox contents as opaque ciphertext + queue metadata (counts, TTLs); who talks to whom and when; who blocks whom (`relayBlock` rows); typing frames when they are forwarded live; blob metadata (uploader routing ID, blob UUID, size, upload/first-download times, fetched count, download IP); the sender's sealed push preview ciphertext + conversation ID when it forwards a push; relay control traffic (fetch cursors, ack timing, push-token registration) | plaintext of any envelope body, attachment content, or notification preview (all E2E-encrypted); signatures make injection/tampering detectable; the preview plaintext is sealed to the recipient's agreement key; blob store holds ciphertext only. A malicious operator can still drop, delay, replay, or reorder traffic, and can substitute its own sealed preview (see below) |
| **Relay signing key holder** (the relay identity) | everything the relay operator sees; can sign any challenge as the pinned relay identity | message/preview plaintext; the same limits as the relay operator (it is not a separate trust domain) |
| **Mesh operator** (Tailscale/NetBird coordination, or whoever sees your tunnel) | your endpoints (IPs/100.x names), connection timing, the fact that peers contact each other | message plaintext; direct links carry pinned-TLS + E2E regardless of what the tunnel can observe |
| **LAN attacker** (ARP spoofing, rogue AP, traffic sniffing) | connection metadata to peer IP:47474 | nothing readable — TLS fails closed because the presented SPKI must hash to the fingerprint pinned from the contact card |
| **Push gateway operator** | recipient fingerprint, relay URL, push kind (`alert`/`voip`), device token, the sender's **sealed** preview blob (alert pushes only; dropped if oversize or VoIP), conversation ID | any message content or preview plaintext; the preview is HPKE-sealed to the recipient's agreement key and is treated as opaque (never opened, never logged). Can still strip or replay a preview; given the recipient's public bundle it can also seal a replacement (see below) |
| **Apple (APNs)** | device token, notification delivery metadata, alert payload text (fixed copy or fallback copy) plus the opaque `preview` blob and `conv` when a preview is included; sound-only VoIP push with optional `conv` | preview/message plaintext — the payload is sealed to the recipient's agreement key and only the recipient's Notification Service Extension opens it; preview content is not visible in APNs |
| **TURN operator** (coturn in the compose stack) | that two fingerprints are exchanging SRTP media, packet sizes/timing, allocation credentials | media plaintext — TURN relays SRTP ciphertext only; DTLS keys are authenticated against the pinned identity through the signed signaling envelope ([protocol-spec §16](protocol-spec.md#16-call-signaling-m6)) |

Note on "pairing": a relay necessarily learns which *fingerprint pairs*
exchange envelopes — that is its routing function. It cannot map fingerprints
to humans: real names/aliases exist only inside contact cards exchanged
peer-to-peer, and relay registrations are bare keys. Pairing inference beyond
fingerprints (e.g. linking one person's two contacts) is a traffic-analysis
problem, listed below under what is **not** protected. The relay's blocklist
also necessarily reveals recipient→sender block relationships to the operator.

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

Relay connections use standard TLS plus the protocol-level relay identity
check below; the relay is untrusted infrastructure, not an authenticated peer
— [protocol-spec.md §7.2](protocol-spec.md).

## Relay identity pinning and proof of work

The relay signs its WebSocket challenge with a P-256 identity key
(`RelayIdentity`: generated and persisted 0600 in the data dir, or supplied
via `RELAY_IDENTITY_KEY`); the client verifies it with `RelayHandshake` and
pins the key on first contact, per relay host (PLAN-v5 §3). This keeps
authenticating the relay even over plain `ws://` where TLS gives no assurance.

### What it does and does not stop

- **Stops key substitution.** A TLS MITM, DNS/host hijack, or an operator that
  swaps the relay at the same hostname cannot present a different identity to
  a client that already pinned the original key: the client sees
  `identityChanged`, or `unsignedWithPin` if the replacement omits signing,
  and halts automatic reconnects until the user explicitly resets the pin
  (Settings → Relay). The same is true if the relay loses or rotates its key:
  pinned clients **fail closed** until the pin is reset — intentional, but an
  outage the operator must plan for (a fresh data volume creates a new key).
- **Does not stop a malicious pinned relay.** Whoever holds the pinned key can
  sign any challenge. Pinning authenticates *which* relay is answering, not
  that it behaves. Drop/delay/replay/ordering attacks remain (see attack
  table).
- **Challenge replay is not a break.** The client verifies only that the
  pinned key signed the challenge and then echoes its body; it does not require
  the challenge to be fresh. Replaying a *previous* signed challenge therefore
  still gets a client hello signed over that old nonce — but every relay
  connection uses a fresh per-connection nonce and the relay compares the hello
  body to its current challenge, so that hello cannot authenticate the
  attacker to the real relay. A relay holding the old key can sign fresh
  challenges anyway. The client learns nothing secret in the exchange.
- **First contact is TOFU.** With no pin yet, the first connection can be
  intercepted and its key pinned; there is no out-of-band relay fingerprint
  comparison in the app. High-risk deployments should verify the relay's
  identity key out of band or run their own relay.
- **Client identity is proved separately.** The client hello is signed by the
  client's identity key over the same challenge, so the relay knows the
  connection belongs to a routing ID; the relay does not learn the client's
  IP-to-human mapping beyond connections.

### Proof of work as a Sybil/connection cost

When `RELAY_POW_DIFFICULTY > 0`, the signed challenge carries `pow` =
difficulty and the client's hello must carry `powNonce` solving
`SHA-256(challenge ‖ subject ‖ nonce)` with at least `difficulty` leading zero
bits, where `subject` is the client bundle's canonical base64 bytes and
`challenge` is that connection's challenge body ([protocol-spec §7.2.1](protocol-spec.md)).
Because the challenge is fresh per connection and `subject` binds the solution
to one identity, a solution is neither replayable across connections nor
usable for a different identity, and work cannot be precomputed.

What it does **not** protect against:

- **Botnets / parallel hardware.** Cost is ≈ 2^difficulty hashes per identity
  or connection; it raises the price of mass Sybil identities but does not
  eliminate it.
- **An already-established identity.** One valid identity within the per-identity
  rate/daily limits can still send spam; the daily cap, message buckets, inbox
  cap and blocklists are the relevant controls there, not PoW.
- **A malicious relay.** A relay can ignore or disable PoW, or demand it
  asymmetrically. There is **no client-side maximum** on the advertised
  difficulty in the current code: a hostile/misconfigured relay can demand
  very expensive work and burn the phone's CPU/battery before the handshake
  fails (or succeeds). Users can only switch relays.
- **Metadata or content.** PoW hides nothing and encrypts nothing.

PoW is disabled by default (`RELAY_POW_DIFFICULTY = 0`) so unupdated clients
keep working; operators opt in.

## Sealed push previews

An outgoing `msg`/`attachment-meta` may carry an unsigned `Envelope.push`: a
`PushPreview` (`id`, `title`, `body`, `kind`, optional `conv`; snippet capped
at 140 chars, title at 64) HPKE-sealed in base mode to the recipient's static
agreement key under `info = meshage/<v>/push` ([protocol-spec §6.4](protocol-spec.md)).
The relay copies it into the push hook, the gateway drops previews over 3000
bytes and always drops them for VoIP pushes, and APNs carries the opaque blob
in a `mutable-content: 1` alert. The Notification Service Extension opens it
with the recipient's agreement key and rewrites the notification; failure or
absence leaves the fixed content-free alert ("New message"). The extension
never opens the message database or derives a ratchet key.

- **Confidentiality:** relay, gateway and APNs see only ciphertext plus
  conversation routing metadata (`routingID`, `relayURL`, `kind`, `conv`,
  device token). They cannot read the preview without the recipient's
  agreement private key.
- **Authenticity (sender-signed):** HPKE is base mode to a *public* bundle,
  so encryption alone would let anyone holding the recipient's card — the
  relay included — seal a preview of their own choosing. The sender therefore
  **signs** the preview: `PushPreview` carries `sender` (the signing bundle)
  and `sig` over `id ‖ title ‖ body ‖ kind ‖ conv`, and `conv` must equal the
  signer's own routing id (`isAuthentic`). The Notification Service Extension
  requires a valid signature *and* that the signer is a known contact (the app
  mirrors its contact routing ids into the shared App Group for the
  extension). So a relay/gateway can **drop** a preview or **replay** an old
  signed one, but it cannot mint a preview attributed to a real contact:
  anything it seals with its own key is either implausibly threaded or signed
  by a stranger and ignored (shown as the content-free fallback). The real
  message is always fetched and signature-verified when the app opens; the
  preview is never the source of truth.
- **Replay:** a relay/gateway can replay an old sealed preview (or omit it).
  A stale preview can show an old snippet of the same sender on the lock
  screen; the notification tap still retrieves the actual signed thread. A
  preview from a stranger (self-consistent, unknown signer) is ignored until
  the sender is added as a contact — same as a message request.
- **Title is self-asserted:** the preview `title` is the sender's own display
  name; a contact can rename themselves (the app shows the name you saved for
  them in the thread, but the lock-screen title is what the sender wrote).
- **Opt-out is sender-controlled.** The sender's `push.previews = "0"` setting
  makes the app omit `Envelope.push`; there is no recipient-side way to force
  all senders to omit previews. A sender can also put arbitrary text in the
  preview (up to the caps), so lock-screen content can be misleading/spammy.
- **Key sharing to the extension:** the app stores the agreement key material
  in a shared Keychain access group (signed builds) and in a protected App
  Group file `preview-key.json` (atomic write, `completeFileProtectionUntilFirstUserAuthentication`,
  POSIX 0600) as the simulator/team-less fallback. For a Secure Enclave key
  the stored blob is the enclave-bound representation, not raw key material;
  for software-key builds (Simulator/tests) it is raw key bytes. Any component
  with that access group / App Group membership can read the material, and
  lock-screen display exposes the preview text to anyone who can see the
  device.
- **VoIP pushes carry no preview** (the gateway strips it); CallKit UI is
  rendered after the app decrypts the signed call signal.

## Attachments, bound bodies, and blob handling

### Random per-attachment content keys

New attachments are encrypted with a fresh random AES-256 content key per
blob; the key travels inside the ratchet-sealed `attachment-meta` announcement
(`AttachmentMeta.key`), and the receiver verifies SHA-256 over the ciphertext
before decrypting ([protocol-spec §6.5](protocol-spec.md)). Compared with the
legacy static derivation (`HKDF(static ECDH shared secret, "blob/<blobID>")`):

- The blob store alone is useless without the sealed message carrying the key;
  the blob ID never decrypts anything.
- A leaked legacy derivation lets anyone with the static shared secret decrypt
  every blob ever stored for that pair, regardless of ratchet state. A random
  key is per-attachment: one leaked key exposes one blob.
- Old message/chain keys cannot be recomputed from the current forward-only
  hash-ratchet state, so old attachment keys sealed in old messages are not
  derivable from a compromised *chain position* the way legacy static
  derivation would always be.
- This does **not** manufacture full forward secrecy: the root of the message
  ratchet is still derived from the static agreement-key ECDH secret, so
  compromise of a long-term agreement key plus recorded ciphertexts still
  exposes the traffic that key protected. Legacy attachments remain decryptable
  with the static shared secret.

### Bound (v2) bodies and downgrade

Senders that know the peer supports `aad-1` emit `"MSG2"‖nonce‖ct‖tag` with
AEAD additional data = the envelope's `headerBytes()` (v, type, id, to, conv,
seq, ts, sender), tying the ciphertext to that header independently of the
envelope signature. This is defense in depth: a ciphertext cannot be moved to
another header, replayed under a different envelope, or accepted if signature
checking is bypassed.

The upgrade is **opportunistic**: receivers accept both v1 and v2; senders
choose v2 from stored peer capabilities (card `caps` or a previously observed
bound body). The relay does not participate in capability negotiation, so it
cannot convert an existing v2 body into a v1 body or strip the AAD — the
`"MSG2"` marker and AAD are checked by the AEAD and tampering fails the open.
A malicious relay can, however, only ever *deliver* v1 bodies from peers that
never advertised/used `aad-1` (old clients/cards). For those messages the
header binding is absent and the envelope signature is the only thing tying
ciphertext to header. "Downgrade" therefore means an un-upgraded or
capability-less peer degrades the guarantee to v1; it cannot be forced on an
already-bound ciphertext.

### Blob quotas and delete-after-fetch

The blob store enforces a per-identity stored-byte quota
(`RELAY_MAX_BLOB_BYTES_PER_IDENTITY`, 256 MiB default), a max single blob
(`RELAY_MAX_BLOB_BYTES`, 25 MiB), a free-space watermark
(`RELAY_MIN_FREE_BYTES`, 1 GiB) checked on uploads and serving readiness, and
TTL retention (`RELAY_TTL_DAYS`, 7 days). Uploads are authenticated with
v2 content-bound headers (`X-Chat-Sender`/`X-Chat-Recipient`/`X-Chat-Content-SHA256`
and `X-Chat-Sig` over recipient + ciphertext hash + TTL + one-shot) and
require a registered, non-banned identity; body size is enforced while
streaming and the hash is checked at the end (§21.9); downloads require a
signed `GET:<id>` by the recipient. A blob can be deleted a grace period
after its first download (or immediately after recipient ack)
(`RELAY_BLOB_DELETE_AFTER_FETCH_SECONDS`, 3600 default; 0 = TTL only), which
limits the exposure window once the recipient has persisted it.

Limits: this bounds disk abuse and careless retention, not a malicious
operator — the operator can copy ciphertext before deletion, and sees uploader
identity, blob size, download timing/count and IP. First download starts the
delete timer even if triggered by someone else who learns the UUID. The
SHA-256 check rejects tampered ciphertext before decryption.

## Relay-side blocklist, operator bans, and per-identity limits

### Recipient blocklist (accept-and-drop)

A recipient's `relayBlock` makes the relay accept and drop routed envelopes
from those senders **while still sending `relayReceived`** — the sender sees
the same durable confirmation as for an accepted message and cannot tell it is
blocked. Queued mail from that sender is purged immediately so blocked mail
does not occupy inbox slots; live typing from a blocked sender is dropped.
The blocked sender can still connect and message others (a block is not a
ban), and the recipient's client also drops/acks blocked senders locally and
closes any direct session.

Residual exposure: the relay operator sees the block relationships (they are
rows in the relay database: who blocked which routing ID); a blocked sender
can mint a new identity; a malicious relay can ignore the blocklist and
deliver anyway; and the blocklist cannot stop direct-path attempts at the
network layer (local receive logic drops them, but blocking is not a network
firewall).

### Operator bans

`/admin/ban` is an operator-level refusal: the identity is rejected at the WS
hello (`auth` / "banned"), at `/register`, and at blob upload, and live
sessions are disconnected. Unban lifts all of it. This is purely a
denial-of-service lever on that relay: a banned identity can switch relays or
mint a new key, and the relay operator can always refuse service to anyone.
Ban rows are visible in `/admin/stats` and `/admin/bans`.

### Per-identity limits and inbox-filling tradeoff

After authentication, the relay applies per-identity scheduling: identity
message bucket (60 burst / 20 per second refill), fetch bucket (600/min),
ephemeral bucket (120/min), daily routed-message cap (5000 per UTC day), inbox
cap (500 by default), blob quota, and optional PoW. Coarse per-IP buckets
(WS messages 60/min, register 10/min, blobs 60/min) are backstops, because
many users share a proxy/NAT IP. Limits key on the signed routing ID, so they
only bound an attacker who cannot cheaply mint identities — see PoW above.
Behind trusted proxies the first `X-Forwarded-For` hop is used; a
misconfigured/over-broad `RELAY_TRUSTED_PROXIES` or a proxy that does not
sanitize client-supplied XFF can make per-IP buckets spoofable (identity
buckets still bind to the signature).

Inbox cap tradeoff: under the default `reject-new` policy a sender who fills a
recipient's 500-slot inbox with un-acked mail causes later legitimate senders
to get `quota` until the recipient connects/acks or the TTL expires — an
inbox-stuffing denial-of-service by an authenticated identity. The
`drop-oldest` policy always lands new mail but discards the oldest unread
messages instead. Neither is free; operators choose.

## Identity handoff and message requests

### Identity handoff

Moving a contact to a new device's identity is sent from the **old** identity,
sealed to each contact, naming the successor bundle (`identity-handoff`
payload, [protocol-spec §19](protocol-spec.md)). The receiver rebinds the
contact/conversation to the successor, keeps local history, resets the
ratchet/sequence state, and starts the new key **unverified** (`verifiedAt =
0`), with a system notice telling the user to compare safety numbers again.

- The handoff is TOFU-trust in the old identity. Whoever holds the old key
  (including a compromised old device) can direct contacts to a successor of
  their choosing; the new fingerprint changes the safety number, so the
  out-of-band comparison is the only real check. A user who ignores the notice
  is exposed.
- A malicious relay can delay/drop the handoff or replay it (replay is inert
  once the successor is a known contact) but cannot forge it. If it drops the
  handoff, the new identity's messages arrive without a matching contact and
  are treated as unknown-sender traffic/message requests (or dropped), so
  re-scanning the card or a working handoff is needed.
- History is not transferred: the old device keeps old history, the new device
  starts from the handoff point (and old outbox items are cleared). There is
  still no backup/recovery if the old device is lost.

### Message requests

Anyone who has your identity bundle (contact cards are shareable) can send one
sealed first `.msg` (`seq == 1` or no seq, `text` or `attachment-meta`); the
device can decrypt it from the two public bundles alone and stages it locally
as a request, acking the relay copy immediately so it is not redelivered
([protocol-spec §18](protocol-spec.md)). Sender sees only `relayReceived`
until the request is accepted; accepting adds the contact and replays the
staged envelopes through the normal path (delivered/read receipts then
follow); declining forgets them silently; blocking also sends `relayBlock`.

Consequences: the first message from any stranger is readable to the device
and stored locally (spam/phishing vector), and the sender can learn whether
the request was accepted (delivered receipt) but not whether it was declined.
The relay's daily cap/rate limits/blocklist bound abuse; a first message that
is not `seq 1`, fails to decrypt, or uses another payload kind is acked and
dropped.

## Admin token and metrics exposure

- `/admin/*` (stats, ban/unban, bans list, prune, registration delete) requires
  `X-Admin-Token` matching `RELAY_ADMIN_TOKEN` (constant-time compare). If
  `RELAY_ADMIN_TOKEN` is unset there is no admin surface. `/admin/stats`
  exposes routing IDs of the deepest inboxes, bans, registration/session/blob
  counts and metrics — sensitive operational data; keep the token strong and
  the endpoint behind TLS/private network.
- `RELAY_METRICS_PUBLIC=1`/`true` serves Prometheus `/metrics` **without**
  authentication. Metrics contain counters, rejection reasons, latency
  histograms and gauges (registrations, sessions, inbox depth, blob bytes) —
  no message content, but traffic volumes and operational state. Don't expose
  metrics publicly unless intended.
- The gateway's `POST /register` and `POST /push` require
  `X-Shared-Secret` only when `GATEWAY_SHARED_SECRET` is set. The compose
  default keeps the gateway on an internal network; an exposed gateway with no
  secret lets anyone register tokens or trigger pushes (bounded by per-IP rate
  limits). The app's preferred token binding is `relayPushToken` over the
  authenticated relay socket, so a client can only register tokens for its own
  routing ID; the legacy direct gateway `/register` path is only as strong as
  the shared secret and the network.

## Attack scenarios

| Scenario | Effect without mitigation | Mitigation in v1 |
|---|---|---|
| **Malicious relay drops envelopes** | silent message loss while "online" | per-sender `seq` gap detection shows a gap divider, bounded re-fetch retries try to recover missing mail, and the gap stash decrypts late arrivals; outbox retries; `relayReceived` only after durable commit; users can point the app at a different relay. A malicious relay can still refuse to store or deliver (no cryptographic finality), and an isolated dropped message is only noticed when a later seq or a missing receipt reveals the hole |
| **Malicious relay duplicates / replays** | duplicate messages, possibly out of order | envelope `id` dedupe + `seq` watermark classifies replays as `duplicate` (protocol-spec §9); signatures bind content, so a replay is recognizable and inert. Control payloads are inert at/below the watermark; replayed endpoint updates can re-add stale signed endpoints (no id/seq dedupe there) — see "what is NOT protected" |
| **Relay injects or tampers with messages** | forged messages delivered to victims | every envelope carries `sig` over deterministic `signingBytes`; receivers verify against the contact's bundle — forgery fails signature verification. Body tampering fails AEAD integrity; bound (v2) bodies additionally bind ciphertext to the envelope header. Push previews are sealed + sender-signed (`conv` bound to the signer, signer must be a known contact); replay of an old signed preview and self-asserted titles remain (see "Sealed push previews") |
| **Relay strips/replays/replaces a push preview** | misleading lock-screen text | content-free fallback alert when preview is absent/unopenable; preview is opaque to relay/gateway/APNs; sender-signed preview (`sender`/`sig`, `conv` = signer routing id) refused unless the signer is a known contact, so the relay cannot mint text under a contact's name — it can only strip or replay an older signed preview of the same sender; thread is fetched and signature-verified on open; sender can opt out (`push.previews=0`) |
| **Relay swaps its key / MITM on relay link** | client talks to impostor relay | TOFU pinning of the signed challenge; a changed key or unsigned challenge with a pin halts auto-reconnect until the user resets the pin (protocol-spec §7.2). First contact before any pin is TOFU; a malicious pinned relay can always sign |
| **Sybil / spam identity registration** | disk/CPU/bandwidth exhaustion of a public relay | optional PoW bound to challenge + identity; implicit signed registration; per-identity message/fetch/ephemeral buckets; daily message limit; inbox cap + eviction policy; blob quota; free-space watermark; TTL cleanup (PLAN §7/§12). PoW does not stop well-resourced botnets or established identities |
| **Inbox stuffing (fill a victim's inbox)** | legitimate senders get `quota`; mail delayed | `drop-oldest` eviction policy mitigates by trading oldest unread mail; TTL bounds residence; recipient can block sender. Default `reject-new` leaves the stuffing risk |
| **Endpoint spoofing** (attacker publishes fake reachability hints to divert future direct dials) | victim dials attacker instead of peer | `endpoints` envelopes are signed **and** sealed E2E under the static `endpoints/<sender>` context (protocol-spec §11); receivers accept endpoint updates only from the verified contact identity. Residual: an old signed endpoint update replayed by a malicious relay can re-merge stale hints (no seq/dedupe), and direct connections still require SPKI pin |
| **MITM on LAN / hostile Wi-Fi** | traffic interception or connection hijack | SPKI pinning from the contact card — handshake fails on any key mismatch, hostname-independent |
| **Call signaling MITM / malicious relay injecting media path** | attacker substitutes DTLS fingerprints to wire themselves into a call's media | the `offer`/`answer` signal carries the sender's DTLS fingerprint inside the **signed** envelope; the receiver aborts unless every `a=fingerprint` in the received SDP matches that authenticated value (protocol-spec §16, M6 D3) — the media-path analogue of SPKI pinning |
| **Compromised blob store** | attacker reads/stores attachments | blobs are client-encrypted with a random per-attachment AES-256 key sealed in the message; the receiver verifies the assembled ciphertext SHA-256 against `attachment-meta.sha256` before decrypting; quotas/TTL/delete-after-fetch bound retention. Legacy attachments use the static pairwise derivation (no forward secrecy) |
| **Malicious mesh operator** | endpoint/timing visibility | tunnel is not the boundary: E2E + pinning hold on any layer ([network-modes.md](network-modes.md)) |
| **Push gateway abuse** | spam pings to devices | shared secrets on the hook and register paths when configured (`RELAY_PUSH_SHARED_SECRET`, `RELAY_PUSH_REGISTER_SECRET`/`GATEWAY_SHARED_SECRET`), per-IP gateway rate limits, token binding authenticated over the relay socket; previews are opaque and size-capped, VoIP pushes never carry them; a compromised gateway reveals metadata (who pushes when) and can drop/replay previews, not content |
| **Identity handoff abuse** | contacts rebind to an attacker's successor key | handoff must come from the old contact identity (signed + sealed by it) and the receiver resets verification (`verifiedAt = 0`) with a "compare safety numbers again" notice; the new fingerprint changes the safety number. TOFU in the old key remains the trust anchor; a compromised old key can issue a malicious handoff |
| **Message-request spam / phishing** | strangers reach the device with a readable first message | only sealed `seq == 1` text/attachment messages are staged (other seqs/kinds are acked and dropped); relay copy acked immediately; recipient accepts/declines/blocks; block propagates to relay; relay daily cap and per-identity buckets bound volume. Anyone with the public bundle can try |
| **Device theft / key loss** | permanent identity loss, unreadable old history | Secure Enclave keys are non-exportable — v1 has **no key backup**; losing the device loses the identity; contacts must re-scan a new card. Identity handoff (fresh key on a new device) only helps when the old device is still usable. Accepted open decision (PLAN §13) |
| **QR shoulder-surfing / MITM'd card delivery** | attacker substitutes their identity at bootstrap | the fingerprint comparison screen (grouped hex) and the 60-digit safety number (protocol-spec §12, `SafetyNumber.swift`) are the out-of-band checks for high-risk use; card exchange through a link still assumes a channel that does not rewrite the payload |

## What is NOT protected

State these plainly:

- **Metadata:** message timing, size, frequency, envelope types, conversation
  IDs and fingerprint-level pairing are visible to relays and to any network
  observer. E2E encrypts content, not existence. The relay also sees block
  relationships, fetch/ack patterns, push tokens, blob metadata, and (if it is
  malicious) can test timing/presence. Mitigation is operational (own relay,
  fewer shared relays, `drop-oldest`/PoW choices), not cryptographic.
- **IP visibility:** your relay, the default relay operator, and the mesh
  coordination operator see your IP/endpoints; the push gateway sees device
  tokens and the relay sees download IPs for blobs. Funnel traffic additionally
  traverses Tailscale's relay infrastructure.
- **Device compromise:** Secure Enclave protects key *export*, not a
  compromised OS. Screen-level malware, jailbreaks, and classic access to
  unlocked-device storage are out of scope for any client-side design. The
  Notification Service Extension's agreement-key shared container and the
  lock-screen preview text are additional on-device surfaces.
- **Forward secrecy:** the message layer is a static-ECDH **hash ratchet**
  (one-way chain per direction, bounded gap stash), not a Double Ratchet.
  Compromise of a long-term agreement key plus recorded ciphertexts exposes
  traffic it protected; there is no post-compromise security, and the legacy
  attachment derivation is static as well. Double Ratchet is the documented
  upgrade (PLAN §6) and is not built.
- **Groups:** no group implementation ships in the app yet; the
  `group-info`/`groups-1` codec exists for a fan-out design using member
  bundles distributed pairwise. MLS is a later upgrade, not a v1 dependency.
- **Unencrypted surface:** contact-card `alias`, `endpoints`, `relay` and
  `caps` are plaintext by design — they are connection hints, not secrets; a
  QR is as copyable as paper. Push preview metadata (`conv`, routing IDs) and
  fixed alert copy are visible to APNs/gateway.
- **Preview limits:** sealed previews are confidential and sender-signed, but
  a relay/gateway can still drop one or replay an older signed preview of the
  same sender, and the title is the sender's self-asserted display name.
  Only the fetched, signature-verified message is authoritative.
- **Bound-body downgrade:** v2 header binding is opportunistic; peers that
  never advertise/use `aad-1` (old cards/clients) still send v1 bodies, which
  are accepted and rely on the envelope signature alone.
- **Delivery guarantees:** store-and-forward depends on relay operator
  goodwill, TTLs, inbox caps and bans; a hostile or abandoned relay degrades to
  "offline peers may miss messages," detectable via `seq` gaps and missing
  receipts, never silently corrupt. A recipient's blocklist is invisible to the
  sender but visible to the relay operator; operator bans and inbox stuffing
  are denial-of-service levers.
- **Stale endpoint replays:** endpoint updates are signed and sealed but carry
  no sequence number or duplicate suppression; a malicious relay replaying an
  old signed update can merge stale endpoints back into a contact's list.
- **Client resource exhaustion:** a hostile relay can advertise an absurd PoW
  difficulty (no client-side cap) or hold connections; cost is borne by the
  client until the user switches relays.

## Comparable deployments

The centralization and metadata tradeoffs here match precedented systems: the
push gateway is the Matrix/Sygnal pattern (PLAN §8); self-hosted untrusted
store-and-forward relays with E2E is the SimpleX/Session pattern; both are on
the App Store (PLAN §14). Nothing in this model depends on Tailscale or any
specific mesh product being installed.

---

## Relay hardening additions (v1 additive features)

The relay now enforces several controls that tighten the party table above
without changing the E2E guarantee:

- **Sender binding:** the relay requires an envelope's `sender` bundle to
  equal the authenticated WebSocket identity. A client holding two keys can
  no longer authenticate as A while signing envelopes as C to dodge A's
  blocklist entry, per-identity rate bucket or daily cap, or to misattribute
  reports/status. Recipients still verify every envelope signature against
  the sender bundle.
- **Blob authorization:** uploads are content-bound (signature covers
  recipient, ciphertext SHA-256, optional TTL and one-shot flag) so captured
  upload headers cannot overwrite a blob with different bytes; downloads
  require a signed GET by the blob's recipient (or uploader), closing the
  "anyone who learns a UUID can fetch and burn delete-after-fetch" gap.
  Recipient ack deletes the relay copy immediately after local persistence.
  The relay still sees uploader/recipient fingerprints, blob sizes, times and
  downloader IP; blob content stays client-encrypted. Legacy blobs without a
  recipient binding remain signed-identity-fetchable until their TTL.
- **Inbox quotas:** per-recipient byte caps and per-sender unacked caps bound
  inbox stuffing beyond the 500-envelope count cap. Admin per-identity
  overrides are visible to the relay operator (metadata). `drop-oldest`
  remains an explicit policy tradeoff (oldest unread mail is lost, visible to
  the sender only through missing replies/expiry status).
- **Unknown-sender quarantine:** when enabled, the relay learns each
  recipient's synced allowlist of contacts (routing IDs) and whether a sender
  was quarantined; this is metadata already implied by traffic, but it adds
  an explicit contact-graph copy at the relay. Quarantine is opt-in
  (`RELAY_UNKNOWN_SENDER_POLICY=quarantine`) and a recipient who never syncs
  keeps the classic behavior.
- **Delivery status tombstones:** a relay keeps `(recipient, envelope id,
  sender, state, expiry)` for acked/expired/evicted envelopes for
  `RELAY_STATUS_RETENTION_DAYS` (default 7). This reveals to the operator
  what it already knows, and lets the sender learn "recipient's device acked
  this id" — not read state; clients still rely on sealed receipts for
  delivery/read semantics. Queries are sender-scoped.
- **Push preferences:** the relay stores alert mute switches and muted
  conversation ids per identity to suppress wakes; a relay/gateway can learn
  which conversation ids a user muted (routing metadata). Mail still arrives
  and VoIP calls are never suppressed.
- **Reports/audit/admin:** signed reports add (reporter, accused, message ids,
  reason) rows visible to the operator; reports can be spoofed by the
  reporter only against their own authenticated identity. Scoped read-only
  admin tokens reduce blast radius of dashboard credentials; audit rows are
  operator-visible. Shadow bans are invisible to the sender (same
  `relayReceived` as normal mail).
- **Relay identity rotation:** a successor key signed by the old key
  (`relayRotations` chain in the challenge, excluded from the envelope
  signature like `pow`) lets pinned clients follow an intentional rotation.
  The trust anchor is still the originally pinned key (TOFU); a compromised
  old relay key can sign a malicious successor — clients that require
  out-of-band relay verification should still compare the displayed
  fingerprint. A rotation chain is bounded to 16 links; clients offline
  through more rotations still need a manual pin reset.
- **Signed card hosting:** a hosted card URL serves public contact-card JSON
  (`alias`, `endpoints`, `relay`, `caps`, `pub`) and reveals the publisher's
  IP/identity access pattern to the relay; the card contains no secrets and
  its `pub` fingerprint must match the URL routing ID. Fetching someone's
  card URL is unauthenticated public GET (like any web page).
- **Signed HTTP fallback API:** same privacy properties as the WebSocket
  relay (it routes through the same hub); adds request timestamp/nonce replay
  protection in memory. Plain HTTP exposes metadata as documented for relays;
  TLS is still recommended.
- **Adaptive load shedding** and runtime settings are availability controls,
  not confidentiality; `RELAY_SHED_*` can refuse new connections/blob uploads
  under DB slowness (existing sessions keep routing mail). The operator can
  raise PoW difficulty or change eviction policy at runtime (no restart).
- **Backup/restore CLI** copies the same ciphertext state plus
  `relay-identity.json` and a checksum manifest; backups remain as sensitive
  as the relay volume (metadata + opaque ciphertext). Protect backup
  directories like the data volume.

Still not protected (unchanged): message metadata, traffic analysis, device
compromise, forward secrecy across long-term keys, inbox/relay availability
against a malicious relay, and the multi-node/federation/S3/group-fanout
features explicitly listed as not yet built in protocol-spec §21.14.
