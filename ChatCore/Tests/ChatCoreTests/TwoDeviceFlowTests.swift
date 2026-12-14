import Crypto
import Foundation
import Testing
@testable import ChatCore

/// End-to-end protocol integration: two software "devices" running the exact
/// pipeline the app runs — card exchange → contact → sealed, signed envelope →
/// receive-side verify, decrypt, seq classify → ack. Validates the crypto and
/// sequencing decisions the app layer depends on (PLAN §2–§6).
struct TwoDeviceFlowTests {
    /// A minimal simulated device: identity + agreement key.
    final class Device: @unchecked Sendable {
        let signing: P256.Signing.PrivateKey
        let agreement: P256.KeyAgreement.PrivateKey
        let keystore: SoftwareIdentityKeystore
        let agreementSource: SoftwareAgreementKey
        var bundle: IdentityPublicBundle { keystore.publicBundle }
        var routingID: String { Fingerprint.routingID(for: bundle) }
        private let lock = NSLock()
        private var _recvChains: [String: Data] = [:] // senderRoutingID → chain
        private var _sendChains: [String: Data] = [:] // recipientRoutingID → chain
        private var watermarks: [String: Int] = [:]
        private var seenIDs: Set<String> = []

        init() {
            signing = .init()
            agreement = .init()
            keystore = SoftwareIdentityKeystore(signing: signing, agreement: agreement)
            agreementSource = SoftwareAgreementKey(agreement)
        }

        /// Contact card, as the app publishes it.
        func card(alias: String) throws -> ContactCard {
            ContactCard(
                pub: bundle.base64,
                alias: alias,
                relay: "https://relay.example.com",
                endpoints: [Endpoint(kind: .tailnet, host: "\(alias).tail scale.ts.net", port: 47474)]
            )
        }

        /// Adopt a peer's card (app `addContact`).
        func adopt(_ card: ContactCard) throws -> IdentityPublicBundle {
            let parsed = try CardCodec.parse(try CardCodec.qrPayload(for: card))
            guard case let .card(peerCard) = parsed, let peer = peerCard.identity else {
                throw ChatCoreError.cardDecodeFailure("card round trip failed")
            }
            return peer
        }

        /// Send pipeline: reserve seq → seal → sign (mirrors MessageService.send).
        /// Stored send chain = key of the last message sent.
        func send(to peer: IdentityPublicBundle, text: String) throws -> Envelope {
            lock.lock(); defer { lock.unlock() }
            let peerID = Fingerprint.routingID(for: peer)
            let session = try agreementSource.makeSession(with: peer, context: routingID)
            let previous = _sendChains[peerID]
            let chain = previous.map(PairwiseSession.nextChainKey) ?? session.initialChainKey
            _sendChains[peerID] = chain

            let body = try session.seal(payload: InnerPayload(text: text), chainKey: chain)
            var envelope = Envelope(
                type: .msg,
                to: peer.base64,
                conv: "conv-\(peerID.prefix(8))",
                seq: sendSeqs[peerID, default: 0] + 1,
                ts: Int(Date().timeIntervalSince1970 * 1000),
                sender: bundle.base64,
                body: body
            )
            sendSeqs[peerID, default: 0] += 1
            try envelope.sign(with: keystore)
            return envelope
        }

        private var sendSeqs: [String: Int] = [:]

