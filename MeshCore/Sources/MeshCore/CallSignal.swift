import Foundation

/// One call-signaling message (M6). Travels as the sealed body of a `.call`
/// envelope over the same direct-first/relay-fallback transport as `.msg`,
/// but with its own HPKE context ("meshage/<v>/call") so signaling never
/// consumes hash-ratchet positions or conversation sequence numbers — call
/// signals are ephemeral, messages are a durable ordered log.
///
/// Identity binding for the media keys (M6 D3): the WebRTC DTLS certificate
/// fingerprint rides inside the *signed* signaling envelope (`dtls` field on
/// `.offer`/`.answer`), and each side verifies the received SDP's
/// `a=fingerprint` lines match that authenticated value before connecting —
/// the same pin-don't-trust model as SPKI-pinned TLS.
public struct CallSignal: Codable, Sendable, Equatable {
    /// What this signal does. Each call is a short state machine driven
    /// entirely by these.
    public enum Kind: String, Codable, Sendable {
        /// Caller → callee: SDP offer (ICE gathering complete, non-trickle v1).
        case offer
        /// Callee → caller: SDP answer, sent when the callee accepts.
        case answer
        /// Either side: extra ICE candidate (reserved for trickle upgrades;
        /// v1 offers/answers already carry complete candidates).
        case ice
        /// Either side: the call is over (hang up, ring timeout, cancel).
        case hangup
        /// Callee → caller: declined.
        case reject
        /// Callee → caller: declined because another call is active.
        case busy
    }

    /// Media offered/accepted. Audio is always on; `video` says whether the
    /// sender's side sends (and wants) video.
    public struct Media: Codable, Sendable, Equatable {
        public var video: Bool

        public init(video: Bool) {
            self.video = video
        }
    }

    /// Stable across the whole call — correlate answer/hangup to the call.
    public var callID: String
    public var kind: Kind
    public var media: Media
    /// Caller timestamp (ms since epoch) — staleness check for offers that
    /// sat in a relay inbox while the callee was offline.
    public var ts: Int64
    /// SDP (offer/answer). ICE gathering completes before sending (v1
    /// non-trickle), so candidates are embedded in the SDP.
    public var sdp: String?
    /// Sender's DTLS-SRTP certificate fingerprint from its own SDP
    /// (e.g. `"AB:CD:…"` hex, no algorithm prefix). Receivers verify the
    /// remote SDP carries exactly this value — binding media keys to the
    /// signed signaling identity (see type doc).
    public var dtls: String?
    /// Single ICE candidate, `.ice` only (JSON-encoded RTCIceCandidate-ish).
    public var candidate: String?

    public init(
        callID: String,
        kind: Kind,
        media: Media,
        ts: Int64,
        sdp: String? = nil,
        dtls: String? = nil,
        candidate: String? = nil
    ) {
        self.callID = callID
        self.kind = kind
        self.media = media
        self.ts = ts
        self.sdp = sdp
        self.dtls = dtls
        self.candidate = candidate
    }

    /// True when this offer sat in an inbox too long to ring (M6 staleness
    /// rule — receivers log a missed call instead of ringing).
    public func isStaleOffer(nowMs: Int64, tolerance: Int = ChatProtocol.staleCallSeconds) -> Bool {
        guard kind == .offer else { return false }
        return nowMs - ts > Int64(tolerance) * 1000
    }

    // MARK: SDP fingerprint helpers

    /// First DTLS fingerprint (`a=fingerprint:<alg> <hex>`) in an SDP blob,
    /// hex without the algorithm prefix — the value carried in `dtls`.
    public static func dtlsFingerprint(inSDP sdp: String) -> String? {
        for line in sdp.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("a=fingerprint:") else { continue }
            var parts = trimmed.dropFirst("a=fingerprint:".count).split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            return parts.removeLast().trimmingCharacters(in: .whitespaces).uppercased()
        }
        return nil
    }

    /// True when every `a=fingerprint` line in `sdp` matches `expected`
    /// (case-insensitive). An SDP with no fingerprint fails — no fingerprint
    /// means no DTLS, which is never acceptable on this transport.
    public static func sdpMatchesFingerprint(_ sdp: String, expected: String) -> Bool {
        let want = expected.trimmingCharacters(in: .whitespaces).uppercased()
        var found = false
        for line in sdp.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("a=fingerprint:") else { continue }
            guard let hex = trimmed.dropFirst("a=fingerprint:".count)
                .split(separator: " ", maxSplits: 1).last,
                hex.trimmingCharacters(in: .whitespaces).uppercased() == want else {
                return false
            }
            found = true
        }
        return found
    }
}

// MARK: - Seal / open helpers

public extension IdentityKeystore {
    /// Seal a `CallSignal` for a peer in the dedicated call context
    /// ("meshage/<v>/call") — distinct from the message context so signaling
    /// and message bodies are cryptographically separated even though both
    /// are HPKE-sealed to the same identity keys.
    func sealCallSignal(_ signal: CallSignal, to recipient: IdentityPublicBundle) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintext = try encoder.encode(signal)
        let sealed = try seal(plaintext, to: recipient, info: ChatCiphersuite.info("call"))
        return Data(sealed.base64.utf8) // body on the wire: base64 SealedBody
    }

    /// Open a `.call` envelope body sealed by `sealCallSignal`.
    func openCallSignal(_ body: Data) throws -> CallSignal {
        guard let base64 = String(data: body, encoding: .utf8),
              let sealed = SealedBody(base64: base64) else {
            throw MeshCoreError.invalidEnvelope("call body is not a sealed payload")
        }
        let plaintext = try open(sealed, info: ChatCiphersuite.info("call"))
        return try JSONDecoder().decode(CallSignal.self, from: plaintext)
    }
}
