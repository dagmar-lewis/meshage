import Foundation

/// Relay handshake helpers (PLAN-v5 §3): the relay's challenge is SIGNED by a
/// relay identity key, so a client can pin the relay (trust on first use) and
/// keep authenticating it even over a plain-`ws://` relay where TLS gives no
/// assurance. Unupdated clients ignore the extra `sender`/`sig`/`pow` fields
/// and keep working.
public enum RelayHandshake {
    /// Build the relay's challenge: `Envelope(type: .hello, body: nonce)`,
    /// plus the relay bundle, its signature, the PoW difficulty it demands,
    /// and (after a deliberate rotation) the signed rotation chain.
    public static func challenge(
        nonce: Data,
        powDifficulty: Int = 0,
        signer: (any IdentityKeystore)? = nil,
        rotationChain: [RelayRotationLink] = []
    ) throws -> Envelope {
        var envelope = Envelope(
            type: .hello,
            sender: signer?.publicBundle.base64,
            body: nonce,
            pow: powDifficulty > 0 ? powDifficulty : nil,
            relayRotations: rotationChain.isEmpty ? nil : rotationChain
        )
        if let signer {
            try envelope.sign(with: signer)
        }
        return envelope
    }

    /// Verify a challenge against `pinned` (TOFU). Returns the relay's bundle
    /// when the challenge is signed and valid; nil when it is unsigned.
    /// - Throws: `RelayHandshakeError.nonceMismatch` when the body is not the
    ///   expected nonce, `RelayHandshakeError.signatureInvalid` for a bad
    ///   signature, `RelayHandshakeError.identityChanged` when a pin exists and
    ///   the relay presented a different key.
    /// An unsigned challenge returns nil; the caller decides whether an
    /// existing pin makes that unacceptable (`RelayHandshakeError.unsignedWithPin`).
    public static func verifyChallenge(_ challenge: Envelope, expectedNonce: Data?, pinned: IdentityPublicBundle?) throws -> IdentityPublicBundle? {
        guard challenge.type == .hello else {
            throw RelayHandshakeError.notAChallenge
        }
        if let expectedNonce, challenge.body != expectedNonce {
            throw RelayHandshakeError.nonceMismatch
        }
        guard let bundle = challenge.senderBundle, challenge.sig != nil else {
            return nil
        }
        guard challenge.verifySignature() else {
            throw RelayHandshakeError.signatureInvalid
        }
        if let pinned, pinned != bundle {
            // A deliberate key rotation carries a chain signed by the pinned
            // key (and each successor). Follow it if valid; otherwise this is
            // a changed identity and pinned clients must halt.
            let chain = challenge.relayRotations ?? []
            guard RelayRotation.verify(links: chain, pinned: pinned, current: bundle) else {
                throw RelayHandshakeError.identityChanged
            }
        }
        return bundle
    }

    /// Build the client's signed hello: echo the challenge nonce, optionally
    /// with a proof-of-work solution for it.
    public static func hello(nonce: Data, sender: IdentityPublicBundle, powNonce: Data? = nil) -> Envelope {
        Envelope(
            type: .hello,
            sender: sender.base64,
            body: nonce,
            powNonce: powNonce?.base64EncodedString()
        )
    }

    /// The PoW `subject` for an identity: its bundle's canonical base64 bytes.
    public static func powSubject(for sender: IdentityPublicBundle) -> Data {
        Data(sender.base64.utf8)
    }
}

public enum RelayHandshakeError: Error, Equatable {
    case notAChallenge
    case nonceMismatch
    case signatureInvalid
    case identityChanged
    /// A relay is pinned but presented an unsigned challenge — a downgrade.
    case unsignedWithPin
    /// The relay demanded proof of work this client could not satisfy.
    case powRejected
}

extension RelayHandshakeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notAChallenge: return "Relay handshake was not a challenge"
        case .nonceMismatch: return "Relay challenge nonce mismatch"
        case .signatureInvalid: return "Relay identity signature is invalid"
        case .identityChanged: return "This relay presented a different identity than the one pinned on first contact"
        case .unsignedWithPin: return "This relay stopped signing its handshake"
        case .powRejected: return "The relay rejected the proof of work"
        }
    }
}
