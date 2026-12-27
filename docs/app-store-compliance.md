# App Store compliance checklist

How Meshage meets the App Review guidelines that apply to a private,
end-to-end encrypted messenger. Every item names the code or metadata that
satisfies it.

| Guideline | Requirement | Where it is satisfied |
|---|---|---|
| **1.2** User-generated content | Filtering, reporting, blocking, published contact info | **Block** any contact from their profile / chat (also enforced at the relay via the blocklist). **Report** a contact to the relay operator from Profile → Safety → "Report to relay operator" (signed `RelayReportRequest` carrying routing id + envelope ids only, no content). **Support** link in Settings → Help & safety (GitHub issues). No public feed or discoverability — content is private by construction, so pre-moderation is N/A (same precedent as Signal/SimpleX). |
| **1.2.1** Age rating | Age-restricted UGC apps | Set the App Store Connect age rating questionnaire honestly (messaging with user-generated content). |
| **4.2.3(i)** Standalone app | Must work without another app | Works with only the built-in default relay; Tailscale / NetBird / WireGuard are optional direct-path upgrades. LAN + relay need nothing else. |
| **1.6 / 5.1.1** Privacy | Privacy policy + data label | [docs/privacy.md](privacy.md); privacy label "Data Not Collected"; `PrivacyInfo.xcprivacy` in both the app and the NSE target (no tracking, no collected data, UserDefaults reason CA92.1). |
| **5.1.2** Data use | No tracking without permission | No analytics, no ads, no third-party SDKs that track. `NSPrivacyTracking` = false. |
| Export compliance | Encryption declaration | `ITSAppUsesNonExemptEncryption = false`: only standard, mass-market algorithms (P-256, X25519/HPKE, AES-GCM, SHA-256 via CryptoKit/SwiftCrypto). File the annual BIS self-classification if required. |
| Local Network privacy | Purpose string + Bonjour declaration | `NSLocalNetworkUsageDescription` + `NSBonjourServices` (`_chat._tcp`) in Info.plist. |
| Camera / Microphone / Photos | Purpose strings | `NSCameraUsageDescription`, `NSMicrophoneUsageDescription` in Info.plist; PhotosPicker requires no permission. |
| Account deletion | Apps with accounts must offer deletion | No accounts. "Move to a new identity" rotates the identity; deleting the app removes all local data. |
| **1.1.6** VoIP / CallKit | No VoIP-only abuse | Calls are user-initiated 1:1 audio/video with CallKit + PushKit VoIP pushes only for real incoming calls. |
| Support URL / Marketing URL | Reachable support page | <https://github.com/dagmar-lewis/meshage/issues> (also linked in Settings → Help & safety). |

## App Review notes to include

- No login is required; the reviewer can create an identity on first launch and
  use the default relay.
- Two-device testing: scan the contact card QR on one device from "Add
  contact" on the other. Direct delivery works on the same Wi-Fi; relayed
  delivery works anywhere.
- Push notifications require an APNs-capable device; the app works without
  them.
- Report abuse: Profile → Safety → Report to relay operator; Block: Profile →
  Safety → Block contact.
- Groups are fan-out over pairwise E2E sessions, capped at 20 members.

## Pre-submission checklist

- [ ] `cd app && xcodegen generate && xcodebuild -scheme Meshage ...` succeeds.
- [ ] `PrivacyInfo.xcprivacy` present in both `Meshage.app` and the NSE bundle.
- [ ] App Store Connect privacy answers: "Data Not Collected".
- [ ] Export compliance answered: `ITSAppUsesNonExemptEncryption = false`.
- [ ] Age rating questionnaire completed.
- [ ] Support URL set to the GitHub issues page.
- [ ] Screenshots show no real phone numbers / identities.
