# Meshage privacy policy

Meshage is designed so there is nothing for us to collect. This page explains
what stays on your device, what a relay can see, and what Apple can see.

## What we collect

Nothing. There is no Meshage account, no analytics SDK, no advertising SDK,
no crash-reporting SDK, and no phone number or email requirement.

The App Store privacy label is **Data Not Collected**.

## What stays on your device

- Your identity keys (P-256 signing + key-agreement keys in the Secure
  Enclave on supported devices; non-exportable).
- Your contacts, message history, media, drafts, reactions, call history,
  verification state, themes and settings — all in the app's local storage.
- If you link a device, each device has its own local keys and stores the
  primary-signed delegation binding it to your account. Delegations and the
  contact list are shared device-to-device end to end; nothing is uploaded to
  us.
- Your App Lock preference (Face ID / passcode gate) and app-switcher cover.

None of this is uploaded to us. If you delete the app, it is gone.

## What a relay sees

Meshage works with the default relay or any self-hosted relay. A relay only
ever sees routing metadata:

- the recipient's routing ID (a hash of their public key),
- the sender's routing ID and envelope id,
- message size and timestamps.

Message bodies, attachments, reactions, edits, group membership and push
previews are end-to-end encrypted on your device. The relay stores ciphertext
only while a recipient is offline and deletes it after the configured TTL
(default 7 days) or once delivered and acknowledged.

Relays may keep registration records (public key, first/last seen, daily
message counts) and operator audit logs for abuse prevention. They cannot read
message content.

## Push notifications

The optional push gateway sends a content-free APNs notification (or a sealed
preview that only your device can decrypt, if you leave "Message previews" on).
Apple receives the notification payload and your device token, never your
message history. You can turn previews off in Settings → Privacy & notifications.

## Permissions the app may ask for

- **Camera** — scan contact-card and relay-invite QR codes, and video calls.
- **Microphone** — voice notes and calls.
- **Local Network** — direct device-to-device delivery on the same Wi-Fi.
- **Notifications** — message alerts and incoming calls.
- **Face ID / passcode** (optional) — App Lock. Authentication happens on
  device through iOS LocalAuthentication; nothing is sent anywhere.

## Children

Meshage is not directed at children and has no age-gated content beyond the
App Store age rating. Users choose who they talk to by exchanging contact
cards.

## Contact

Questions or reports: <https://github.com/dagmar-lewis/meshage/issues>
