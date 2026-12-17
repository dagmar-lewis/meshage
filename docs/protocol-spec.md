# meshage wire protocol — reference

Source of truth: `MeshCore/` (canonical codec: `MeshCore/Sources/MeshCore/`) and
[PLAN.md §5](../PLAN.md) (wire format), [§2](../PLAN.md) (identity), [§3](../PLAN.md)
(transports), [§6](../PLAN.md) (crypto), [§7](../PLAN.md) (relays). This document
describes what is on the wire today (protocol version 1); upgrade paths are
listed explicitly at the end and marked as not-yet-built.

Audience: anyone implementing a compatible client or verifying what a relay
can and cannot see. Companion documents: [threat-model.md](threat-model.md),
[network-modes.md](network-modes.md), [self-host-guide.md](self-host-guide.md).

---

## 1. Encoding rules

- One JSON envelope per WebSocket message, UTF-8. No framing, no binary frames.
- Binary values (`body`, `sig`, and the key bundles inside `sender`/`to`) are base64.
- The canonical encoder uses sorted keys (`JSONEncoder(.sortedKeys)`); receivers
  must accept any key order. `nil` optional fields are **omitted**, not `null`.
- Every envelope carries `v: 1`. Decoding rejects any other version
  (`MeshCoreError.protocolVersionMismatch`). Breaking changes bump `v` and are
  announced in release notes; v1 clients and relays never negotiate.
- Keep the codec trivially portable (JSON + base64 only — PLAN §5). A new
  client port is small; mirror `MeshCore` byte-for-byte rather than
  re-interpreting this document where they differ.

## 2. Envelope fields

| Field | Type | Present in | Notes |
|---|---|---|---|
| `v` | int | all | protocol version, currently `1` |
| `type` | string | all | `hello` / `msg` / `ack` / `receipt` / `typing` / `fetch` / `chunk` / `endpoints` (§3) |
| `id` | string (UUID) | all | used for dedupe and acks |
| `to` | b64 | user-directed | recipient **identity bundle** (§4), not a bare fingerprint — the recipient's HPKE agreement key must be available to encrypt |
| `conv` | string (UUID) | conversational envelopes | conversation ID; omitted on control envelopes |
| `seq` | int | conversational envelopes | per-conversation, per-sender sequence number (§9) |
| `ts` | int | user messages | sender timestamp, milliseconds since epoch |
| `sender` | b64 | all except the relay's `hello` challenge | sender identity bundle (§4) |
| `body` | b64 | type-dependent | E2E ciphertext or control payload — **opaque to relays** (§6) |
| `sig` | b64 (DER) | all authenticated envelopes | ECDSA-P256 (DER) over `signingBytes` by the sender's signing key (§5) |

Relays see only: recipient fingerprint (from `to`), sender fingerprint (from
`sender`), message ID, body size, timestamps, and the routing/inbox metadata
these imply ([threat-model.md](threat-model.md)).

## 3. Envelope types and where they travel

| Type | Direct link | Via relay | Purpose |
|---|---|---|---|
| `hello` | yes | yes | handshake + registration (§7, §8) |
| `msg` | yes | yes | E2E-encrypted user message (`InnerPayload` sealed in `body`) |
| `ack` | **direct-only** | no | transport-level delivery acknowledgement, sent by the receiving transport |
| `receipt` | **direct-only** | no | read-receipt envelope; over a relay, read state instead rides inside an opaque encrypted `msg` body (sealed `InnerPayload(kind: "receipt")`) |
| `typing` | **direct-only** | no | ephemeral typing indicator; never queued or stored |
| `fetch` | no | client → relay only | pull queued envelopes from the relay inbox |
| `chunk` | yes | yes | attachment chunk (`BlobChunk` in `body`) — also uploaded to the relay blob store via `PUT /blob/:id` (§10) |
| `endpoints` | yes | yes | signed endpoint-update mailbox envelope (§11) |
| `call` | yes | yes | E2E-encrypted call signaling (§16) — opaque to relays like `msg` |