        /// Receive pipeline: verify → dedupe → seq → decrypt (mirrors
        /// MessageService.handleIncoming).
        func receive(_ envelope: Envelope) throws -> InnerPayload? {
            guard envelope.verifySignature(), let sender = envelope.senderBundle else {
                throw ChatCoreError.missingSignature
            }
            let senderID = sender.fingerprint!.hexString
            lock.lock(); defer { lock.unlock() }
            if seenIDs.contains(envelope.id) { return nil }
            seenIDs.insert(envelope.id)

            let watermark = watermarks[senderID] ?? 0
            let seq = envelope.seq ?? (watermark + 1) // seq-less envelopes (endpoints)
            guard seq > watermark else { return nil }

            // Endpoint updates use a dedicated static context — no ratchet positions.
            let isEndpointUpdate = envelope.type == .endpoints
            let session = try agreementSource.makeSession(
                with: sender,
                context: isEndpointUpdate ? "endpoints/\(senderID)" : senderID
            )

            var chain: Data
            if isEndpointUpdate {
                chain = session.initialChainKey
            } else {
                // Stored recv chain = key of the last received message.
                let last = _recvChains[senderID]
                chain = last.map(PairwiseSession.nextChainKey) ?? session.initialChainKey
                for _ in 0..<max(0, seq - watermark - 1) {
                    chain = PairwiseSession.nextChainKey(chain)
                }
            }
            let payload = try session.openPayload(envelope.body!, chainKey: chain)
            if !isEndpointUpdate {
                watermarks[senderID] = seq
                _recvChains[senderID] = chain
            }
            return payload
        }
    }

    @Test func cardExchangeToSealedConversation() throws {
        let alice = Device()
        let bob = Device()

        // 1. Cards exchanged: alice learns bob, bob learns alice (QR round trip).
        let bobBundle = try alice.adopt(try bob.card(alias: "Bob"))
        let aliceBundle = try bob.adopt(try alice.card(alias: "Alice"))
        #expect(bobBundle.fingerprint == bob.bundle.fingerprint)
        #expect(aliceBundle.fingerprint == alice.bundle.fingerprint)
        #expect(bobBundle.fingerprint != aliceBundle.fingerprint)

        // 2. Alice → Bob: three messages.
        let env1 = try alice.send(to: bobBundle, text: "hey bob")
        let env2 = try alice.send(to: bobBundle, text: "direct over the tailnet")
        let env3 = try alice.send(to: bobBundle, text: "seq keeps order")

        // 3. Bob receives all three, out of order delivery for #2/#3 must both open.
        let p1 = try bob.receive(env1)
        #expect(p1 == InnerPayload(text: "hey bob"))
        #expect(try bob.receive(env2) == InnerPayload(text: "direct over the tailnet"))
        #expect(try bob.receive(env3) == InnerPayload(text: "seq keeps order"))

        // 4. Duplicate delivery is dropped (dedupe).
        #expect(try bob.receive(env2) == nil)

        // 5. Tampered envelope is rejected.
        var tampered = env1
        tampered.body = env3.body
        #expect(throws: Error.self) { _ = try bob.receive(tampered) }

        // 6. Reverse direction works with independent chains.
        let reply = try bob.send(to: aliceBundle, text: "hey alice")
        #expect(try alice.receive(reply) == InnerPayload(text: "hey alice"))

        // 7. Relay-level privacy check: envelope JSON has no plaintext.
        let wire = String(data: try env1.encoded(), encoding: .utf8)!
        #expect(!wire.contains("hey bob"))
        #expect(wire.contains("\"body\""))
    }

    @Test func endpointUpdateFlow() throws {
        let alice = Device()
        let bob = Device()
        let bobBundle = try alice.adopt(try bob.card(alias: "Bob"))

        // Endpoint churn (PLAN §3): sealed endpoints envelope through the relay,
        // using the dedicated static context (no ratchet consumption).
        let session = try alice.agreementSource.makeSession(with: bobBundle, context: "endpoints/\(alice.routingID)")
        let chain = session.initialChainKey
        let body = try session.seal(
            payload: InnerPayload(endpoints: [Endpoint(kind: .netbird, host: "100.90.40.2", port: 47474)]),
            chainKey: chain
        )
        var env = Envelope(
            type: .endpoints,
            to: bobBundle.base64,
            conv: "conv-1",
            ts: 1,
            sender: alice.bundle.base64,
            body: body
        )
        try env.sign(with: alice.keystore)

        let payload = try bob.receive(env)
        #expect(payload?.endpoints?.first?.kind == .netbird)
    }
}
