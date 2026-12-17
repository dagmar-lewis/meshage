# meshage network modes

How two devices reach each other directly, and what happens when they cannot.
Source: [PLAN.md §3](../PLAN.md) (transport options, SETTLED), §4 (networking).
Wire-level handshake and dialer details: [protocol-spec.md §8](protocol-spec.md#8-direct-transport-handshake).
Trust invariants that hold on every mode: [threat-model.md](threat-model.md).

The design rule: **one listener, many ways to be reachable.** The app runs a
single direct listener (default TCP **47474**) and dials endpoint candidates
in whatever network layers exist. Whatever makes a peer IP reachable is fine —
E2E and pinned-TLS identity do not depend on the layer.

## The five endpoint kinds

Contact cards carry `endpoints: [{kind, host, port}]` in owner-preference
order; `endpoints` update envelopes refresh them as networks change
([protocol-spec.md §11](protocol-spec.md#11-endpoint-updates-address-churn)).

| Kind | What it is | Setup flow (guided in-app) | Notes |
|---|---|---|---|
| `tailnet` | Tailscale 100.x IP / MagicDNS (ts.net) name | Install Tailscale, pairwise **node share** — two-way invite links from contact cards; best invite UX | Free Personal plan (6 users, unlimited devices); sharing on all plans, no invitee cap |
| `netbird` | NetBird-managed WireGuard IP / DNS name | Install NetBird, join the group's network via setup key / invite | Official iOS client verified; open-source, self-hostable management |
| `wireguard` | IP from a plain WireGuard config | One person exports a `.conf` (or QR), everyone imports into the official WireGuard app | Zero management plane; fine for families/small groups; no DNS — cards carry IPs |
| `lan` | Same Wi-Fi / Ethernet, **no VPN at all** | Nothing — zero config | Bonjour `_chat._tcp` on :47474 (§3 below); app browses, matches against known contacts, dials |
| `public` | Port-forwarded / VPS-hosted listener | Optional power-user setup | Also how a desktop "always-on node" could later serve as a personal server |

Every kind has a free path; no tier of any mesh product gates core
functionality (PLAN §3).

## Dialing: what the app does with the list

1. Try the **last-good** endpoint for this contact first (short timeout, 3 s
   default in `DialerPlan`).
2. In parallel, **race** the remaining candidates (8 s each); the first live
   transport wins and losers are cancelled.
3. The winner is remembered as last-good per contact; failures retry, then
   fall back to the relay — which is the permanent fallback, never the goal.
4. TLS on every direct dial: the peer cert's SPKI must hash to the contact's
   fingerprint from the card — hostname-independent by design (PLAN §4).

## What the UI shows

Per-contact reachability states, surfaced during sending/browsing (PLAN §4):

| State | Meaning |
|---|---|
| `direct (tailnet)` / `direct (netbird)` / `direct (wireguard)` / `direct (lan)` | a live direct link over that layer; attachments move at LAN speed on `lan` |
| `relayed` | delivery is flowing through a relay (either side's); E2E unaffected |
| `relay unreachable` | no direct link **and** the relay is not answering — messages stay in the outbox and retry |

Onboarding states the expectation plainly: same network layer → direct;
otherwise → relayed. Both look identical to the user apart from the state
badge — same bubbles, same latency profile per mode.

## The iOS one-active-VPN-profile reality

iOS keeps exactly **one** VPN profile active at a time, and mesh products do
not interoperate. Consequence: direct P2P requires both contacts reachable on
a **common** layer — the same mesh network/config, or the same LAN. Two
people on *different* mesh products (one on Tailscale, one on NetBird) fall
back to relays, with end-to-end security completely unaffected — the app
degrades gracefully and surfaces the state (`relayed`), rather than failing
(PLAN §12 risk 6). This is documented in onboarding, not hidden.

## Calls per network mode (M6)

Signaling always rides the message transport above (direct-first, relay
fallback — [protocol-spec.md §16](protocol-spec.md#16-call-signaling-m6)).
Media is separate: WebRTC ICE over UDP, with the compose stack's coturn
available for STUN and TURN.

| Network layer | Call media path | Notes |
|---|---|---|
| `lan` | direct UDP on the local network | Best quality; no server involvement beyond signaling |
| `tailnet` / `netbird` / `wireguard` | direct UDP over the overlay interface | Interface IPs surface as ICE host candidates; no TURN needed |
| `public` (port-forwarded) | direct UDP | Port-forwarded listener helps signaling; ICE still needs an open UDP path or TURN |
| Relay-only (both sides hard-NATed) | TURN relay (coturn in the compose stack) | Media rides TURN as SRTP ciphertext; no TURN configured → call connects but has no media |

The iOS one-active-VPN reality applies unchanged: calls are direct when both
contacts share a layer, TURN-relayed otherwise. DTLS media keys are bound to
the pinned identity via the signed signaling envelope (M6 D3) — the mode is
invisible to that guarantee.

## Endpoint churn

Mesh IPs change on re-joins and new networks. Handling (PLAN §3/§5):

- Last-good caching per contact absorbs most churn silently.
- When endpoints actually change, the app publishes a signed `endpoints`
  envelope (sealed `endpoint-update` payload) through the relay inbox — and
  directly when a link is up. Receivers replace the stored endpoint list.
- Contact cards therefore stay fresh without re-scanning QRs; the card's
  endpoint list is a bootstrap snapshot, not a permanent address.

## LAN mode details (`lan`)

- Advertisement: Bonjour service **`_chat._tcp`**, port **47474**, with the
  identity-fingerprint prefix in TXT records.
- Browse → match TXT fingerprints against known contacts → dial; unknown
  fingerprints are ignored (discovery does not create trust — the card did).
- iOS **Local Network permission** is triggered by `lan` mode: the prompt is
  routine and App Store-standard, backed by `NSLocalNetworkUsageDescription`
  ("find nearby contacts for direct offline chat") and the Bonjour service
  declaration in Info.plist (PLAN §14).
- Security on bare LAN: no tunnel exists — pinned TLS + E2E are the security,
  same code path as tunneled modes (PLAN §4).

## Open verification items — M0 spikes

Cheap tests scheduled before these semantics harden; the app/docs may adjust
to the results (PLAN §3/§7/§12 risk 1):

- **[VERIFY-M0] Shared-node addressing between two personal tailnets** — what
  the *invitee* sees as the owner's address (owner-tailnet 100.x + MagicDNS
  name) and therefore exactly what contact cards should carry for `tailnet`
  endpoints. Test between two real personal tailnets using a pairwise node
  share. Exit criterion: direct 100.x message round-trip via node share;
  addressing semantics documented.
- **[VERIFY-M0] Local-network permission with tailnet 100.x** — expected
  result: tailnet connections do **not** trigger the iOS Local Network
  prompt (CGNAT-range traffic rides the utun interface). If the expectation
  fails, the prompt UX in `tailnet` mode needs the same purpose-string
  treatment as `lan` mode.