The direct-only types exist because the relay path cannot carry stateless
transports semantics: a relay delivers to an offline peer hours later, where
`typing`/`ack` are meaningless, and read receipts must not leak read-state to
an untrusted box — hence the sealed-`msg` fallback.

## 4. Identity and fingerprints

- Identity = a P-256 keypair held in the **Secure Enclave** (non-exportable;
  software keys exist only for Linux/test/Simulator builds). No accounts, no
  registration authority. Display alias is cosmetic.
- `IdentityPublicBundle` = two raw X9.63 points (65 bytes each): the **signing**
  key and the **agreement** (HPKE-recipient) key, serialized as canonical JSON
  `{"a": "<b64>", "s": "<b64>"}` and carried base64 in `sender` / `to` /
  contact-card `pub`.
- **Fingerprint** = SHA-256 over the signing key's SPKI DER — deliberately the
  same quantity a TLS peer pins for the self-signed certificate whose key *is*
  the identity key. One number means "this identity" everywhere: contact cards,
  TLS pinning, relay routing.
- **Routing ID** = hex of the signing-key fingerprint. Relay inbox names and
  the push-gateway's fingerprint→token map are keyed by it. The relay derives
  the inbox from the bundle in `to` (no plaintext addressing exists).
- Signature verification: `verifySignature()` re-derives `signingBytes` from
  the envelope and checks `sig` against the bundle in `sender`.

## 5. Canonical signing bytes

`sig` covers a deterministic, length-prefixed serialization of every signed
field in fixed order (the `sig` field itself excluded). Each of the first nine
fields is `UInt32` **big-endian** length prefix + UTF-8 bytes; the body is a
`UInt32` big-endian length + raw bytes:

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

Implementations must produce byte-identical output to
`Envelope.signingBytes()` in `MeshCore/Sources/MeshCore/Envelope.swift`.
Signatures are ECDSA-P256 with DER encoding; deterministic-RFC6979-style
re-verification is not assumed — treat each envelope's signature as verify-only.

## 6. E2E layer

- **HPKE** (RFC 9180) with ciphersuite **DHKEM(P-256, HKDF-SHA256) + HKDF-SHA256 + AES-128-GCM**, base mode (no sender-auth KEM — sender authenticity comes from the envelope signature).
- HPKE `info` = `meshage/<v>/<purpose>`; message bodies use purpose `message`.
- `Envelope.body` (for `msg`, `receipt`-in-`msg`, `endpoints`) carries a sealed
  `InnerPayload`: `SealedBody` = `{"ct": "<b64>", "enc": "<b64>"}`. Per
  `MeshCore/Sources/MeshCore/SealedPayload.swift`, `Envelope.body` holds the
  UTF-8 bytes of `SealedBody.base64` — so on the wire the `body` field is
  base64 (JSON codec) of that base64 text. Ports must reproduce this exactly;
  `chunk` bodies (§10) are single-encoded instead.
### 6.1 Message session layer (hash ratchet)

Message bodies in production use **pairwise sessions** (`MeshCore/PairwiseSession.swift`)
built from the raw P-256 ECDH shared secret between the two peers' agreement keys:

- **Root** per direction: `HKDF-SHA256(sharedSecret, salt="meshage", info="session-root/<context>")`
  where `<context>` is the **sender's routing ID** — so both peers derive identical,
  direction-separated chains (`my send chain == peer's recv chain for me`).
- **Ratchet**: `chain₀ = root`; `chainₙ₊₁ = HKDF(chainₙ, info="chain")`;
  message keyₙ = `HKDF(chainₙ, info="msg")` (16 bytes, AES-128-GCM).
- **Wire body** = 12-byte random nonce ‖ ciphertext ‖ 16-byte tag.
- **Chain discipline** (must match on both peers): stored chain state = the key of the
  *last used/received message* in that direction. Sender: `chain = stored ? HKDF-next(stored) : root`.
  Receiver: same, plus `(seq − watermark − 1)` extra `HKDF-next` steps to re-derive across
  sequence gaps; the watermark and stored chain advance only for `msg` envelopes.
