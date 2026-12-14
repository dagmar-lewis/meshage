import Foundation
import Testing
@testable import ChatCore

/// Shared test helpers.
enum TestFactory {
    static func keystore() -> SoftwareIdentityKeystore { SoftwareIdentityKeystore() }

    static func envelope(from sender: SoftwareIdentityKeystore, to recipient: IdentityPublicBundle) throws -> Envelope {
        var env = Envelope(
            type: .msg,
            to: recipient.base64,
            conv: UUID().uuidString,
            seq: 1,
            ts: 1_700_000_000_000,
            sender: sender.publicBundle.base64,
            body: Data("hello".utf8)
        )
        try env.sign(with: sender)
        return env
    }
}
