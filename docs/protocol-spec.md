# meshage wire protocol — reference

Source of truth: `MeshCore/` (canonical codec: `MeshCore/Sources/MeshCore/`) and
[PLAN.md §5](../PLAN.md) (wire format), [§2](../PLAN.md) (identity), [§3](../PLAN.md)
(transports), [§6](../PLAN.md) (crypto), [§7](../PLAN.md) (relays); delivery
contract, relay hardening and push previews follow [PLAN-v5](../PLAN-v5.md) §3–§6.
This document describes what is on the wire today: envelope protocol version 1
with a number of additive, backwards-compatible extensions (optional envelope
fields, additional `InnerPayload` kinds, relay control frames, and bound "v2"
message bodies). Upgrade paths are listed at the end and marked as not-yet-built.

Audience: anyone implementing a compatible client or verifying what a relay
can and cannot see. Companion documents: [threat-model.md](threat-model.md),
[network-modes.md](network-modes.md), [self-host-guide.md](self-host-guide.md),
[load-testing.md](load-testing.md).

---

## 1. Encoding rules

- One JSON object per WebSocket message, UTF-8, no length framing. Clients send
  text frames; the relay also accepts binary frames carrying the same UTF-8 JSON
  (`Routes.swift`). Outbound frames are UTF-8 JSON text.
- Binary values (`body`, `sig`, `enc`, `ct`, per-chunk `data`, bundles inside
  `sender`/`to`) are base64. `Data` fields use JSON's standard base64 string
  encoding.
- The canonical encoder uses sorted keys (`JSONEncoder(.sortedKeys)`); receivers
  must accept any key order. `nil` optional fields are **omitted**, not `null`.
- Every envelope carries `v: 1`. Decoding rejects any other version
  (`MeshCoreError.protocolVersionMismatch`). Breaking changes bump `v` and are
  announced in release notes; v1 clients and relays never negotiate.
- **Additive, backwards-compatible extensions** stay on `v: 1` and decode
  leniently: unknown envelope types decode to `.unknown(raw)` (re-encoding to
  the original string), unknown `InnerPayload` kinds decode to
  `.unknown(raw)`, and three optional envelope fields (`push`, `pow`,
  `powNonce`) ride **outside** `signingBytes()` so older verifiers accept them
  unchanged. Relay control frames (§7.3) are additive JSON objects with a
  single `relay…` key; old clients treat undecodable frames as per-request
  noise and old relays simply never send the newer frames.
- Keep the codec trivially portable (JSON + base64 only — PLAN §5). A new
  client port is small; mirror `MeshCore` byte-for-byte rather than
  re-interpreting this document where they differ.

## 2. Envelope fields

| Field | Type | Present in | Signed? | Notes |
|---|---|---|---|---|
| `v` | int | all | yes | protocol version, currently `1` |
| `type` | string | all | yes | `hello` / `msg` / `ack` / `receipt` / `typing` / `fetch` / `chunk` / `endpoints` / `call`; unknown strings decode as `.unknown` (§1) |
| `id` | string (UUID) | all | yes | used for dedupe and acks |
| `to` | b64 | user-directed | yes | recipient **identity bundle** (§4), not a bare fingerprint — the recipient's HPKE agreement key must be available to encrypt; omitted on control envelopes |
| `conv` | string (UUID) | conversational envelopes | yes | conversation ID; omitted on control envelopes |
| `seq` | int | conversational envelopes | yes | per-conversation, per-sender sequence number (§9) |
| `ts` | int | user messages | yes | sender timestamp, milliseconds since epoch |
| `sender` | b64 | all except an unsigned relay challenge (relay with no identity) | yes | sender identity bundle (§4) |
| `body` | b64 | type-dependent | yes | E2E ciphertext or control payload — **opaque to relays** (§6) |
| `sig` | b64 (DER) | all authenticated envelopes | — | ECDSA-P256 (DER) over `signingBytes` by the sender's signing key (§5) |
| `push` | string | `msg` (optional) | **no** | sealed push preview (`SealedBody.base64`, §6.4); unsigned on purpose so unupdated verifiers keep accepting the envelope |
| `pow` | int | relay → client `hello` (optional) | **no** | proof-of-work difficulty (leading zero bits) the relay demands (§7.2) |
| `powNonce` | string (b64) | client → relay `hello` (optional) | **no** | proof-of-work solution: base64 of the 8-byte nonce (§7.2) |

Relays see only: recipient fingerprint (from `to`), sender fingerprint (from
`sender`), message ID, body size, timestamps, conversation ID, envelope type,
and the routing/inbox metadata these imply ([threat-model.md](threat-model.md)).
`push` is opaque ciphertext to a relay; `pow`/`powNonce` exist only on the
handshake.

## 3. Envelope types and where they travel

| Type | Direct link | Via relay | Purpose |
|---|---|---|---|
| `hello` | yes | yes | handshake + registration (§7, §8) |
| `msg` | yes | yes | E2E-encrypted user message / control payload (`InnerPayload` sealed in `body`, §6) |
| `ack` | **direct-only** | no | unsigned transport-level delivery acknowledgement (§8); over a relay, deletion is `relayAck` / bare `ack` (§7.6) |
| `receipt` | yes | yes | sealed delivery/read receipt (`InnerPayload(kind: "receipt")` in `body` under the static `receipts/<sender>` context, §17); legacy unsealed direct-only form still accepted |
| `typing` | yes | via `relayEphemeral` only | ephemeral typing indicator; never queued or stored. On the relay socket it is wrapped in a `relayEphemeral` frame and forwarded live or dropped (§7.8) |
| `fetch` | no | client → relay only | legacy pull of all queued envelopes (new clients use `relayFetch`, §7.6) |
| `chunk` | yes | relay routes it, but the app uses it on the direct path only | attachment chunk (`BlobChunk` JSON in `body`, §10); no `seq`, sent over a live direct link |
| `endpoints` | yes | yes | signed endpoint-update mailbox envelope sealed under the static `endpoints/<sender>` context (§11) |
| `call` | yes | yes | E2E-encrypted call signaling (`CallSignal` HPKE-sealed, §16) — opaque to relays like `msg`, with a short relay TTL |
| `unknown` | — | rejected by relay | decode-lenient placeholder for a type this build does not know; re-encodes unchanged |

The direct-only types exist because stateless relay delivery cannot preserve
transport semantics: a relay delivers to an offline peer hours later, where
`typing` is meaningless and `ack` is a per-link fact. Read receipts moved from
the sealed-`msg` fallback to a dedicated sealed `receipt` envelope (static
context, no `seq`), which relays route and store like mail without being able
to read the read state.

## 4. Identity and fingerprints

- Identity = a P-256 keypair held in the **Secure Enclave** (non-exportable;
  software keys exist only for Linux/test/Simulator builds). No accounts, no
  registration authority. Display alias is cosmetic.
- `IdentityPublicBundle` = two raw X9.63 points (65 bytes each): the **signing**
  key and the **agreement** (HPKE-recipient) key, serialized as canonical JSON
  `{"a": "<b64>", "s": "<b64>"}` and carried base64 in `sender` / `to` /
  contact-card `pub`. Decoding rejects points that are not valid P-256 keys.
- **Fingerprint** = SHA-256 over the signing key's SPKI DER — deliberately the
  same quantity a TLS peer pins for the self-signed certificate whose key *is*
  the identity key. One number means "this identity" everywhere: contact cards,
  TLS pinning, relay routing.
- **Routing ID** = 64-character lowercase hex of the signing-key fingerprint.
  Relay inbox names, block lists, the push-gateway's fingerprint→token map,
  and relay rate-limit buckets are keyed by it. The relay derives the inbox
  from the bundle in `to` (no plaintext addressing exists).
- Signature verification: `verifySignature()` re-derives `signingBytes` from
  the envelope and checks `sig` against the bundle in `sender`.
- **Identity handoff** (§19) moves a contact to a successor bundle signed by
  the old identity; the new key is a new identity (new fingerprint) and must
  be re-verified by safety-number comparison.

## 5. Canonical signing bytes

`sig` covers a deterministic, length-prefixed serialization of every signed
field in fixed order (the `sig` field itself excluded). Each field is
`UInt32` **big-endian** length prefix + UTF-8 bytes for the first eight fields;
the body is a `UInt32` big-endian length + raw bytes:

| Order | Field | Serialized as |
|---|---|---|
| 1 | `v` | decimal string, e.g. `"1"` |
| 2 | `type` | rawValue, e.g. `"msg"` |
| 3 | `id` | the UUID string |
| 4 | `to` | the bundle's base64 text, or `""` if absent |
| 5 | `conv` | the conversation UUID string, or `""` |
| 6 | `seq` | decimal string, `"0"` if absent |
| 7 | `ts` | decimal string, `"0"` if absent |
| 8 | `sender` | bundle base64 text, or `""` |
| 9 | `body` | **raw** bytes (not base64), length-prefixed |

- `Envelope.headerBytes()` is fields 1–8 only — the signed envelope header
  without `body`. It is the **AEAD additional data** for bound (v2) message
  bodies (§6.1).
- `Envelope.signingBytes()` is `headerBytes()` followed by the `UInt32`
  big-endian body length and the raw body bytes.
- `push`, `pow` and `powNonce` are **excluded** from both: they are unsigned,
  backwards-compatible additions. `pow`/`powNonce` are bound to the signed
  challenge nonce instead (§7.2); `push` is HPKE-sealed to the recipient plus
  the envelope signature still covers the message it previews.

Implementations must produce byte-identical output to
`Envelope.signingBytes()` in `MeshCore/Sources/MeshCore/Envelope.swift`.
Signatures are ECDSA-P256 with DER encoding; deterministic-RFC6979-style
re-verification is not assumed — treat each envelope's signature as verify-only.

## 6. E2E layer

- **HPKE** (RFC 9180) with ciphersuite **DHKEM(P-256, HKDF-SHA256) + HKDF-SHA256 +
  AES-128-GCM**, base mode (no sender-auth KEM — sender authenticity comes from
  the envelope signature).
- HPKE `info` = `meshage/<v>/<purpose>`; purposes in use: `call` (call signaling,
  §16), `push` (sealed notification preview, §6.4). The `message` purpose
  remains the legacy sealed-box path (`IdentityKeystore.seal/open`) in MeshCore as
  a fallback primitive for contexts without a session; the app's message path is
  the pairwise session below, **not** HPKE sealed-boxes.
- `SealedBody` = `{"ct": "<b64>", "enc": "<b64>"}` with
  `SealedBody.base64` = base64 of the JSON encoding (sorted keys). Where a
  field carries a `SealedBody`:
  - `Envelope.body` on a `.call` envelope holds the UTF-8 bytes of
    `SealedBody.base64` (so the JSON `body` is base64 of that base64 text —
    double encoded).
  - `Envelope.push` is the `SealedBody.base64` string itself.

### 6.1 Message session layer (hash ratchet)