- **Endpoint updates are outside the ratchet**: sealed under the static context
  `session-root/endpoints/<sender routingID>`, at `chain₀`, never advancing — they carry no
  `seq` and must not consume message positions.
- **Attachment blob keys**: `HKDF-SHA256(sharedSecret, salt="meshage", info="blob/<blobID>")`
  (32 bytes, AES-256-GCM) — both peers derive the same key from the blobID announced in the
  metadata. The HPKE sealed-box path (`IdentityKeystore.seal/open`) remains the fallback
  primitive for contexts without a session (e.g. future prekeys).
- Upgrade path: Double Ratchet (self-encrypting keys with out-of-order buffering) — the
  `InnerPayload` codec and envelope fields are stable across that migration.

- `InnerPayload` kinds — the plaintext that never reaches a relay:

| Kind | Fields | Meaning |
|---|---|---|
| `text` | `text` | a chat message |
| `attachment-meta` | `attachment: {blobID, name, mimeType, size, sha256}` | announces an attachment; `size` is plaintext bytes, `sha256` is the hash of the **encrypted** blob (§10) |
| `receipt` | `receipt: {messageID, state: delivered\|read}` | read state over a relay (direct links use the `receipt` envelope type) |
| `endpoint-update` | `endpoints: [{kind, host, port}]` | endpoint churn handling (§11) |

## 7. Relay WebSocket handshake and delivery

Relay endpoints (same image self-hosted or default — see
[deploy/](../deploy/README.md) for env vars):

| Endpoint | Method | Purpose |
|---|---|---|
| `/health` | GET | liveness probe |
| `/register` | POST | signed registration by identity key (abuse control, PLAN §7) |
| `/blob/:id` | GET / PUT | attachment blob store (§10) |
| `/ws` | WS | envelope inbox: challenge → signed hello → live push / fetch |

Handshake over `wss://<relay>/ws`:

1. **Challenge** — relay → client, an unsigned `hello` with `body` = 32 random bytes (base64 on the wire) and a fresh UUID `id`. The nonce is bound to this connection and is single-use.
2. **Signed hello** — client → relay: `hello` with `sender` = its bundle, `body` = the identical nonce bytes, `sig` over `signingBytes` (which covers `body`). `to`/`conv`/`seq` omitted.
3. **Verification** — relay verifies the signature against the bundle in `sender`, checks the nonce echo, then registers the connection for the inbox named by the sender's **routing ID** (hex fingerprint). Signed registration is what quotas/rate limits key on (PLAN §7).
4. **Delivery** — two flows:
   - *Live push*: while connected, the relay streams envelopes whose `to` bundle's fingerprint matches the client's routing ID, oldest first.
   - *Fetch + ack*: a client that was offline sends `fetch`; the relay streams the queued inbox contents, then evicts on successful delivery. Duplicate delivery after reconnects is possible; clients dedupe by envelope `id` (§9). Transport-level `ack` is a direct-link construct; over a relay the fetch response cycle is the delivery confirmation.
5. Reconnects repeat steps 1–4; inbox caps (`RELAY_MAX_INBOX`) and TTLs (`RELAY_TTL_DAYS`) bound what is queued.

The relay never sees or stores `InnerPayload` plaintext; blob endpoints serve
already-encrypted bytes only.

## 8. Direct-transport handshake

Direct links are WebSocket over TLS to a peer's listener (default TCP **47474**;
Bonjour `_chat._tcp` in LAN mode — see [network-modes.md](network-modes.md)).

