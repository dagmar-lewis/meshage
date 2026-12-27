# Linked devices (multi-device)

Meshage supports one **primary** device and any number of **linked** devices
(iPad, a second phone) sharing the same account identity. Contacts still see
one person — every message is sealed to all of the recipient's devices, and
every device you send from also syncs a copy to your other devices.

## Why delegated devices?

Identity keys live in the Secure Enclave and cannot be exported. A linked
device therefore generates its **own** P-256 key pair and is authorized by a
`DeviceDelegation` signed by the primary identity:

```
meshage-device-link-v1 | primary bundle | device bundle | label | issuedAt
```

Contacts verify that signature before accepting envelopes whose `sender` is
the linked device. The account identity (primary bundle + fingerprint) is
unchanged; conversations, safety numbers and contact cards stay keyed to it.

## Pairing flow

1. **Primary:** Settings → Linked devices → **Link a device** → name the new
   device → show the pairing QR (`meshage://link?d=…`, one-time nonce, valid
   10 minutes).
2. **New device:** Onboarding → **Link to an existing device** → scan the QR
   (or paste the invite) → send a `device-link-request` (sealed to the
   primary, carrying the device bundle, label and nonce).
3. **Primary:** approves the request (alert shows the device label + key
   prefix). It then:
   - signs the `DeviceDelegation`,
   - sends a `welcome` (`device-link` action `welcome`) to the new device with
     the account alias/bio, every active delegation, the relay list and the
     full contact list,
   - updates its own member entry in every group (adding the new device to the
     group's member delegation list) and re-sends `group-info` to members,
   - sends the existing groups' `group-info` to the new device,
   - backfills recent history (`history-sync` batches: last 200 visible
     messages per conversation, up to 40 per payload, re-sealed to the new
     device) for 1:1 threads and groups,
   - announces the device to every contact (`device-link` action `link`) and to
     its own other devices.
4. **New device:** validates the welcome against the pending invite, stores
   the account binding + device list, applies the contacts, reconnects to the
   account relay(s) and becomes the linked device.

## How messages flow

- **Pairwise ratchets are per device.** Each sender device ↔ recipient device
  pair has its own hash ratchet (context = sender device routing id), with
  state stored on the visible 1:1 row for a contact's primary device and on
  hidden rows for linked devices / own devices.
- **1:1 sends fan out** to the contact's primary + linked devices and to your
  own other devices (self-sync copies carry `syncPeer` so they file as
  outgoing in the same conversation). One local row is written under a shared
  `groupMessageID`; each device copy has its own envelope id and outbox row
  (the `group_fanout` map).
- **Group sends** fan out to every member's primary + delegated devices and to
  your own other devices; `GroupInfoPayload.Member.devices` carries each
  member's delegations.
- **Receipts** are addressed to the device that sent the envelope. A receipt
  that reaches one of your devices is forwarded to your other devices as
  canonical message ids, so read state stays consistent everywhere.
- **Attachments** are encrypted once with a random content key, uploaded to
  every distinct relay among the target devices (including your own account
  relay for self-sync), then announced with the key sealed in each copy.
- **Contact sync:** adding/accepting a contact on the primary sends
  `contact-sync` to your other devices.
- **Revocation:** removing a device on the primary sends `device-link` action
  `revoke` to the device (which wipes its local account and returns to
  onboarding), to every capable contact (which drop its bundle from the
  contact's device list), and updates group member entries. A linked device
  can also choose **Unlink this device**, which asks the primary to revoke it
  and then wipes locally.

## Limits (by design, for now)

- **History backfill is bounded** — the last 200 visible messages per
  conversation (text + attachment metadata, edits, replies) are copied to a
  newly linked device; older messages and reactions on old messages stay on
  the primary. Attachments sent before linking download only if their relay
  blob is still present on the account relay.
- **Calls** ring the primary device only (signaling targets the account's
  primary device). Group calls are not supported.
- **Older contacts** whose cards do not advertise `devices-1` only reach the
  primary device; linked-device fan-out is capability-gated.
- A linked device's push notifications are sealed to that device's own key and
  bound to the account routing id, so the relay wakes every registered device.