Message bodies use **pairwise sessions** (`MeshCore/PairwiseSession.swift`,
PLAN §6: "start with sealed boxes + hash ratchet, upgrade path to Double
Ratchet") built from the raw P-256 ECDH shared secret between the two peers'
agreement keys:

- **Root** per direction:
  `HKDF-SHA256(sharedSecret, salt="meshage", info="session-root/<context>")`
  (32 bytes) where `<context>` is the **sender's routing ID** — so both peers
  derive identical, direction-separated chains (`my send chain == peer's recv
  chain for me`).
- **Ratchet**: `chain₀ = root`; `chainₙ₊₁ = HKDF-SHA256(chainₙ, info="chain")`
  (empty salt, 32 bytes); message keyₙ = `HKDF-SHA256(chainₙ, info="msg")`
  (16 bytes, AES-128-GCM). Position 1 is keyed by the root itself.
- **Two wire-body layouts share the ratchet**:
  - **v1**: `nonce ‖ ciphertext ‖ tag` (12-byte random nonce, 16-byte tag),
    AEAD AAD = empty.
  - **v2 ("bound")**: `"MSG2" ‖ nonce ‖ ciphertext ‖ tag`, sealed with
    **AEAD AAD = the envelope's `headerBytes()`** (§5), so the ciphertext is
    cryptographically tied to its own header (v, type, id, to, conv, seq, ts,
    sender) independently of the envelope signature.
  - `PairwiseSession.isBoundBody(body)` tests for the 4-byte marker. A sender
    emits v2 only for peers that advertise `Capability.aadBody` (§6.3) on
    their contact card; receivers accept either layout, passing `headerBytes()`
    as AAD for every open attempt (v1 ignores AAD, so an old peer's bodies
    still open). A v1 body that happens to start with `"MSG2"` (odds 2⁻³²)
    fails to open rather than decrypting wrongly.
- **Chain discipline** (must match on both peers): stored chain state = the key of
  the *last used/received message* in that direction. Sender: `chain = stored ? HKDF-next(stored) : root`.
  Receiver: same, plus `(seq − watermark − 1)` extra `HKDF-next` steps to re-derive across
  sequence gaps; the watermark and stored chain advance only for `msg` envelopes.
  Skipped chain keys are stashed in a bounded per-conversation gap table (≤ 64
  positions) so a late message still decrypts.
- **Static-context payloads are outside the ratchet** (no `seq`, never advancing,
  chain = `initialChainKey`, v1 layout):
  - `endpoints/<sender routingID>` — endpoint updates (§11);
  - `receipts/<sender routingID>` — sealed delivery/read receipts (§17).
  Both are addressed/signed like `msg` and ride the relay inbox when offline.
- **Attachment blob keys**: new attachments carry a **random AES-256 content key**
  in `AttachmentMeta.key`, sealed inside the announcement (§10). The legacy
  derivation `HKDF-SHA256(sharedSecret, salt="meshage", info="blob/<blobID>")`
  (32 bytes) remains the receiver fallback for attachments sent before random
  keys existed.
- Upgrade path: Double Ratchet (self-encrypting keys with out-of-order
  buffering) — the `InnerPayload` codec and envelope fields are stable across
  that migration.

### 6.2 InnerPayload kinds

Decrypting an `Envelope.body` yields canonical JSON `InnerPayload`. Kinds are
additive and decode leniently: an unknown kind becomes `Kind.unknown`, so the
app can ack and show a placeholder instead of wedging the inbox. Senders gate
newer kinds on the peer's advertised capabilities (§6.3).

| Kind | Fields | Meaning |
|---|---|---|
| `text` | `text`, optional `replyTo` | a chat message (or the text of an edited message / caption) |
| `attachment-meta` | `attachment: AttachmentMeta`, optional `replyTo`, optional `text` (caption) | announces an attachment (§10) |
| `receipt` | `receipt: ReceiptPayload` | delivery/read state, sealed over a static context (§17) |
| `endpoint-update` | `endpoints: [{kind, host, port}]` | endpoint churn handling (§11) |
| `reaction` | `reaction: {messageID, emoji}` | add a reaction; empty `emoji` removes it |
| `delete` | `delete: {messageID}` | withdraw a previously sent message for everyone |
| `edit` | `edit: {messageID, text}` | replace the text of a previously sent message |
| `identity-handoff` | `handoff: {pub}` | the sender's identity moved to a successor bundle (§19) |
| `disappear` | `disappear: {seconds}` | set the conversation's disappearing-message timer; `0` turns it off |
| `group-info` | `group: GroupInfoPayload` | group membership/name sync for fan-out groups (codec only; see §15) |
| `profile` | `profile: ProfilePayload` | profile update: `alias` optional (1–64 chars) and `bio` optional (`""` clears, ≤140 chars); sealed control payload consumed by `profile-1` peers, no bubble |
| `unknown(String)` | — | a kind this build does not know; displayed as a placeholder |

Payload sub-structures:

- **`AttachmentMeta`**: `blobID` (lowercase UUID string), `name`, `mimeType`,
  `size` (plaintext bytes), `sha256` (hex SHA-256 of the **encrypted** blob),
  `key` (optional base64 32-byte AES-256 content key; absent on legacy
  attachments), `durationMs` (optional playback duration for audio/video).
- **`ReceiptPayload`**: `messageID`, `state` (`delivered` \| `read`),
  optional `messageIDs` (additional ids). `allMessageIDs` deduplicates with
  `messageID` first. `covering(ids, state)` builds a batch receipt with
  `messageID = ids.first` and the rest in `messageIDs` (senders cap a batch
  at 500 ids). `messageID` is the single-message form older peers understand.
- **`ReactionPayload`**: `messageID`, `emoji`.
- **`DeletePayload`**: `messageID`. Receivers apply a delete only when the
  envelope's sender is the message's author.
- **`EditPayload`**: `messageID`, `text`. Same author check.
- **`IdentityHandoffPayload`**: `pub` = the successor identity bundle's base64.
- **`DisappearingTimer`**: `seconds` (`0` = off).
- **`GroupInfoPayload`**: `revision` (monotonic; older state ignored), `name`,
  `members: [{alias, pub}]` — member bundles, distributed pairwise by whoever
  changes membership.

`replyTo` is the message id a `text` or `attachment-meta` payload replies to.
Control payloads (`reaction`, `delete`, `edit`, `disappear`, `identity-handoff`,
`group-info`) still allocate a `seq` and consume a ratchet step exactly like a
message, even though they have no bubble of their own.

### 6.3 Capabilities (`ContactCard.caps`)

Capability strings a contact card may advertise; older cards carry no `caps`
at all (treat as v1-only). `Capability.current` = all four.

| Capability | Meaning |
|---|---|
| `aad-1` | bound (v2) bodies: AEAD additional data = envelope header (§6.1) |
| `rich-1` | replies, reactions, remote delete, edit, disappearing timers |
| `handoff-1` | identity handoff envelopes (§19) |
| `groups-1` | fan-out groups (`group-info` payloads) |
| `profile-1` | live profile updates (`profile` payloads: alias + bio) |

`PeerCapabilities` is the stored set: the card's `caps` plus whatever a peer
has demonstrated on the wire. A successfully opened bound body proves `aad-1`
and is recorded even if the card predates `caps`.

### 6.4 Sealed push previews

The notification text for one message, sealed end-to-end so relay, gateway and
APNs all carry opaque bytes (PLAN-v5 §6.4, decision D2). Sealed with **HPKE base
mode** to the recipient's static agreement key under
**`info = meshage/<v>/push`**; the `Envelope.push` string is a
`SealedBody.base64` (§6).

`PushPreview` JSON: `id` (envelope id), `title` (sender display name as the
sender asserts it), `body` (snippet or attachment noun), `kind`
(`text` \| `photo` \| `file` \| `call`), optional `conv` (the SENDER's
routing id — the receiver's thread key; conversation ids are local to each
device), and the attribution fields `sender` (the sender's signing bundle,
base64) and `sig` (ECDSA-P256 by `sender` over length-prefixed
`id ‖ title ‖ body ‖ kind ‖ conv`). `seal(...)` fills `sender`/`sig` before
sealing; `open(...)` throws `PushPreviewError.badSignature` unless the
signature verifies AND `conv` equals the signer's own routing id
(`isAuthentic`) — a preview can only name a thread with the identity that
wrote it. Limits:
**`maxSnippet = 140`** characters (whitespace collapsed to one line, ellipsis
when truncated), **`maxTitle = 64`** characters. The app's `make(...)` helper
uses noun `Photo` / `File` for attachments with empty caption and `""` for
`text`/`call`; the app attaches a preview only for `text` and
`attachment-meta` payloads (photo when `mimeType` starts with `image/`, else
file), and only when the `push.previews` setting is not `"0"`. Payloads with
nothing to preview get no `push` field.

Why the signature: HPKE is base mode to a *public* bundle, so anyone holding
the recipient's card (the relay included) can seal a preview of their own —
encryption alone proves nothing about who wrote it. The sender signature makes
the preview attributable: a relay can drop or replay a preview, or mint one
under its OWN identity (self-consistent `conv`), but it cannot produce text
attributed to a real contact's routing id. The Notification Service Extension
(§14.1) additionally requires the signer to be a known contact (the app
publishes its contact routing ids into the shared App Group), so a
stranger-signed preview is ignored like a message request. Residual limits,
recorded in the threat model: the relay can show an older signed preview of
the same sender again, and the title is still the sender's self-asserted
display name (a contact can rename themselves). The thread itself is always
fetched and signature-verified. The extension opens the preview with the
agreement key (§14) and never opens the message database or touches a ratchet.

### 6.5 Attachment crypto

- New attachments: fresh random **AES-256 content key** per blob
  (`BlobCrypto.randomContentKey()`), AES-GCM with a random 12-byte nonce; wire
  ciphertext = `nonce ‖ ciphertext ‖ tag`. The key is base64 in
  `AttachmentMeta.key` (32 bytes), which travels inside the ratchet-sealed
  announcement. The blob ID alone decrypts nothing, and attachment secrecy does
  not rest on the static pairwise secret.
- Legacy attachments (no `key`): receiver derives
  `HKDF-SHA256(sharedSecret, salt="meshage", info="blob/<blobID>")` — the static
  derivation has no forward secrecy; it remains only for compatibility.
- The HPKE sealed-box path (`IdentityKeystore.seal/open`) remains the fallback
  primitive for contexts without a session.

## 7. Relay protocol

The relay is one Vapor service (`relay/` + `RelayCore/`, PLAN §7, PLAN-v5 §4/§5).
It stores/forwards signed envelopes and never sees or stores `InnerPayload`
plaintext; blob endpoints serve already-encrypted bytes only. It verifies
envelope signatures but never alters signed fields.

### 7.1 HTTP endpoints

| Endpoint | Method | Auth | Purpose |
|---|---|---|---|
| `/health` | GET | — | liveness: `{"ok":true,"version":1}` |
| `/ready` | GET | — | readiness: `{"ready":bool,"reasons":[...]}`; 200 or 503. Ready means the SQLite database accepts a write and the data volume is above `RELAY_MIN_FREE_BYTES` |
| `/metrics` | GET | `X-Admin-Token` = `RELAY_ADMIN_TOKEN`, or public when `RELAY_METRICS_PUBLIC=1`/`true` | Prometheus text (version 0.0.4): events, rejections, histograms (`route_latency`, `fetch_latency`, `inbox_commit_latency`), gauges |
| `/register` | POST | signed body | signed registration by identity key: `{"pub": "<bundle b64>", "sig": "<b64>"}` where `sig` verifies over UTF-8 `"register"`; per-IP limit; 200 `{"ok":true,"routingID":"<64 hex>"}`, 400 malformed/invalid, 403 banned, 429 rate-limited |
| `/ws` | WS | challenge handshake (§7.2) | envelope inbox + relay control frames; max frame `RELAY_MAX_MESSAGE_BYTES` (1 MiB); accepts text or binary frames carrying the same JSON; server ping cadence `RELAY_HEARTBEAT_INTERVAL_SECONDS` |
| `/blob/:id` | PUT | v2 signed upload (§21.9): `X-Chat-Sender`, `X-Chat-Recipient`, `X-Chat-Content-SHA256`, `X-Chat-Sig` over `PUT:<id>:<sha256>:<recipient>:<ttl>:<oneShot>` (or resumable `PUTR:` variant) | upload encrypted attachment bytes; `id` must be a **canonical lowercase UUID** (`BlobStore.isValidID`, rejects traversal); sender must be registered and not banned; per-IP bucket; body **streamed** while hashed and cut off past `RELAY_MAX_BLOB_BYTES` (413); empty body 400; body hash mismatch 400; per-identity quota and free-space watermark 507; resumable chunks 202; 201 Created |
| `/blob/:id` | GET | signed `X-Chat-Sender` + `X-Chat-Sig` over `GET:<id>` (recipient or uploader once bound) | stream encrypted bytes off disk (supports `Range` for resume); records first download; 400 invalid id, 401 unsigned, 403 not recipient/uploader, 404 absent/expired (TTL or delete-after-fetch), 429 rate-limited |
| `/admin/stats` | GET | `X-Admin-Token` | JSON: `uptimeSeconds`, `sessions`, `connectedIdentities`, `registrations`, `inboxDepth` (top 50 identities with counts), `inboxBytes`, `blobBytes`, `freeBytes?`, `bans`, `signedChallenge`, `powDifficulty`, metrics snapshot |
| `/admin/ban` | POST | admin token | `{"routingID":"<64 lowercase hex>","reason":"…"?}`; adds ban and closes live sessions; returns `{routingID,banned:true,closedSessions}` |
| `/admin/unban` | POST | admin token | removes ban; 200 or 404 |
| `/admin/bans` | GET | admin token | list `[{routingID, reason, createdAt}]` |
| `/admin/prune` | POST | admin token | run one cleanup sweep now; returns `{inbox, blobs, rateBuckets}` |
| `/admin/registrations/:routingID` | DELETE | admin token | forget a registration + its counters; 204 or 404 |

Admin authentication is a constant-time comparison of `X-Admin-Token` against
`RELAY_ADMIN_TOKEN`; when that variable is unset there is **no admin surface**
(every `/admin/*` and `/metrics` request is 401 unless metrics are explicitly
public). Client IPs for per-IP limits/rate limiting come from the TCP peer;
when the peer is a trusted proxy (loopback and private ranges always, plus
`RELAY_TRUSTED_PROXIES` prefixes) the first `X-Forwarded-For` hop is used.

### 7.2 WebSocket handshake, relay identity, proof of work

The relay's challenge is **signed by the relay identity key** (§7.10) when one
is loaded, so clients can pin the relay (trust on first use, PLAN-v5 §3) and
keep authenticating it even over plain `ws://` where TLS gives no assurance.
Unupdated clients ignore the extra `sender`/`sig`/`pow` fields and keep working.

1. **Challenge** — relay → client, on accept: an `Envelope(type: .hello)` with a
   fresh UUID `id`, `body` = **UTF-8 bytes of a 64-character lowercase hex
   string** of 32 random bytes (not raw bytes; on the JSON wire `body` is the
   base64 of that hex text), `sender` = relay bundle and `sig` over
   `signingBytes()` when the relay has an identity, and `pow` = required
   difficulty when `RELAY_POW_DIFFICULTY > 0` (omitted when 0). The challenge
   is single-use and bound to the connection.
2. **Client hello** — client → relay: `hello` with `sender` = its bundle,
   `body` = the **identical challenge body bytes**, `sig` over `signingBytes()`
   (which covers `body`), and `powNonce` = base64 of the 8-byte PoW solution
   when the challenge demanded one. `to`/`conv`/`seq` omitted.
3. **Verification** — the relay requires: `type == hello`; valid sender bundle
   with a non-empty routing ID; `body ==` this connection's challenge; valid
   signature against that bundle. Failures send `relayError` `auth` and close.
   Then:
   - **Bans**: a banned routing ID is refused with `relayError` `auth`,
     `detail: "banned"`, and closed.
   - **Proof of work** (when `RELAY_POW_DIFFICULTY > 0`): `powNonce` must decode
     to 8 bytes solving `ProofOfWork(challenge = this connection's challenge
     bytes, subject = Data(sender bundle canonical base64 UTF-8), difficulty)`
     (§7.2.1). Failure sends `relayError` `pow` and closes.
   - **Registration is implicit**: a valid signed hello is proof of key
     possession and registers the identity (`registrations.register(bundle)`,
     creating the record the daily message cap counts against). Ad-hoc
     `/register` remains for compatibility. Registration errors are logged but
     do not reject the connection.
   - **Auth deadline**: a socket that never completes the handshake is closed
     after `RELAY_AUTH_TIMEOUT_SECONDS` (10 s default) with `relayError` `auth`,
     detail `"authentication deadline exceeded"`.
4. **Session** — the connection is bound to the sender's routing ID.
   `byRoutingID[routingID] = connection` (last connection wins for live
   delivery; earlier sockets stay open). The relay immediately sends
   `relayWelcome` (§7.3) followed by `relayNotify{pending}` with the current
   queued count.
5. **Reconnects** repeat steps 1–4.

Client-side **relay pinning** (`RelayHandshake` in MeshCore, `RelayClient` in
the app): `verifyChallenge(challenge, expectedNonce:?, pinned:)` checks the
type, optional nonce equality, signature; if the challenge carries a
`sender`+`sig` it returns the bundle and rejects a different key from the pin
(`identityChanged`), otherwise returns nil (unsigned). The app pins the first
signed challenge per relay host (`relay.pin.<host>`); once pinned, a different
key (`identityChanged`), a bad signature (`signatureInvalid`), or a downgrade to
an unsigned challenge (`unsignedWithPin`) halts automatic reconnects until the
user explicitly resets the pin (Settings → Relay). Relay without identity ⇒
unsigned challenges on first contact, no pin. Error cases in
`RelayHandshakeError`: `notAChallenge`, `nonceMismatch`, `signatureInvalid`,
`identityChanged`, `unsignedWithPin`, `powRejected` (declared for a PoW
refusal; the app's connection failure path treats a relay `pow` error frame as
a handshake failure).

#### 7.2.1 ProofOfWork exact input

`ProofOfWork` (hashcash-style, PLAN §7 "PoW quota"):

- `challenge` = the relay challenge **body bytes** (`session.challenge`: the
  64-byte hex text, exactly as sent).
- `subject` = `RelayHandshake.powSubject(for: bundle)` =
  `Data(bundle.base64.utf8)` — the **canonical base64 text bytes** of the
  client's identity bundle.
- `nonce` = 8-byte **big-endian** counter (wire width `nonceLength = 8`,
  base64 in `Envelope.powNonce`).
- Hash input layout: **`SHA-256(challenge ‖ subject ‖ nonce)`** (simple
  concatenation, no separators or lengths).
- Valid iff the digest has at least `difficulty` **leading zero bits**
  (`leadingZeroBits`). Cost ≈ 2^difficulty hashes. `difficulty == 0` disables
  (`verify` returns true; `solve` returns 8 zero bytes). `verify` also rejects
  a nonce whose length is not 8. The challenge binding prevents replay across
  connections/precomputation; the subject binding makes one solution
  authenticate one identity.

### 7.3 Relay control frames (`RelayFrame`)

JSON objects with a single `relay…` key, distinct from envelopes so clients and
relays can tell them apart without trying both codecs. The set is additive and
version-free. Wire shapes (sorted keys):

**Client → relay**

| Frame | Wire JSON | Notes |
|---|---|---|
| `relayFetch` | `{"relayFetch":{"cursor":"c:<seq>"?,"limit":100}}` | pull one inbox page; `cursor` nil = first page; `limit <= 0` streams everything (legacy callers) |
| `relayAck` | `{"relayAck":{"ids":["<envelope id>", …]}}` | delete queued envelopes after local persist (batched) |
| `relayPushToken` | `{"relayPushToken":{"kind":"alert"\|"voip","token":"<hex>"}}` | bind an APNs/PushKit token to the **authenticated** identity; relay forwards to gateway `/register` |
| `relayBlock` | `{"relayBlock":{"ids":["<64 hex sender routing ID>", …]}}` | stop storing mail from these senders for the authenticated recipient; at most 500 ids per frame |
| `relayUnblock` | `{"relayUnblock":{"ids":[…]}}` | lift blocks |
| `relayEphemeral` | `{"relayEphemeral":{"to":"<recipient bundle b64>","data":"<signed typing envelope b64>"}}` | live-only envelope; never stored/acked/pushed (§7.8) |
| `relayPing` | `{"relayPing":1}` | application-level liveness probe |
| `relayPong` | `{"relayPong":1}` | answer / client-side liveness reply |

**Relay → client**

| Frame | Wire JSON | Notes |
|---|---|---|
| `relayWelcome` | `{"relayWelcome":{"features":[…],"heartbeatIntervalMs":30000,"iceServers":[…],"serverTimeMs":<ms>}}` | first frame after a valid hello: ping cadence in ms (0 = off), server wall clock (call staleness), feature strings, optional ICE servers `{urls, username?, credential?}` (§7.9) |
| `relayReceived` | `{"relayReceived":"<envelope id>"}` | the envelope is **durably queued** — this, not the socket write, is "sent" (store-first contract) |
| `relayError` | `{"relayError":"<code>","ref":"<envelope id>"?,"detail":"…"?,"retryAfterMs":n?}` | **flat at the top level** (backwards-compatible with the pre-v5 relay). Codes: `auth`, `bad-envelope`, `bad-sig`, `bad-recipient`, `unsupported-type`, `quota`, `rate`, `too-large`, `already-authed`, `pow`. `rate` and `quota` are retryable; `ref` names the envelope when per-message |
| `relayNotify` | `{"relayNotify":{"pending":n}}` | queued mail is waiting; sent after `welcome` |
| `relayFetched` | `{"relayFetched":{"remaining":n,"cursor":"c:<seq>"?}}` | end of a fetch page; `remaining` still queued after this page; `cursor` resumes **after** this page, present only when `remaining > 0` (nil on relays too old to page) |
| forwarded ephemeral | raw signed `.typing` envelope bytes | the relay forwards `data` verbatim to the recipient's live socket (not wrapped in `relayEphemeral`); clients decode it as an ordinary envelope |

`RelayFeature` strings a relay may advertise in `features`:
`"push"` (push gateway wired), `"turn"` (`iceServers` include TURN),
`"cursor"` (`relayFetch` honors cursors), `"block"` (`relayBlock`/`relayUnblock`
honored), `"ephemeral"` (`relayEphemeral` honored), `"preview"` (push hook
forwards sealed previews), `"identity"` (relay signs its challenge). The current
relay's `buildWelcome()` always includes `"pagination"`, `"cursor"`, `"block"`,
`"ephemeral"`; adds `"push"` + `"preview"` when a push gateway URL is
configured; adds `"identity"` when a signing identity is loaded; adds `"turn"`
(with credentials) when `RELAY_TURN_SECRET` and a `RELAY_PUBLIC_URL` host exist.
ICE servers are generated only when the public URL has a host: `stun:<host>:3478`
always, plus `turn:<host>:3478?transport=udp` and `?transport=tcp` with
time-limited TURN REST credentials (draft-uberti-behave-turn-rest-00,
`RELAY_TURN_TTL_SECONDS` default 600).

Error handling: a client that gets a connection-level `relayError` (`auth` or
`pow`, no `ref`) treats the handshake as failed before the socket closes;
errors with `ref` map to one outgoing envelope — retryable (`rate`, `quota`)
goes back to the outbox after `retryAfterMs`, others mark the message failed.
Old clients that do not know a relay frame ignore it.

### 7.4 Authentication summary

- Envelope frames received pre-auth are treated as the signed hello; any
  non-hello or bad hello fails with `relayError` `auth` and closes.
- Post-auth, a second `hello` gets `relayError` `already-authed` (connection
  stays open).
- Control frames require authentication (`relayError` `auth` if not).
- Server-to-client-only control frames sent by a client get
  `relayError` `unsupported-type`.
- The relay authenticates the WebSocket sender by the bundle in `sender` and
  verifies the signature; for routed envelopes it also checks the signature
  independently (§7.5).

### 7.5 Routing and store-first delivery

Routed envelope types via the relay: `msg`, `chunk`, `endpoints`, `call`,
`receipt`. `typing` must be sent as `relayEphemeral` (a stored typing envelope
gets `unsupported-type`). A legacy `fetch` envelope triggers the legacy full
inbox stream (§7.6); a bare `ack` envelope (no `to`, non-empty `id`) deletes
that inbox row; a routed ack (with `to`) gets `unsupported-type`. Unknown
envelope types get `unsupported-type` (not stored).

`route()` order for a routed envelope (PLAN-v5 §4.2/§5):

1. **Per-identity message bucket** (capacity `RELAY_IDENTITY_MESSAGE_BURST` =
   60, refill `RELAY_IDENTITY_MESSAGE_REFILL_PER_SEC` = 20/s); rejection:
   `relayError` `rate`, `ref`, `retryAfterMs: 2000`, detail
   `"identity message bucket empty"`.
2. **Per-IP backstop bucket** (60 messages/min); rejection: `rate`, `ref`,
   `retryAfterMs: 5000`.
3. **Signature verification** against the bundle in `sender`; failure:
   `bad-sig`, `ref`.
4. **Daily message cap** (`RELAY_DAILY_MESSAGE_LIMIT`, 5000 per UTC day; only
   registered identities are counted); rejection: `rate`, `ref`, detail
   `"daily message limit reached"`. (Registration is implicit on hello, so the
   counter record exists.)
5. **Recipient bundle** parsed from `to`; malformed: `bad-recipient`, `ref`.
6. **Recipient blocklist** (`relayBlock`): if the recipient blocked this
   sender, the relay **accepts-and-drops** — sends `relayReceived{id}` to the
   sender, stores nothing, pushes nothing. The blocked sender sees the same
   durable confirmation as anyone else (unobservability).
7. **Commit to the recipient's inbox first** (`InboxStore.enqueue`):
   - TTL: `.call` envelopes use `RELAY_CALL_TTL_SECONDS` (120 s default,
     "a late call is only ever a stale ring"); all others use
     `RELAY_TTL_DAYS` (7 days default).
   - **Dedupe** by unique `(recipient, envelope_id)` with `INSERT OR IGNORE`:
     retries of the same envelope insert nothing and return `inserted = false`
     (still acked with `relayReceived`; push coalescing is not forced, and a
     live recipient still receives the frame).
   - **Inbox cap** `RELAY_MAX_INBOX` (500): under `reject-new` (default) the
     new envelope fails with `relayError` `quota`, `ref`, `retryAfterMs: 60000`,
     detail `"recipient inbox full"`; under `drop-oldest`
     (`RELAY_INBOX_EVICTION=drop-oldest`) the relay deletes the oldest queued
     row(s) to make room so new mail always lands.
   - **Storage watermark**: if free space is below `RELAY_MIN_FREE_BYTES`
     (1 GiB default) the enqueue fails with `quota`, `ref`,
     `retryAfterMs: 120000`, detail `"relay storage is full"`. Other enqueue
     faults get `bad-envelope`.
8. **Confirm durability**: send `relayReceived{id}` to the sender. This is what
   flips the sender's bubble to "sent".
9. **Live push**: if the recipient has a live session, send the raw envelope
   bytes. On a write failure the envelope is already stored.
10. **Push-on-absence**: if nothing was delivered live, fire a
    **coalesced** push (`maybePush`): fires only when the envelope was newly
    inserted and either the recipient's inbox depth is ≤ 1 or
    `RELAY_PUSH_COALESCE_SECONDS` (5 s) has elapsed since the last push for
    that recipient. Kind is `voip` for `.call`, `alert` otherwise; the push
    hook carries the sender's sealed `preview` (`Envelope.push`) and `conv`
    (`Envelope.conv`).
11. **Push-on-disconnect**: when a recipient's last live socket closes and the
    inbox is non-empty, the relay pushes again (`notifyOffline` with no
    preview/conv context); kind is `voip` if an un-expired `.call` envelope is
    queued, else `alert`.

The relay stores each envelope as JSON (the decoded envelope re-encoded
canonically) and never decrypts it. Envelopes stay queued until acked (§7.6).

### 7.6 Fetch, cursor pagination, acks

- `relayFetch{limit, cursor}` is the current pull:
  - Rate-limited per identity by the fetch bucket
    (`RELAY_IDENTITY_FETCH_PER_MINUTE`, 600/min); rejection: `rate`,
    `retryAfterMs: 5000`.
  - Rows selected: un-expired rows with `seq > afterSeq` ordered by `seq`
    (arrival order), up to `limit`. `seq` is the inbox table's
    `INTEGER PRIMARY KEY AUTOINCREMENT` (the row's rowid); **`cursor =
    "c:<seq>"` of the last returned row** (an opaque token; `decodeCursor`
    treats anything else or nil as 0). Corrupt rows are deleted on sight.
  - The relay streams each envelope frame (`encoded()`), then sends
    `relayFetched{remaining, cursor}`. `remaining` = count of un-expired rows
    still queued after the last returned `seq`; `cursor` = `"c:<lastSeq>"` iff
    `remaining > 0`, else nil. `limit <= 0` streams all rows and reports
    `remaining = 0`.
  - **Envelopes remain queued until acked.** A fetch is not a delivery
    confirmation; a client that fetches a page and crashes re-fetches it (or
    resumes after the cursor). Clients drive paging themselves: on a non-nil
    `cursor` they fetch the next page; on `cursor == nil` with `remaining > 0`
    they re-ask shortly (a write raced the page read).
- Legacy `fetch` envelope: streams **all** queued envelopes verbatim, then a
  sentinel `Envelope(type: .fetch, body: "done")`; envelopes stay queued until
  acked.
- Acks:
  - `relayAck{ids:[…]}` deletes those envelope rows for the authenticated
    recipient (`DELETE … WHERE recipient = ? AND envelope_id IN (…)`, in
    chunks of 500).
  - A bare `ack` **envelope** (`to == nil`, non-empty `id`) deletes that one
    row for the authenticated recipient.
  - The app sends `relayAck` after persisting, coalescing: at 50 ids
    immediately, otherwise after a 150 ms window.
- Redelivery after reconnect/lost ack is expected; clients dedupe by envelope
  `id` and by `seq` (§9).

### 7.7 Blocklist and bans

Two separate relay-side lists (`BlocklistStore`, rows in SQLite, cached in
memory):

- **Blocks** — recipient-controlled, via `relayBlock` / `relayUnblock` frames.
  A block is `(recipient routing ID → sender routing ID)`. Blocking adds rows
  and immediately **purges queued mail from those senders** for that recipient
  (freeing inbox slots). A blocked sender's routed envelopes are
  accept-and-dropped: the sender still gets `relayReceived{id}`, but nothing is
  stored or pushed. Blocked senders remain able to connect and message other
  people; a block is not a ban. Live typing from a blocked sender is dropped
  (§7.8). Ids must be 64-lowercase-hex routing IDs; at most 500 per frame.
- **Bans** — operator-controlled, via `/admin/ban` / `/admin/unban`. A ban is
  per routing ID. A banned identity is refused at the WS hello (`relayError`
  `auth`, detail `"banned"`, socket closed), gets 403 at `/register`, and is
  refused at blob upload; `/admin/ban` also disconnects live sessions for that
  identity. Unban re-opens all of those. Ban rows store `(routingID, reason,
  createdAt)`.

### 7.8 Ephemeral frames (typing)

`relayEphemeral{to, data}` is checked then forwarded **live only**:

1. `data` ≤ `maxEphemeralBytes` (4096) and ≤ `maxMessageBytes`; else
   `too-large`.
2. `data` decodes as an `Envelope` with `type == .typing`, `envelope.to == to`,
   the envelope sender bundle's routing ID == the authenticated sender, and a
   valid signature; recipient bundle decodes. Else `bad-envelope` (with `ref`
   if decodable).
3. Per-identity ephemeral bucket (`RELAY_EPHEMERAL_PER_MINUTE`, 120/min);
   else `rate`, `retryAfterMs: 1000`.
4. If the recipient blocked the sender → dropped silently (metric only).
5. If the recipient has a live session, forward `data` **verbatim** (the raw
   signed typing envelope) to that socket; otherwise drop.

Never stored, never acked, never pushed, never delivered to an offline
recipient, no `relayReceived`.

### 7.9 Limits, quotas, cleanup

Environment-driven (`RelayConfig`; unknown/invalid env values fall back to
defaults so the relay always boots):

| Variable | Default | Meaning |
|---|---|---|
| `RELAY_HOST` / `RELAY_PORT` | `0.0.0.0` / `8080` | listen address/port |
| `RELAY_DATA_DIR` | `/data` | `relay.db`, `blobs/`, `relay-identity.json` |
| `RELAY_MAX_INBOX` | 500 | queued envelopes per identity before eviction policy |
| `RELAY_TTL_DAYS` | 7 | inbox + blob retention |
| `RELAY_CALL_TTL_SECONDS` | 120 | `.call` envelope deliverability |
| `RELAY_INBOX_EVICTION` | `reject-new` | or `drop-oldest` (§7.5) |
| `RELAY_MAX_MESSAGE_BYTES` | 1,048,576 | max WS frame (one JSON envelope) |
| `RELAY_MAX_BLOB_BYTES` | 26,214,400 (25 MiB) | max single blob |
| `RELAY_MAX_BLOB_BYTES_PER_IDENTITY` | 268,435,456 (256 MiB) | stored blob bytes per uploader identity (overwrite by same owner frees old bytes first) |
| `RELAY_MIN_FREE_BYTES` | 1,073,741,824 (1 GiB) | free-space watermark: refuse inbox enqueue, blob upload, and report not-ready below it |
| `RELAY_BLOB_DELETE_AFTER_FETCH_SECONDS` | 3600 | delete a blob this long after first download; 0 = keep until TTL |
| `RELAY_DAILY_MESSAGE_LIMIT` | 5000 | per-identity routed messages per UTC day |
| `RELAY_PUSH_GATEWAY_URL` | unset | push hook base URL; unset = no push |
| `RELAY_PUSH_SHARED_SECRET` | unset | `X-Shared-Secret` on relay → gateway `/push` |
| `RELAY_PUSH_REGISTER_SECRET` | unset | secret on relay → gateway `/register` (same value as gateway `GATEWAY_SHARED_SECRET`) |
| `RELAY_PUBLIC_URL` | unset | public relay URL advertised in push payloads; host drives STUN/TURN ICE URLs |
| `RELAY_TURN_SECRET` / `RELAY_TURN_TTL_SECONDS` | unset / 600 | coturn REST credential secret / lifetime |
| `RELAY_HEARTBEAT_INTERVAL_SECONDS` | 30 | server WS ping cadence (0 disables) |
| `RELAY_AUTH_TIMEOUT_SECONDS` | 10 | pre-auth socket deadline (0 disables) |
| `RELAY_POW_DIFFICULTY` | 0 | required leading-zero bits on hello PoW (0 disables; keeps old clients working) |
| `RELAY_IDENTITY_KEY` | unset | base64 raw P-256 signing key for relay identity; unset = generated/persisted |
| `RELAY_IDENTITY_MESSAGE_BURST` / `RELAY_IDENTITY_MESSAGE_REFILL_PER_SEC` | 60 / 20 | per-identity message token bucket |
| `RELAY_IDENTITY_FETCH_PER_MINUTE` | 600 | per-identity fetch bucket |
| `RELAY_EPHEMERAL_PER_MINUTE` | 120 | per-identity ephemeral bucket |
| `RELAY_PUSH_COALESCE_SECONDS` | 5 | min seconds between push wake-ups per recipient |
| `RELAY_TRUSTED_PROXIES` | empty | extra trusted XFF proxy IP prefixes (loopback/private always trusted) |
| `RELAY_ADMIN_TOKEN` | unset | enables `/admin/*` and `/metrics` via `X-Admin-Token` |
| `RELAY_METRICS_PUBLIC` | off | `1`/`true` serves `/metrics` without the admin token |

Code defaults (not env-tunable in v1): per-IP buckets — register 10/min, blob
GET/PUT 60/min, routed WS messages 60/min (as the coarse backstop after the
per-identity message bucket); max ephemeral payload 4096 bytes; max
block/unblock ids 500; cleanup sweep interval 600 s. The periodic cleanup
(`CleanupJob` / `runCleanup`) purges expired inbox rows, blobs, flushes
registration daily counters, and prunes idle rate-limit buckets. Readiness
(`/ready`) requires the SQLite database to accept a write and free space ≥
`RELAY_MIN_FREE_BYTES`.

### 7.10 Relay identity and signing

`RelayIdentity.load(dataDir:configuredKey:)`:

- If `RELAY_IDENTITY_KEY` is set, it is treated as a base64 raw P-256 signing
  private key and used directly (a fresh agreement key is generated so the
  bundle shape is complete; only the signing half is used on the wire). A
  malformed key logs an error and leaves the relay unsigned.
- Otherwise the relay loads `<dataDir>/relay-identity.json` (stored signing +
  agreement raw keys, base64) or generates a new P-256 signing + agreement
  pair and persists it atomically with POSIX mode `0600`.
- Losing the key file / changing `RELAY_IDENTITY_KEY` changes the relay's
  bundle: clients pinned to the old key refuse to connect until the user
  resets the pin (Settings → Relay). A relay that cannot load an identity signs
  no challenges (`signedChallenge: false` in `/admin/stats`, no `identity`
  feature) — clients with a pin refuse it as `unsignedWithPin`.
- Only the signing key is used on the wire: the relay signs its `hello`
  challenge (§7.2); the relay does not seal or open payloads.

## 8. Direct-transport handshake

Direct links are WebSocket over TLS to a peer's listener (default TCP **47474**;
Bonjour `_chat._tcp` in LAN mode — see [network-modes.md](network-modes.md)).
`WSDialer` connects to `wss://<host>:<port>/ws` with a dedicated URLSession
delegate that pins the leaf certificate's SPKI SHA-256 to the contact's
fingerprint and ignores hostname; a WebSocket ping round-trip proves the link
came up before any envelope is consumed. The listener is an `NWListener` with
the identity's TLS certificate (self-signed, key = identity signing key) and
WebSocket framing; Bonjour TXT carries `fp` = fingerprint hex, service name
`<alias>~<fp-prefix>`.

1. **Dial** — the endpoint dialer tries the last-good endpoint first (short
   timeout), then races the remaining candidates; the first live transport wins
   (`DialerPlan` in `MeshCore/Sources/MeshCore/Dialer.swift`, 3 s first
   timeout, 8 s race timeout).
2. **TLS with SPKI pinning** — the dialer requires the leaf cert's SPKI DER
   SHA-256 to equal the pinned contact fingerprint. Pinning is
   hostname-**independent** (IPs and 100.x addresses dial fine); there is no
   WebPKI check to fail. The tunnel was never the security boundary — identity is
   the pinned cert key (PLAN §1/§2).
3. **Mutual hello handshake** (`PeerSession`):
   - **Dialer → listener**: an **unsigned** `hello` with `sender` = dialer
     bundle, `body` = `nonceA` (32 random bytes as 64 hex characters).
   - **Listener → dialer**: a **signed** `hello` with `sender` = listener bundle,
     `body` = `"<nonceA>|<nonceB>"` (pipe-separated UTF-8; `nonceB` fresh
     32-byte hex). The dialer checks the first part equals `nonceA`, verifies
     the signature against the bundle in `sender`, and requires the bundle's
     fingerprint to equal its pinned expected fingerprint.
   - **Dialer → listener**: a **signed** `hello` with `body` = `nonceB`. The
     listener verifies the signature and (when it has a pin) the fingerprint
     equals it; the app then resolves the sender routing ID against its
     contacts (a valid-but-unknown identity reaches the message-request path
     for a first `.msg`, §18). Undecodable leading frames (WS ping artefacts)
     are skipped up to a bound during handshake.
4. **Conversation** — all envelope types may flow; `ack` / `receipt` / `typing`
   are useful only on a live link (typing can also go over the relay as an
   ephemeral frame, §7.8). Where a mesh tunnel exists, direct traffic
   additionally rides the tunnel's WireGuard encryption; on bare LAN, pinned
   TLS + E2E is the security. Same code path either way.
5. **Direct ack** — the receiver sends `Envelope(type: .ack, id: <acked id>)`
   after committing a delivered envelope. It carries **no `sender`, `sig`,
   `to`, `conv`, or `body`** and is **unsigned by design**: an ack is only
   useful to the sender over a link whose both ends the pinned handshake
   already authenticated, and "I persisted your envelope" reveals nothing
   else. Receivers handle `.ack` **before** the signature gate. The sender
   treats a received ack as "sent" (marks the message, clears the outbox) and
   waits up to **8 s** (`directAckTimeout`) for it before falling back to the
   relay path.
6. **Direct chunks** — attachments on a live direct link ride `.chunk`
   envelopes (§10) right behind the sealed `attachment-meta` announcement;
   chunk envelopes are signed, carry `to`/`conv`/`sender`, have **no `seq`**
   and are acked with a direct `.ack` after being added to the assembly
   buffer. There is no relay blob in that path.

## 9. Sequencing, dedupe, gap detection

- Senders allocate `seq` monotonically per (conversation, sender) — gap-free
  (`SeqAllocator`), persisted with the message log. Every `msg` allocates one:
  `text`, `attachment-meta`, and control payloads (`reaction`, `delete`,
  `edit`, `disappear`, `identity-handoff`, `group-info`) all consume `seq` and
  a ratchet step. `endpoints`, `receipt`, `call`, and `chunk` carry **no
  `seq`** and never advance the message ratchet.
- Receivers classify each incoming conversational `msg` against the highest
  contiguous `seq` seen for (conversation, sender):

| Incoming seq vs watermark | Classification | Client action |
|---|---|---|
| `== watermark + 1` | `ok` | decrypt/render, advance watermark |
| `<= watermark` | `duplicate` | drop (dedupe by `id` too — relays may redeliver) |
| `> watermark + 1` | `gap(expected, got)` | stash skipped chain keys, decrypt with derived key; watermark advances only across settled positions |

- **Gap handling** (PLAN-v5 §6.3): skipped chain keys are stashed per
  conversation (persisted `gap_chain`, capped at 64; highest seqs kept) so a
  late message inside a short gap still decrypts. A message that will not
  decrypt is retried with re-fetch delays (2 s, 5 s, 15 s, 60 s; up to 5
  attempts); after the last attempt the position is recorded as a visible gap,
  settled, and the envelope is acked so it stops being redelivered.
- `id` dedupe is checked first for stored messages (relays may redeliver).
  Control payloads have no message row of their own; a replay of one is inert
  because its `seq` is at or below the watermark.
- `chunk` envelopes do **not** consume `seq`; they are direct-path envelopes
  that carry `blobID`/`index`/`total` in the body and are acknowledged
  individually (§10).

## 10. Chunking and attachments

- Attachment bytes are **client-side-encrypted** before chunking/upload, with a
  random per-attachment AES-256 content key (§6.5); relays and blob stores
  only ever hold ciphertext.
- Chunk size: **256 KiB** ciphertext per chunk (`ChatProtocol.chunkSize`) before
  base64.
- Direct-path wire form: `chunk` envelope with `to`, `conv`, `sender`, signed,
  **no `seq`**, `body` = `BlobChunk` JSON:
  `{"blobID": "<uuid>", "data": "<b64>", "index": n, "total": t}`. The
  recipient's `ChunkRegistry`/`BlobAssembler` requires every index `0..<total`
  exactly once, assembles in order, checks the assembled bytes' SHA-256 against
  `attachment-meta.sha256` (hash of the *encrypted* blob), then decrypts with
  the content key from the announcement; mismatch fails the attachment.
- Relay path: sender uploads the whole encrypted blob to the **recipient's**
  relay (`PUT /blob/:id`; `id` = client-generated lowercase UUID; auth headers
  v2 signed headers `X-Chat-Sender`/`X-Chat-Recipient`/`X-Chat-Content-SHA256`
  + `X-Chat-Sig` (§21.9); cutoff at `RELAY_MAX_BLOB_BYTES`, default 25 MiB),
  then sends the `attachment-meta`
  announcement. The recipient downloads from its home relay
  (`GET /blob/:id`, streamed) and verifies the SHA-256 before decrypting.
- Choice of path (`MessageService.sendAttachment`): if a direct session exists
  (or can be dialed) and the announcement is acked over the direct link and
  every chunk is written, chunks ride the direct link and no relay blob is
  used; otherwise the relay path runs (upload first so the announcement never
  arrives before the blob exists). If the direct chunk stream fails after the
  announcement, the sender falls back to uploading the blob to the relay.
- Blob TTL follows the relay's `RELAY_TTL_DAYS` (7 default) and
  `RELAY_BLOB_DELETE_AFTER_FETCH_SECONDS` (3600 default: delete one hour after
  first download); per-identity quota `RELAY_MAX_BLOB_BYTES_PER_IDENTITY`
  (256 MiB default) and the free-space watermark apply. Downloads record first
  fetch time / count in the blob table.

## 11. Endpoint updates (address churn)

Mesh IPs change on re-joins and new networks. Peers re-publish endpoints
without re-scanning QRs:

1. `publishEndpoints` composes `InnerPayload(kind: "endpoint-update")` with the
   fresh `[{kind, host, port}]` list and seals it per contact under the **static
   context `endpoints/<myRoutingID>`** at the session root (`initialChainKey`),
   **not** the message ratchet.
2. The sealed payload rides an `endpoints` envelope (addressed, **signed**, no
   `seq` and no ratchet position) delivered direct-first or through the
   contact's relay inbox.
3. The receiver verifies the envelope signature against the known contact, opens
   the body with the static `endpoints/<senderRoutingID>` session, and merges
   the received endpoints into its stored list (`updateEndpoints(replace:
   false)`); the dialer's last-good cache resets accordingly. Endpoint updates
   send no receipt and are not retried beyond normal outbox semantics; an
   undecryptable endpoint update is dropped (nothing will change the static
   context).

Spoofing is structural: the update is signed by the contact's identity key and
sealed to the recipient's agreement key, so neither a relay nor an off-path
peer can inject endpoints for someone else ([threat-model.md](threat-model.md)).

## 12. Contact card v2 and QR format

Contact cards bootstrap identity, transport-independently (PLAN §2): the
exchange works identically whether the peers will ever meet on Tailscale,
NetBird, plain WireGuard, or LAN only. Endpoints are *connection hints*, not
identity.

| Field | Type | Notes |
|---|---|---|
| `v` | int | card format version, `2` |
| `pub` | b64 | identity bundle (`{"a","s"}` JSON, base64) |
| `alias` | string | display name, 1–64 chars, cosmetic |
| `relay` | string | preferred relay URL (`http(s)://…`) |
| `endpoints` | array | `{kind, host, port}` hints in owner-preference order; `kind` ∈ `tailnet` / `netbird` / `wireguard` / `lan` / `public` ([network-modes.md](network-modes.md)) |
| `tsInvite` | string | optional Tailscale node-share invite link |
| `caps` | array | optional protocol capabilities (`Capability` strings, §6.3); absent on older cards ⇒ v1-only |
| `bio` | string | optional short profile bio (≤140 chars); cosmetic, also updated live via `profile` payloads |
| `relays` | array | optional relay failover list (`http(s)://…`, primary first). `relay` stays the primary for older builds; senders try each relay on the card in order before giving up, and the owner's device connects/pulls from every relay on its own card. |

```json
{
  "alias": "Alice",
  "caps": ["aad-1", "rich-1", "handoff-1", "groups-1"],
  "endpoints": [
    {"host": "alice-chat.tail-scale.ts.net", "kind": "tailnet", "port": 47474},
    {"host": "192.168.1.24", "kind": "lan", "port": 47474}
  ],
  "pub": "eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9",
  "relay": "https://chat.example.com",
  "tsInvite": "https://login.tailscale.com/admin/invite/…",
  "v": 2
}
```

QR payload: `meshage://card?d=<base64url(json)>` — base64url of the card JSON,
padding stripped (`+`→`-`, `/`→`_`). The scanner (`CardCodec.parse`) also
accepts a bare base64url/base64/JSON payload and `http(s)` short-link URLs
(fetched and parsed). Whichever way the card arrives, the recipient pins the
`pub` fingerprint for TLS and knows the recipient key — nothing about identity
depends on the transport that delivered it.

## 13. Envelope and frame examples

Canonical key order shown (`sortedKeys`); long base64 truncated. `sender`/`to`
values are base64 bundles (`{"a":…,"s":…}` JSON). Message/endpoint/receipt
bodies are raw ratchet wire bodies (`nonce‖ct‖tag` or
`"MSG2"‖nonce‖ct‖tag`) base64-encoded by the JSON codec; `.call` bodies are
base64 of `SealedBody.base64` UTF-8 bytes.

**hello — signed relay challenge (relay → client; body = b64 of 64-char hex
text):**

```json
{"body":"YTFkMmMzZDQ2ZjU4YTBiMWMyZDNlNGY1YTZiN2M4ZDllMGYxYTJiM2M0ZDVlNmY3YThiOWMwZDFlMmYzYTRiNQ==", "id":"F1E2D3C4-0000-4000-8000-000000000001", "pow":20, "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "sig":"MEUCIQCb9…", "type":"hello", "v":1}
```

**hello — signed client registration (client → relay; direct socket uses its own
mutual hello, §8):**

```json
{"body":"YTFkMmMzZDQ2ZjU4YTBiMWMyZDNlNGY1YTZiN2M4ZDllMGYxYTJiM2M0ZDVlNmY3YThiOWMwZDFlMmYzYTRiNQ==", "id":"F1E2D3C4-0000-4000-8000-000000000002", "powNonce":"AAAAAAAAAAE=", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "sig":"MEUCIQ…", "type":"hello", "v":1}
```

**msg (with optional unsigned `push` preview):**

```json
{"body":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKiss…", "conv":"3fa85f64-5717-4562-b3fc-2c963f66afa6", "id":"C2A10E9B-0000-4000-8000-000000000003", "push":"eyJjdCI6IkJBU0U2NC4uLiIsImVuYyI6IkJBU0U2NC4uLiJ9", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "seq":12, "sig":"MEQCIGm3…", "to":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "ts":1763769600000, "type":"msg", "v":1}
```

**ack (direct only, unsigned; `id` = acknowledged envelope id):**

```json
{"id":"C2A10E9B-0000-4000-8000-000000000003", "type":"ack", "v":1}
```

**receipt (sealed, static `receipts/<sender>` context, no `seq`):**

```json
{"body":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKiss…", "conv":"3fa85f64-5717-4562-b3fc-2c963f66afa6", "id":"6B4C1D2E-0000-4000-8000-000000000004", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "sig":"MEUCIQDx…", "to":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "ts":1763769602000, "type":"receipt", "v":1}
```

**typing (direct envelope, no body, no seq):**

```json
{"conv":"3fa85f64-5717-4562-b3fc-2c963f66afa6", "id":"9A8B7C6D-0000-4000-8000-000000000005", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "sig":"MEUCIQCy…", "to":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "type":"typing", "v":1}
```

**chunk (direct path, no seq; `body` = b64 of `BlobChunk` JSON):**

```json
{"body":"eyJibG9iSUQiOiI0YzViYjI4YS0iLCJkYXRhIjoiQkFTRTY0Li4uIiwiaW5kZXgiOjAsInRvdGFsIjozfQ==", "conv":"3fa85f64-5717-4562-b3fc-2c963f66afa6", "id":"77D6E5C4-0000-4000-8000-000000000007", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "sig":"MEUCIQBk…", "to":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "ts":1763769603000, "type":"chunk", "v":1}
```

**endpoints (sealed under static `endpoints/<sender>` context, no seq):**

```json
{"body":"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKiss…", "conv":"3fa85f64-5717-4562-b3fc-2c963f66afa6", "id":"5E4D3C2B-0000-4000-8000-000000000008", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "sig":"MEUCIQF2…", "to":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "ts":1763769604000, "type":"endpoints", "v":1}
```

**relay control frames:**

```json
{"relayFetch":{"cursor":"c:41","limit":100}}
{"relayFetched":{"cursor":"c:141","remaining":20}}
{"relayAck":{"ids":["C2A10E9B-0000-4000-8000-000000000003"]}}
{"relayReceived":"C2A10E9B-0000-4000-8000-000000000003"}
{"relayBlock":{"ids":["<64 hex sender routing ID>"]}}
{"relayEphemeral":{"data":"<b64 signed typing envelope>","to":"<recipient bundle b64>"}}
{"relayPushToken":{"kind":"alert","token":"<hex device token>"}}
{"relayPing":1}
{"relayPong":1}
{"relayError":"rate","detail":"per-IP backstop","ref":"C2A10E9B-0000-4000-8000-000000000003","retryAfterMs":5000}
{"relayNotify":{"pending":3}}
```

**relayWelcome:**

```json
{"relayWelcome":{"features":["pagination","cursor","block","ephemeral","push","preview","identity"],"heartbeatIntervalMs":30000,"iceServers":[{"urls":["stun:relay.example.com:3478"]}],"serverTimeMs":1763769600000}}
```

For reference, decrypted `InnerPayload` examples:

```json
{"kind":"text","replyTo":"6B4C1D2E-0000-4000-8000-000000000004","text":"see you at 6"}
{"attachment":{"blobID":"4c5bb28a-…","durationMs":4200,"key":"<b64 32-byte key>","mimeType":"image/jpeg","name":"photo.jpg","sha256":"<hex>","size":123456},"kind":"attachment-meta","replyTo":"…","text":"caption"}
{"kind":"receipt","receipt":{"messageID":"C2A10E9B-…","messageIDs":["6B4C1D2E-…"],"state":"read"}}
{"kind":"reaction","reaction":{"emoji":"👍","messageID":"C2A10E9B-…"}}
{"edit":{"messageID":"C2A10E9B-…","text":"new text"},"kind":"edit"}
{"delete":{"messageID":"C2A10E9B-…"},"kind":"delete"}
{"disappear":{"seconds":3600},"kind":"disappear"}
{"handoff":{"pub":"<successor bundle b64>"},"kind":"identity-handoff"}
{"endpoints":[{"host":"alice-chat.tail-scale.ts.net","kind":"tailnet","port":47474}],"kind":"endpoint-update"}
```

## 14. Push path (relay → gateway → APNs → NSE)

Not an envelope type — an HTTP side channel with an optional sealed preview
(PLAN §8, PLAN-v5 §6.4/§5.5):

| Endpoint | Caller | Auth | Purpose |
|---|---|---|---|
| relay → gateway `POST /push` | relay | `X-Shared-Secret` = `RELAY_PUSH_SHARED_SECRET` (when set) | `{"routingID","relayURL","kind","preview"?,"conv"?}` — "mail is waiting"; `kind` `"alert"` or `"voip"`; `preview` is the sender's sealed `Envelope.push`, opaque to relay/gateway/APNs |
| app → relay `relayPushToken` → gateway `POST /register` | relay | `X-Shared-Secret` = `RELAY_PUSH_REGISTER_SECRET` (gateway `GATEWAY_SHARED_SECRET`) | bind routing fingerprint → device token for the **authenticated** identity; body `{"routingID","token","kind"}` |
| gateway `POST /register` | app (legacy direct path) | `GATEWAY_SHARED_SECRET` when set | same binding without a relay socket (`kind` optional, default alert) |
| gateway `GET /health` | ops | — | liveness: `{"ok":true,"version":1}` |

Gateway behavior: per-IP token buckets (`GATEWAY_PUSH_RATE_PER_MIN` 600,
`GATEWAY_REGISTER_RATE_PER_MIN` 120; 429 when spent); token registry keyed by
routing ID and kind (`alert` / `voip`) with a 60-day TTL prune; `/push` drops a
preview longer than 3000 bytes or a `conv` longer than 256 bytes, always drops
previews for `voip`, then sends to every token of that kind and prunes tokens
APNs reports dead (410 Unregistered / 400 BadDeviceToken). The preview is never
opened or logged.

APNs payloads (`PushPayloads`):

- **Content-free alert** (no preview): `aps.alert` = title `"New message"`, body
  `"Open to fetch"`, default sound, `content-available: 1`; `apns-collapse-id`
  = recipient routing ID; immediate expiration/priority.
- **Alert with sealed preview**: `mutable-content: 1`, fallback `aps.alert`
  title `"Meshage"` / body `"New message"`, default sound,
  `content-available: 1`, root `preview` = the sealed `Envelope.push` string
  and optional root `conv`; same collapse/expiry headers. The Notification Service Extension
  (`app/NSE/`) reads `userInfo["preview"]`, opens it with the recipient's
  agreement key (§14.1) and replaces the notification title/body with
  `PushPreview.title`/`body`, setting `conv`/threadIdentifier from
  `preview.conv` (the sender's routing ID — the receiver's key for this
  thread). If the sender opted out (`push.previews = "0"`), the preview is
  missing or cannot be opened, the content-free fallback stands. The extension
  never opens the message database or derives a ratchet key.
- **VoIP** (incoming call): PushKit `voip` push, sound only, optional root
  `conv`, no alert, no badge, no collapse id, immediate expiration. The woken
  app fetches its relay inbox, decrypts the signed `call` offer (which carries
  the sender's DTLS fingerprint, §16) and reports the call to CallKit.

Self-hosters without a gateway (`RELAY_PUSH_GATEWAY_URL` unset) get delivery on
app-open only (documented tradeoff, [self-host-guide.md](self-host-guide.md)).

### 14.1 Preview key sharing

The Notification Service Extension needs the identity's agreement key. The app
writes it to two places (same content, `PreviewKeyMaterial{secureEnclave,data}`):
the Keychain in a shared access group (`MeshageKeychainGroup` entitlement on
both targets; item accessible after first unlock, this device only), and a
protected file `preview-key.json` in App Group `group.app.meshage` (atomic
write, `completeFileProtectionUntilFirstUserAuthentication`, POSIX `0600`).
The keychain is the path on a signed device build; the file is the fallback for
simulator/team-less builds. For a Secure Enclave key the stored blob is the
enclave-bound representation (not raw key material); for a software key it is
the raw bytes, protected by the file/keychain protections above.

Alongside it the app keeps `known-senders.json` in the same App Group container
— the routing ids of the device's contacts, rewritten whenever the contact
list changes. The extension shows a preview only when `PushPreview.isAuthentic`
holds (valid `sender` signature and `conv` = the signer's routing id) AND the
signer is in `known-senders.json`; otherwise the content-free fallback text
stands. A preview from a stranger (a message request) is thus never shown.

## 15. Upgrade paths (explicitly not v1)

| Upgrade | Status | Notes |
|---|---|---|
| **Double Ratchet** (pairwise forward secrecy / post-compromise security) | not built; documented future work (PLAN §6) | Current message layer is a static-ECDH **hash ratchet** (§6.1): chain keys advance one-way, but there is no per-message DH and no out-of-order ratchet; compromise of the static agreement key plus recorded ciphertexts exposes traffic. Ratcheting sessions replace the session derivation transparently to relays. |
| **MLS** (groups) | not built; documented future work (PLAN §6) | `GroupInfoPayload` / `groups-1` codec exists for fan-out groups (membership bundles distributed pairwise), but the app does not implement a group store yet (received `group-info` is currently ignored). MLS is not a v1 dependency. |
| **Multi-device (one identity on several devices)** | not built | Secure Enclave keys are non-exportable; true multi-device needs device-linking keys. **Identity handoff** (§19) instead moves a contact to a new device's identity with a fresh key. |

Any of these ships as a `v` bump or new `InnerPayload` kinds — relays need no
change, since everything above the envelope is opaque to them.

## 16. Call signaling (M6)

1:1 calls only. Signaling rides the same envelope/transport layer as `msg`
(direct-first dialer, relay inbox when offline), with deliberate differences:

- **Envelope type `call`**, body = UTF-8 bytes of `SealedBody.base64` (§6),
  HPKE-sealed in the dedicated context `meshage/<v>/call` — *not* the message
  context. Call signals allocate no `seq` and never touch the hash ratchet.
  The relay sees `type: "call"` like any envelope type and still treats it
  opaquely (signature check, limits, live-or-inbox, push hook), with two
  type-driven differences: the inbox row's TTL is `RELAY_CALL_TTL_SECONDS`
  (120 s default) and the push kind is `voip`. Call signals are acked after
  handling so the inbox does not re-stream stale offers forever.
- **Payload** (`CallSignal`): `callID` (UUID, stable per call), `kind`
  (`offer | answer | ringing | ice | hangup | reject | busy`; unknown kinds
  decode to `.unknown` and are ignored — forward compatible), `media.video`, sender
  `ts` (ms), and for `offer`/`answer`: `sdp` (ICE gathering complete —
  non-trickle v1) plus `dtls` (see below); `ice` carries `candidate`. Offers
  older than 60 s are dropped and logged as missed — an offline peer must not
  ring a stale call. Staleness is judged against relay server time (the
  `relayWelcome.serverTimeMs` offset), not the device clock.
- **Identity-bound media keys**: each side extracts the DTLS-SRTP certificate
  fingerprint of its own SDP and puts it in the *signed* signal (`dtls`);
  the receiver verifies every `a=fingerprint` line of the received SDP
  matches that authenticated value before connecting. A mismatch aborts the
  call. This binds the WebRTC DTLS handshake to the pinned P-256 identity —
  the media-path analogue of SPKI-pinned TLS (§8): relays and TURN see only
  SRTP ciphertext, and an active signaling MITM cannot inject media keys.
- **Delivery**: an open direct session is used without waiting on an ack or a
  fresh dial; otherwise the signal goes to the relay (short wait for a lazily
  created cross-relay client). Signals have no outbox row.
- **Ringing feedback**: when the callee's device starts ringing (the offer
  landed and CallKit reported the incoming call), it sends `kind: ringing`
  back to the caller. The caller flips its status from "Calling…" to
  "Ringing…" once it arrives and starts the ringback tone; no `ringing` ack
  within a few seconds shows a "still waiting for their device" hint (the
  recipient may be offline — the relay queues the offer and pushes when it
  returns). `ringing` is advisory: a caller must not require it (older
  builds never send it), and a lost one only affects the status text.
- **Wake-up**: the relay's push hook fires with kind `voip` for `.call`
  envelopes (§7.5/§14); a live-delivered call envelope that the recipient has
  not acked within `RELAY_CALL_PUSH_FALLBACK_SECONDS` (2.5 s default) also
  triggers a `voip` push — a suspended phone's socket can accept a write that
  the device never reads. The woken app fetches the inbox, decrypts the offer, and
  reports the call to CallKit.
- **Wire compatibility**: clients that predate M6 drop unknown envelope types
  (their receive loops tolerate undecodable frames on the relay path), and
  the envelope `v` stays 1 — no version bump.
- **Upgrade path**: per-frame E2E encryption (`RTCFrameCryptor` with keys
  derived from the pairwise session) can tighten DTLS-SRTP to full frame
  authentication later; the signaling envelope already carries everything
  needed to distribute those keys.

## 17. Sealed receipts (delivery and read state)

Read/delivery receipts are their own routed envelope, sealed E2E:

- **Envelope**: `type: "receipt"`, addressed (`to`), `sender`, optional `conv`,
  `ts`, signed; **no `seq`**. `body` is an `InnerPayload(kind: "receipt")`
  sealed through the static session context
  **`receipts/<sender routingID>`** at `initialChainKey` (v1 layout, no AAD).
  Because it is static-context it never consumes a ratchet position or the
  message watermark; it carries no message payload.
- **Sending**: one receipt can cover many messages
  (`ReceiptPayload.covering(ids, state)`), capped at 500 ids. The app sends:
  - an automatic **delivered** receipt for each incoming `text` or
    `attachment-meta` message after persisting it (`bumpsUnread` kinds only;
    control payloads and endpoint updates do not receipt);
  - one batched **read** receipt when a conversation is marked read, covering
    every incoming message that was still unread; disabled when the
    `receipts.read` setting is `"0"`.
  Delivery is direct-first without waiting for an ack (open session only, no
  fresh dial), otherwise via the contact's relay; over the relay the envelope
  is acked after handling and gets normal relay TTL.
- **Receiving**: try the sealed static context (`receipts/<sender routingID>`,
  `initialChainKey`); if the body does not open, fall back to the **legacy
  unsealed** `ReceiptPayload` JSON body that old direct-only peers sent. Apply
  `delivered`/`read` to every id in `allMessageIDs`.
- A relay sees only an opaque signed `.receipt` envelope: it can observe that
  receipts are flowing and their size/timing, not the state.

## 18. Message requests (unknown senders)

A `.msg` from an identity that is not a contact:

1. The receiver accepts only the opening line (`seq == 1` or no `seq`) and only
   if the body decrypts with the pairwise session derived from the two public
   identity bundles alone: context = sender routing ID, chain =
   `session.initialChainKey`, AAD = `envelope.headerBytes()` (so a bound first
   message works too). Only `text` and `attachment-meta` payloads qualify;
   anything else (wrong seq, undecryptable, other kind) is dropped — and either
   way the relay copy is acked immediately so it is not redelivered on every
   reconnect.
2. A qualifying first message is **staged locally** as a message request
   (envelope bytes, sender bundle, snippet preview) — never stored as a normal
   conversation and no receipt is sent.
3. **Accept** (`acceptRequests`): adds the contact (alias = routing-ID prefix,
   caps nil until demonstrated), then replays every staged envelope through the
   normal receive path (`via: .replay`, already acked to the relay) so ratchet
   position, dedupe, persistence and delivered/read receipts behave exactly as
   for any message. **Decline** forgets the staged requests (the sender learns
   nothing). **Block** declines and sends `relayBlock` for that sender so the
   relay drops future mail at the door.

Consequence: anyone who has your identity bundle (e.g. from a shared card) can
send one sealed first message that your device will decrypt and stage. A sender
sees only `relayReceived` until you accept; after acceptance normal delivered
receipts follow.

## 19. Identity handoff

Moving a contact to a new device's identity without the old key leaving the old
Secure Enclave (PLAN §2):

1. **Before switching**, the old device calls `queueIdentityHandoff(to:
   successor)` for every non-blocked contact conversation: it queues
   `InnerPayload(kind: "identity-handoff", handoff: {pub:
   successor.bundle.base64})` sealed and signed with the **old** identity into
   the outbox (so retries survive the switch — the outbox holds sealed bytes).
   The payload consumes a `seq` and ratchet step like any control payload.
2. **On receipt** (from a known contact; same verify/dedupe/seq path): if the
   successor bundle is valid and its fingerprint is not already a known
   contact, the app rebinds the contact/conversation from the old routing ID to
   the successor, keeps the local history, resets the ratchet and gap stashes,
   and adds a system notice: *"… moved to a new device. Compare safety numbers
   again."* The rebound contact starts **unverified** (`verifiedAt = 0`); the
   safety number changes because the fingerprint changed.
3. **Trust**: the handoff is ordinary TOFU-trust in the old identity — if the
   old key/device is compromised, an attacker can point contacts at their own
   successor key. Contacts must re-verify the new key's safety number out of
   band (60-digit order-independent SHA-256-derived comparison in
   `app/Sources/Core/SafetyNumber.swift`). A malicious relay can delay/drop the
   handoff (messages from the new identity then arrive without a matching
   contact entry) but cannot forge one. Capability string: `handoff-1`.

## 20. Client delivery rules (summary)

These client behaviours shape what the wire looks like:

- **Send** = seal → sign → persist message + sealed outbox bytes in one local
  transaction → **direct-first** (write to a live/dialed direct link and wait
  up to 8 s for its `.ack`) → **relay fallback** (contact's relay: their card's
  `relay`, or our home relay when equal). "Sent" is set only by a peer `.ack`
  on a direct link or `relayReceived` from the relay — never by the socket
  write.
- **Outbox** retries forever with full-jitter capped exponential backoff
  (1–60 s) and **resends identical envelope bytes**; the relay dedupes by
  `(recipient, envelope_id)`. `relayError` with `ref` and a retryable code
  (`rate`, `quota`) reschedules after `retryAfterMs`; non-retryable errors mark
  the message failed for manual retry.
- **Receive** = verify signature → dedupe by id → seq classify (gap stash) →
  decrypt → persist → **then** ack (direct `.ack` or batched `relayAck` after a
  150 ms debounce / 50 ids) and/or send receipts. Unsigned/broken envelopes
  from a relay are acked and dropped; duplicates and stale seqs are dropped
  after ack.
- **Cross-relay routing**: one relay client per distinct relay URL; mail for a
  contact (including call signals and blob uploads) goes to the relay on their
  card, while our home relay carries our inbox, push-token binding, and blob
  downloads. Clients are created lazily and wait briefly for `.connected`.
- **Typing** is throttled (2.5 s) and sent on an open direct link or as a
  `relayEphemeral` frame; the receive side shows it for 4 s.
- **Blocking** is both local (drop/ack incoming, drop direct session) and
  relay-side (`relayBlock`); the sender still sees `relayReceived`.
- **Unread/read state** lives locally; only batched sealed receipts (§17) and
  `ReceiptPayload` update it across devices/peers. Disappearing-message timers
  (§6.2) are local deletion policy set in-band; they do not exist on the
  wire as envelope metadata.

---

## 21. Relay features and hardening (additive, v1)

Everything in this section is additive on envelope protocol v1: old clients
ignore the new fields/frames, and new clients fall back when a relay lacks the
advertised feature string. No envelope `v` bump is required.

### 21.1 Sender binding (relay enforcement)

Every routed envelope (`msg`, `chunk`, `endpoints`, `call`, `receipt`) must
carry `sender` = the identity bundle whose routing ID authenticated this
connection. The relay verifies both the envelope signature and that binding;
mismatch is `relayError` `bad-sig` (`ref` = envelope id) and the envelope is
not stored. Limits, blocklist, shadow-ban, daily cap and status tombstones are
therefore attributed to one authenticated identity (no block/limit evasion by
signing with a second key held by the same client).

### 21.2 Quotas and next-generation inbox accounting

`relayError` `quota` now covers four independent rejections; `detail` names
which one (`"recipient inbox full"`, `"recipient inbox byte quota reached"`,
`"too many unacked envelopes from this sender"`, `"relay storage is full"`):

| Limit | Default | Env |
|---|---|---|
| per-recipient count (`maxInbox`) | 500 | `RELAY_MAX_INBOX` |
| per-recipient queued **bytes** | 50 MiB | `RELAY_MAX_INBOX_BYTES` |
| per-sender unacked count in one inbox | 100 | `RELAY_MAX_PER_SENDER_UNACKED` |
| recipient request-bucket count/bytes/per-sender/TTL | 50 / 5 MiB / 5 / 72 h | `RELAY_REQUEST_*` |

- `RELAY_INBOX_EVICTION=drop-oldest` evicts by nearest expiry first (short-TTL
  `.call` rows before 7-day text rows), then arrival order.
- Idempotent retries while a row is still queued still return
  `relayReceived`. A retry of an envelope that was already acked re-queues it
  (clients dedupe by id); old tombstones are cleared on insert.
- Per-identity overrides (admin `/admin/quotas/{routingID}`) can override a
  recipient's `maxInbox` / `maxInboxBytes` / `maxPerSenderUnacked` and a
  sender's `dailyMessageLimit`.

### 21.3 Unknown-sender gate (`relayAllow` / `relayUnallow`)

Recipients can sync a contact allowlist over the authenticated socket:

```json
{"relayAllow":{"ids":["<64-hex routing ID>", "..."]}}
{"relayUnallow":{"ids":["<64-hex routing ID>"]}}
```

`relayAllow` (even with `"ids":[]`) marks the recipient's list as synced. When
`RELAY_UNKNOWN_SENDER_POLICY=quarantine`, a routed envelope from a sender not
on a synced list is stored in the **request bucket** with the smaller
`RELAY_REQUEST_*` caps and TTL; its `quarantined` flag/status is visible to
the admin inbox inspection endpoint. Recipients that never send `relayAllow`
keep the classic behaviour (`normal`), so old clients are unaffected. Requests
are fetched/acked like other inbox rows; the app stages unknown senders as
message requests as before.

### 21.4 Delivery status query (`relayStatus`)

Relay-side tombstones (`inbox_status`) record `acked`, `expired` and `evicted`
envelope removals for `RELAY_STATUS_RETENTION_DAYS` (default 7). A sender can
ask about envelopes it sent:

```json
{"relayStatus":{"ids":["<envelope id>", "..."]}}
```

Relay answer (max 500 ids per request; fetch bucket applies):

```json
{"relayStatusResult":{"results":[
  {"id":"a","state":"queued","expiresAtMs":1763856000000},
  {"id":"b","state":"acked"},
  {"id":"c","state":"expired","expiresAtMs":1763769600000},
  {"id":"d","state":"evicted"},
  {"id":"e","state":"unknown"}
]}}
```

Only rows whose stored `sender` equals the authenticated identity are
answered; anyone else gets `unknown` (no probing of others' message ids).
`queued` means still in the inbox; `acked` means the recipient confirmed
persistence; `expired` means its TTL elapsed; `evicted` means an eviction or
block/delete policy removed it; `unknown` means no record (never queued here
or beyond tombstone retention).

### 21.5 Batch routing (`relayBatch`)

```json
{"relayBatch":{"envelopes":["<b64 envelope JSON bytes>", "..."]}}
```

Up to 100 signed envelopes in one frame; each item is processed independently
and produces its own `relayReceived` / `relayError` frame (malformed items get
`bad-envelope` with no `ref`). Per-identity message bucket and size caps still
apply per envelope.

### 21.6 Push preferences (`relayPushPrefs`)

```json
{"relayPushPrefs":{"alertPush":true,"mutedConversations":["<conv uuid>"]}}
```

Recipient-controlled alert suppression: mail still stores/fetches/notifies
via `relayNotify`; only gateway alert wake-ups are skipped for muted
conversations (or all alerts when `alertPush` is false). VoIP pushes for
`.call` envelopes are never suppressed by this frame.

### 21.7 Signed abuse reports (`relayReport`)

```json
{"relayReport":{"accused":"<64-hex routing ID>","messageIDs":["..."],"reason":"spam"}}
{"relayReportAck":{"id":"<report uuid>"}}
```

Rate-limited per reporter (`RELAY_REPORTS_PER_HOUR`, default 30). Reports are
stored (reporter, accused, message ids, reason, status `open`) for operator
review through `GET /admin/reports` and `POST /admin/reports/{id}/resolve`.
The relay cannot read reported message content (E2E); it records only the
authenticated reporter, accused routing ID and opaque ids.

### 21.8 Operator bans: temporary and shadow

- `/admin/ban` accepts optional `"durationSeconds"`; `bans` rows carry
  `expires_at`, are ignored after expiry and are swept by cleanup. Active bans
  still refuse hello (`auth` / `banned`) and `/register` (checked **before**
  registration is written).
- `/admin/shadow-ban` adds an accept-and-drop identity: routed envelopes are
  confirmed with `relayReceived` (socket stays open, no error) but nothing is
  stored, pushed or delivered. `/admin/shadow-unban` lifts it. Useful for
  spammers who would otherwise mint a new identity on seeing `banned`.

### 21.9 Blob store v2 (content-bound uploads, authenticated downloads, resume)

Blob bytes stay client-encrypted; only transport authorization changed.

**Upload headers** (`PUT /blob/:id`):
`X-Chat-Sender` (uploader bundle b64), `X-Chat-Recipient` (recipient bundle
b64), `X-Chat-Content-SHA256` (lowercase hex of the ciphertext), optional
`X-Chat-TTL` (seconds, capped at `RELAY_TTL_DAYS`) and `X-Chat-One-Shot`
(`1`), plus `X-Chat-Sig`. Single-shot signature string:

```
PUT:<id>:<sha256>:<recipientRoutingID>:<ttlSeconds-or-0>:<oneShot 0|1>
```

The relay streams the body while hashing it and rejects a mismatch with 400,
so captured upload headers cannot overwrite a blob with different bytes. Each
blob records uploader (`owner`), `recipient`, ciphertext SHA-256, optional
per-blob `expires_at`, and one-shot flag.

**Resumable uploads** add `X-Chat-Offset`, `X-Chat-Upload-Total` and
`X-Chat-Upload-Complete` (all three required together) with signature:

```
PUTR:<id>:<sha256>:<recipientRoutingID>:<ttlSeconds-or-0>:<oneShot 0|1>:<offset>:<total>:<complete 0|1>
```

- Staged chunks append to `<dataDir>/blobs/<id>.upload`; an offset mismatch is
  `409 Conflict` with the server's expected byte count in the reason.
- Intermediate chunks return `202 Accepted` with header
  `X-Chat-Upload-Offset: <new offset>`.
- `GET /blob/:id/upload` (signed `UPLOAD-STATUS:<id>`) returns
  `{"offset": n}` so a client can resume after a disconnect.
- Final chunk requires exact total and whole-file SHA-256 match, then adopts
  the staged file as `201 Created`.
- A premature `X-Chat-Upload-Complete` is rejected before mutating the staged
  file.

**Authenticated download**: `GET /blob/:id` requires `X-Chat-Sender` +
`X-Chat-Sig` over `GET:<id>`. Once a blob has a `recipient` binding, only the
recipient or uploader may fetch it; legacy blobs without a recipient remain
fetchable by any signed identity until TTL. This prevents someone who learns a
UUID from burning the delete-after-fetch window or reading ciphertext.

**Recipient ack**: `POST /blob/:id/ack` with signature over `ACK:<id>`
(recipient or uploader) deletes the blob immediately after the recipient
persisted it; best-effort for old relays (404/405 ignored). One-shot blobs are
also removed `RELAY_BLOB_ONE_SHOT_GRACE_SECONDS` after first download.

**Blob purge**: `expired_at` / TTL / delete-after-fetch / one-shot grace are
evaluated by the cleanup sweep as before; per-blob TTL wins earlier.

### 21.10 Relay identity rotation

`Envelope` has an optional unsigned `relayRotations` array on relay
challenges (excluded from `signingBytes`, like `pow`):

```json
"relayRotations":[{"sender":"<previous bundle b64>","sig":"<b64 DER>"}]
```

Each link is signed by the previous relay key over
`meshage-relay-rotate:<next bundle canonical base64>`. Definitions:

- `RelayRotation.verify(links, pinned:, current:)` accepts a chain if `pinned`
  equals one of the link senders and every link verifies up to `current`.
- `RelayIdentity.rotate(dataDir:)` generates a new P-256 signing/agreement
  pair, appends the signed link (bounded history of 16 links), and persists
  `relay-identity.json` atomically (`0600`).
- `POST /admin/rotate-identity` triggers rotation at runtime, updates the
  hub's signer immediately, records an audit entry and increments
  `meshage_relay_events_total{event="identity_rotations"}`. It refuses when
  `RELAY_IDENTITY_KEY` pins an environment-provided key.
- `RelayHandshake.verifyChallenge` follows a valid chain when the presented
  key differs from the pinned one; an invalid/missing chain still raises
  `identityChanged`. Updated clients update their stored pin to the new key
  on success (old clients still halt until manual pin reset).

### 21.11 Hosted signed contact cards

- `PUT /card/:routingID` (uploader is that identity) headers
  `X-Chat-Sender` (bundle), `X-Chat-Sig` over
  `PUT-CARD:<routingID>:<sha256(body)>`, body = `ContactCard` JSON (≤16 KiB).
  The relay validates `card.pub`'s fingerprint equals `routingID` and the
  card JSON, stores the raw body, and returns
  `{"url":"<publicURL>/c/<routingID>","routingID":"...","updatedAt":"..."}`.
- `GET /c/:routingID` (and alias `GET /card/:routingID`) serves the raw card
  JSON (`Cache-Control: public, max-age=60`), 404 when absent. `CardCodec.fetch`
  in existing clients already accepts HTTP(S) short links, so a hosted card
  URL works in the scanner/add-contact paste field.
- The card only contains public bootstrap hints (identity bundle, alias,
  endpoints, relay, caps); publishing is opt-in from the app (`My card`).

### 21.12 Signed HTTP fallback API

For networks that block WebSockets and for lightweight integrations. Every
request carries:

```
X-Chat-Sender: <identity bundle b64>
X-Chat-Sig:    <b64 DER signature>
X-Chat-Timestamp: <ms since epoch, ±300000 tolerated>
X-Chat-Nonce:  <8...128 chars, replay-cached in memory>
```

Canonical signed string:

```
HTTP:<METHOD>:<path-with-query>:<timestamp-ms>:<nonce>:<sha256hex(body)>
```

| Endpoint | Body | Result |
|---|---|---|
| `POST /api/send` | one signed `Envelope` JSON (≤ `RELAY_MAX_MESSAGE_BYTES`) | `200 {"ok":true,"id":"...","queued":true}`; maps hub errors to 400/401/413/429/507 |
| `GET /api/inbox?limit=100&cursor=c:<seq>` | — | `200 {"envelopes":[<Envelope JSON>...],"nextCursor":"c:<seq>"?,"remaining":n}`; same fetch bucket/cursor semantics as `relayFetch` |
| `POST /api/ack` | `{"ids":["..."]}` (≤5000) | `200 {"ok":true,"acked":n}` |
| `POST /api/status` | `{"ids":["..."]}` (≤500) | `{"results":[{"id":"...","state":"queued|acked|expired|evicted|unknown","expiresAtMs":...}]}` |

`/api/send` runs through the same hub path as a WebSocket frame (sender
binding, quotas, blocklist, quarantine bucket, store-first confirmations,
live delivery, pushes). Banned identities get 403; first use implicitly
registers the identity like the WS hello. Nonces are per-process in-memory
(replay window 10 min).

### 21.13 Ops: drain, runtime settings, backup, metrics, load shedding

- `POST /admin/drain` / `POST /admin/resume`: drain sets `/ready` 503
  (`"relay is draining"`), refuses new WebSocket accepts (`relayError` `rate`
  with `retryAfterMs`), closes live sessions with the same retry hint, and
  leaves stored mail intact. Resume returns to normal.
- `GET/POST /admin/settings`: runtime `powDifficulty` (0...32) and
  `inboxEviction` (`reject-new` / `drop-oldest`) overrides; new challenges use
  the effective PoW immediately. `welcome.limits.powDifficulty` reflects it.
- Admin role tokens: `RELAY_ADMIN_TOKEN` is read/write; optional
  `RELAY_ADMIN_READ_TOKEN` only allows read-only GETs plus `/metrics`.
  Mutations under `/admin/*` write an `audit_log` row (action, target, detail,
  actor, time), readable at `GET /admin/audit`.
- More read endpoints: `/admin/config` (secrets redacted), `/admin/inbox/:id`
  (counts, bytes, quarantined, per-sender breakdown, oldest age),
  `/admin/sessions`, `/admin/shadow-bans`, `/admin/reports`, `/admin/quotas`.
- Maintenance CLI (before Vapor boots, `RELAY_DATA_DIR` respected):
  `relay --backup <dir>` (SQLite online backup API + blobs + identity +
  SHA-256 manifest), `relay --verify <dir>`, `relay --restore <dir> [--force]`,
  `relay --healthcheck`.
- Adaptive load shedding: when a routed envelope takes longer than
  `RELAY_SHED_THRESHOLD_MS` (default 2000 ms), the hub sheds new connections
  and blob uploads for `RELAY_SHED_COOLDOWN_SECONDS` (default 10 s; blob PUT
  gets 503 with `Retry-After`, new WS gets `rate` retry hint), while existing
  authenticated sessions keep routing mail. Disabled when threshold is 0.
- Metrics additions: counters for evictions/expiries/quarantined/
  shadow-dropped/reports/cards/push-hook requests+latencies/HTTP API/auth/
  TURN credentials/rotations/allowlist+prefs updates/load-shed activations;
  rejection reasons `senderQuota`, `inboxBytes`, `requestQuota`, `draining`,
  `httpAuth`, `loadShed`; histograms `queueAge`, `pushHookLatency`; gauges
  `blocks`, `reportsPending`, `freeBytes`. Dashboard and alert rules live in
  `deploy/observability/`.
- New env variables are documented with defaults in `deploy/.env.example`:
  `RELAY_MAX_INBOX_BYTES`, `RELAY_MAX_PER_SENDER_UNACKED`,
  `RELAY_UNKNOWN_SENDER_POLICY`, `RELAY_REQUEST_MAX_INBOX`,
  `RELAY_REQUEST_MAX_INBOX_BYTES`, `RELAY_REQUEST_MAX_PER_SENDER`,
  `RELAY_REQUEST_TTL_HOURS`, `RELAY_STATUS_RETENTION_DAYS`,
  `RELAY_REPORTS_PER_HOUR`, `RELAY_SHED_THRESHOLD_MS`,
  `RELAY_SHED_COOLDOWN_SECONDS`, `RELAY_ADMIN_READ_TOKEN`,
  `RELAY_BLOB_ONE_SHOT_GRACE_SECONDS`.

### 21.14 Not yet built (explicit)

- Relay-to-relay federation (a sender still reaches the recipient's relay
  directly; relay-to-relay store-and-forward with signed relay handoff is a
  future protocol extension).
- Shared multi-node presence/rate-limit state (`PresenceBus` adapter) — the
  hub is single-process; live delivery fans out to every open session of the
  recipient on that node.
- Group fan-out primitive (server-side one-ciphertext-to-N-recipients
  routing); `group-info` fan-out groups remain pairwise encrypted.
- S3-compatible blob backend (blob bytes still live on the local data
  volume).
- Per-device multi-device cursors/acks (live fan-out reaches all sessions;
  first device ack still deletes the shared inbox row).
- Push gateway multi-relay tenancy/FCM provider abstraction.

## 22. Fan-out groups (M4)

Groups are a client-side fan-out primitive over the existing pairwise
ratchets — no new server state, no shared group key, no relay change. Capped at
20 members (creator included).

- **Group state (`group-info`)** — an `InnerPayload` of kind `group-info`
  carrying `GroupInfoPayload { id, revision, name, members: [{alias, pub,
  relay?}] }`. It is sealed pairwise (1:1 ratchet, control payload — consumes
  a seq, has no bubble) to every member when the group is created or renamed.
  `revision` is monotonic: members ignore state older than what they hold.
  `members` includes the creator (self) so every member can fan out without
  another round trip. Receivers create the local group thread (or update its
  name/members) and show a local system notice.
- **Group messages** — every group payload carries `groupID` (the shared group
  id) inside the encrypted body; message payloads also carry `groupMessageID`
  (a stable id shared by every fan-out copy). For each member (except self)
  the sender allocates the next seq on that member's existing 1:1 pairwise
  ratchet, seals the payload to that member, signs the envelope, and routes it
  to the member's relay (or live direct session). Each copy has its own
  envelope id; the receiver stores the row under `groupMessageID` and keeps
  the envelope id as `wireID` for receipts.
- **Ratchet state** — always lives on the 1:1 conversation row for the sender
  (a hidden local row for group-only members who are not contacts). Group
  messages never touch a group-level chain.
- **Controls** — reactions, edits, remote deletes and disappearing timers are
  fanned out the same way with `groupID`; receivers validate authorship
  against the group thread. Edits/deletes/reactions name the canonical
  `groupMessageID`.
- **Receipts** — delivered/read receipts name the per-member envelope id; the
  sender maps each id back to its parent group message (`group_fanout`) and
  advances the aggregate delivery state (all copies accepted ⇒ `sent`, any
  receipt ⇒ `delivered`/`read`).
- **Attachments** — encrypted once under a random content key, uploaded to
  every distinct relay among the members, then announced with the key sealed
  inside each member's copy.
- **Push previews** — `conv` in the sealed preview is the shared group id, so
  a tap on the notification resolves to the group thread on every member's
  device.

Wire additions are additive and gated on the `groups-1` capability; older
clients ignore `groupID`/`groupMessageID`/`group.id` (lenient decoders).

## 23. Linked devices (multi-device, `devices-1`)

Capability `devices-1`. A linked device has its own identity key pair; the
primary identity signs a **DeviceDelegation** over
`len("meshage-device-link-v1") ‖ len(primary) ‖ len(device) ‖ len(label) ‖ len(issuedAt)`
(length-prefixed, UTF-8; `sig` = primary ECDSA-P256 DER, base64). Contacts
verify the delegation before accepting envelopes whose `sender` is the device
bundle.

- **Pairing** — primary shows `meshage://link?d=<base64url(DeviceLinkInvite)>`
  (`{v:1, primary, relay?, nonce, label?}`). The new device sends a sealed
  `InnerPayload` kind `device-link-request` (`DeviceLinkRequest {device, label,
  nonce, relay?}`) on its initial ratchet (`seq: 1`, `context = device routing
  id`). The primary accepts only when the nonce matches an unexpired pending
  invite and asks the user to approve.
- **`device-link` payload** (`DeviceLinkPayload {action, delegation,
  accountAlias?, accountBio?, devices?, contacts?, relays?}`) — `welcome`
  (primary → new device: delegations, contacts, relays), `link` (primary →
  contacts + own devices), `revoke` (primary → contacts, own devices, and the
  revoked device).
- **`contact-sync` payload** (`contacts: [SyncedContact]`) — primary → own
  linked devices after adding/accepting a contact.
- **`history-sync` payload** (`HistorySyncPayload {peer?, groupID?,
  messages: [SyncedMessage]}`) — primary → newly linked device, batched over
  their pairwise ratchet after welcome/contacts/groups: recent visible
  messages (canonical id, sender account + device, direction, state, text or
  attachment metadata, reply/edit fields). Receivers insert missing rows
  (`INSERT` by canonical id, existing rows untouched).
- **Payload fields** — `deviceDelegation` rides on payloads sent from a linked
  device so receivers can verify + register it on first contact;
  `syncPeer` names the 1:1 conversation peer on self-sync copies (own linked
  device → our other devices), which are stored as outgoing.
- **Fan-out** — each 1:1 message is sealed once per target device (contact
  primary + contact linked devices + own other devices); each group message is
  sealed per member primary + member delegated devices
  (`GroupInfoPayload.Member.devices`) + own other devices. Copies share a
  canonical `groupMessageID` (stored as the row id); each copy keeps its own
  envelope id (`wireID`) and outbox/fan-out row (`group_fanout`). Ratchet state
  is keyed by the **sending device** routing id (visible 1:1 row for a
  contact's primary, hidden rows for linked devices / own devices).
- **Receipts** — delivered/read receipts are addressed to the sending device
  (its envelope ids). A device receiving a receipt forwards it to its own other
  devices as canonical message ids so read state stays consistent.
- **Revocation** — contacts drop the device bundle from their contact record;
  groups drop it from the member's delegation list; the revoked device wipes
  its local account and returns to onboarding.