1. **Dial** — the endpoint dialer tries the last-good endpoint first (short timeout), then races the remaining candidates; the first live transport wins (`DialerPlan` in `MeshCore/Sources/MeshCore/Dialer.swift`).
2. **TLS with SPKI pinning** — the peer presents a self-signed certificate whose key **is** its identity signing key. The connector computes SHA-256 over the leaf cert's SPKI DER and requires equality with the contact's fingerprint from the contact card. Pinning is hostname-**independent** (IPs and 100.x addresses dial fine); there is no WebPKI check to fail. The tunnel was never the security boundary — identity is the pinned cert key (PLAN §1/§2).
3. **Hello challenge over the direct socket** — same shape as the relay handshake: the listening side sends a nonce `hello`; the dialer answers with a signed `hello` (`sender` + echoed nonce + `sig`). The listener then verifies the signature **and** that the sender bundle's fingerprint equals the expected contact's pin. Unknown fingerprints are rejected.
4. **Conversation** — all eight envelope types may flow; `ack` / `receipt` / `typing` are direct-only (§3). Where a mesh tunnel exists, direct traffic additionally rides the tunnel's WireGuard encryption; on bare LAN, pinned TLS + E2E is the security. Same code path either way.

## 9. Sequencing, dedupe, gap detection

- Senders allocate `seq` monotonically per (conversation, sender) — gap-free
  (`SeqAllocator`), persisted with the message log.
- Receivers classify each incoming conversational envelope against the highest
  contiguous `seq` seen for (conversation, sender):

| Incoming seq vs watermark | Classification | Client action |
|---|---|---|
| `== watermark + 1` | `ok` | render, advance watermark |
| `<= watermark` | `duplicate` | drop (dedupe by `id` too — relays may redeliver) |
| `> watermark + 1` | `gap(expected, got)` | history re-fetch from peer or relay (PLAN §9 storage) |

- Gaps after relay redelivery or reconnects self-heal via re-fetch; `id`
  dedupe makes redelivery harmless.
- `chunk` envelopes consume `seq` in the same per-conversation stream; the
  `blobID`/`index`/`total` fields in the body drive reassembly, so a re-fetch
  recovers lost chunks like any other envelope.

## 10. Chunking and attachments

- Attachment bytes are **client-side-encrypted** before chunking; relays and
  blob stores only ever hold ciphertext.
- Chunk size: **256 KiB** plaintext per chunk (`ChatProtocol.chunkSize`) before
  base64.
- Wire form: `chunk` envelope whose `body` = base64 of the JSON
  `BlobChunk = {"blobID": "<uuid>", "data": "<b64>", "index": n, "total": t}`,
  completed with the same addressing/signing fields as `msg` (§9).
- Relay path: sender uploads the whole encrypted blob to `PUT /blob/:id`
  (`id` = client-generated blob UUID, ≤ `RELAY_MAX_BLOB_BYTES`, default 25 MiB)
  and sends an `attachment-meta` message. Receiver downloads via
  `GET /blob/:id`. Direct path: chunks stream peer-to-peer at LAN speed where
  available.
- Verification: `BlobAssembler` reassembles in `index` order, requires all
  `total` chunks, and checks the assembled bytes' SHA-256 against the
  `attachment-meta.sha256` (hash of the *encrypted* blob). Mismatch = reject.
- Blob TTL follows the relay's `RELAY_TTL_DAYS` (7 default).

## 11. Endpoint updates (address churn)

Mesh IPs change on re-joins and new networks. Peers re-publish endpoints
without re-scanning QRs:

1. Sender composes `InnerPayload(kind: "endpoint-update")` containing its fresh `[{kind, host, port}]` list, seals it to the contact.
2. The sealed payload rides in an `endpoints` envelope (addressed, `seq`-tracked, **signed**) delivered through the relay inbox — and directly when a link is up.
3. Receiver verifies the envelope signature against the known contact, opens the body, and replaces the stored endpoint list; the dialer's last-good cache resets accordingly.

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
| `relay` | string | preferred relay URL (`https://…`) |
| `endpoints` | array | `{kind, host, port}` hints in owner-preference order; `kind` ∈ `tailnet` / `netbird` / `wireguard` / `lan` / `public` ([network-modes.md](network-modes.md)) |
| `tsInvite` | string | optional Tailscale node-share invite link |

```json
{
  "alias": "Alice",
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

## 13. Envelope examples

Canonical key order shown (`sortedKeys`); long base64 truncated. `sender`/`to`
values are base64 bundles (`{"a":…,"s":…}` JSON); `msg`/`endpoints` bodies are
sealed `InnerPayload`s (§6).

**hello — relay challenge (relay → client):**

```json
{"body":"aGVsbG8tY2hhbGxlbmdlLW5vbmNlLWJ5dGVzLWFhYmJjY2Rk", "id":"F1E2D3C4-0000-4000-8000-000000000001", "type":"hello", "v":1}
```

**hello — signed registration (client → relay, direct socket same shape):**

```json
{"body":"aGVsbG8tY2hhbGxlbmdlLW5vbmNlLWJ5dGVzLWFhYmJjY2Rk", "id":"F1E2D3C4-0000-4000-8000-000000000002", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "sig":"MEUCIQCb9…" , "type":"hello", "v":1}
```

**msg:**

```json
{"body":"eyJjdCI6IkJBU0U2NC4uLiIsImVuYyI6IkJBU0U2NC4uLiJ9", "conv":"3fa85f64-5717-4562-b3fc-2c963f66afa6", "id":"C2A10E9B-0000-4000-8000-000000000003", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "seq":12, "sig":"MEQCIGm3…", "to":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "ts":1763769600000, "type":"msg", "v":1}
```

**ack (direct only) — `id` names the acknowledged envelope:**

```json
{"conv":"3fa85f64-5717-4562-b3fc-2c963f66afa6", "id":"C2A10E9B-0000-4000-8000-000000000003", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "sig":"MEUCIQC0…", "to":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "type":"ack", "v":1}
```

**receipt (direct only; body = sealed `InnerPayload(kind:"receipt")`):**

```json
{"body":"eyJjdCI6IkJBU0U2NC4uLiIsImVuYyI6IkJBU0U2NC4uLiJ9", "conv":"3fa85f64-5717-4562-b3fc-2c963f66afa6", "id":"6B4C1D2E-0000-4000-8000-000000000004", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "sig":"MEUCIQDx…", "to":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "ts":1763769602000, "type":"receipt", "v":1}
```

**typing (direct only, no body, no seq):**

```json
{"conv":"3fa85f64-5717-4562-b3fc-2c963f66afa6", "id":"9A8B7C6D-0000-4000-8000-000000000005", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "sig":"MEUCIQCy…", "to":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "type":"typing", "v":1}
```

**fetch (client → relay):**

```json
{"id":"1F2E3D4C-0000-4000-8000-000000000006", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "sig":"MEUCIQDA…", "type":"fetch", "v":1}
```

**chunk (body = base64 of `{"blobID":…,"data":…,"index":…,"total":…}`):**

```json
{"body":"eyJibG9iSUQiOiI0YzViYjI4YS0iLCJkYXRhIjoiQkFTRTY0Li4uIiwiaW5kZXgiOjAsInRvdGFsIjozfQ==", "conv":"3fa85f64-5717-4562-b3fc-2c963f66afa6", "id":"77D6E5C4-0000-4000-8000-000000000007", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "seq":13, "sig":"MEUCIQBk…", "to":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "ts":1763769603000, "type":"chunk", "v":1}
```

**endpoints (body = sealed `InnerPayload(kind:"endpoint-update")`):**

```json
{"body":"eyJjdCI6IkJBU0U2NC4uLiIsImVuYyI6IkJBU0U2NC4uLiJ9", "conv":"3fa85f64-5717-4562-b3fc-2c963f66afa6", "id":"5E4D3C2B-0000-4000-8000-000000000008", "sender":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "seq":14, "sig":"MEUCIQF2…", "to":"eyJhIjoiQkFTRTY0Li4uIiwicyI6IkJBU0U2NC4uLiJ9", "ts":1763769604000, "type":"endpoints", "v":1}
```

For reference, the decrypted view of the `endpoints` body above:

```json
{"endpoints":[{"host":"alice-chat.tail-scale.ts.net","kind":"tailnet","port":47474}], "kind":"endpoint-update"}
```

## 14. Push path (relay → gateway → APNs)

Not an envelope type — an HTTP side channel, content-free (PLAN §8):

| Endpoint | Caller | Auth | Purpose |
|---|---|---|---|
| gateway `POST /register` | app | `GATEWAY_SHARED_SECRET` | bind routing fingerprint → APNs device token |
| gateway `POST /push` | relay | `RELAY_PUSH_SHARED_SECRET` | "new message" ping: recipient fingerprint + which relay to poll |
| gateway `GET /health` | ops | — | liveness |

The ping carries no plaintext, no sender identity, no content metadata; the
woken app pulls from its relay and decrypts in background. Self-hosters
without the gateway get delivery on app-open only (documented tradeoff,
[self-host-guide.md](self-host-guide.md)). M6 adds a second, *separate*
PushKit VoIP token under kind `"voip"` — the wake-up for incoming calls is a
sound-only VoIP push (CallKit renders the call UI), still content-free.

## 15. Upgrade paths (explicitly not v1)

| Upgrade | Status | Notes |
|---|---|---|
| **Double Ratchet** (pairwise forward secrecy) | documented future work (PLAN §6) | v1 is sealed-boxes-per-message against the static agreement key — no forward secrecy against long-term key compromise; ratcheting sessions replace HPKE sealing transparently to relays |
| **MLS** (groups) | documented future work (PLAN §6) | v1 groups (~20 cap) use sender keys distributed over pairwise channels; MLS is not a v1 dependency |
| **Multi-device** | later protocol extension (PLAN §2) | Secure Enclave keys are non-exportable; migration/device-linking requires a protocol extension, not v1 |

Any of these ships as a `v` bump or new `InnerPayload` kinds — relays need no
change, since everything above the envelope is opaque to them.

## 16. Call signaling (M6)

1:1 calls only. Signaling rides the same envelope/transport layer as `msg`
(direct-first dialer, relay inbox when offline), with deliberate differences:

- **Envelope type `call`**, body = base64 `SealedBody` HPKE-sealed in the
  dedicated context `meshage/<v>/call` — *not* the message context. Call
  signals allocate no `seq`, never touch the hash ratchet, and create no
  relay-visible distinction: a relay routes `call` exactly like `msg`
  (signature check, limits, live-or-inbox, push hook).
- **Payload** (`CallSignal`): `callID` (UUID, stable per call), `kind`
  (`offer | answer | ice | hangup | reject | busy`), `media.video`, sender
  `ts` (ms), and for `offer`/`answer`: `sdp` (ICE gathering complete —
  non-trickle v1) plus `dtls` (see below). Offers older than 60 s are dropped
  and logged as missed — an offline peer must not ring a stale call.
- **Identity-bound media keys**: each side extracts the DTLS-SRTP certificate
  fingerprint of its own SDP and puts it in the *signed* signal (`dtls`);
  the receiver verifies every `a=fingerprint` line of the received SDP
  matches that authenticated value before connecting. A mismatch aborts the
  call. This binds the WebRTC DTLS handshake to the pinned P-256 identity —
  the media-path analogue of SPKI-pinned TLS (§8): relays and TURN see only
  SRTP ciphertext, and an active signaling MITM cannot inject media keys.
- **Wake-up**: the relay's push hook fires with kind `voip` for queued `call`
  envelopes (§14); the woken app fetches the inbox, decrypts the offer, and
  reports the call to CallKit.
- **Wire compatibility**: clients that predate M6 drop unknown envelope types
  (their receive loops tolerate undecodable frames on the relay path), and
  the envelope `v` stays 1 — no version bump.
- **Upgrade path**: per-frame E2E encryption (`RTCFrameCryptor` with keys
  derived from the pairwise session) can tighten DTLS-SRTP to full frame
  authentication later; the signaling envelope already carries everything
  needed to distribute those keys.
