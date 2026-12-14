import Crypto
import Foundation
import Testing
@testable import MeshCore

struct BlobCryptoTests {
    struct PeerPair {
        let a: SoftwareIdentityKeystore
        let aAgree: SoftwareAgreementKey
        let b: SoftwareIdentityKeystore
        let bAgree: SoftwareAgreementKey
    }

    private func makePair() -> PeerPair {
        let aAgree = P256.KeyAgreement.PrivateKey()
        let bAgree = P256.KeyAgreement.PrivateKey()
        return PeerPair(
            a: SoftwareIdentityKeystore(signing: .init(), agreement: aAgree),
            aAgree: SoftwareAgreementKey(aAgree),
            b: SoftwareIdentityKeystore(signing: .init(), agreement: bAgree),
            bAgree: SoftwareAgreementKey(bAgree)
        )
    }

    @Test func roundTrip() throws {
        let pair = makePair()
        let blobID = UUID().uuidString
        let key = try pair.aAgree.blobKey(with: pair.b.publicBundle, blobID: blobID)
        let data = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0) })

        let encrypted = try BlobCrypto.encrypt(data, key: key)
        #expect(encrypted != data)
        #expect(Data(SHA256.hash(data: encrypted)).hexString.count == 64)
        #expect(try BlobCrypto.decrypt(encrypted, key: key) == data)
    }

    @Test func bothSidesDeriveSameKey() throws {
        let pair = makePair()
        let blobID = "same-blob"
        let k1 = try pair.aAgree.blobKey(with: pair.b.publicBundle, blobID: blobID)
        let k2 = try pair.bAgree.blobKey(with: pair.a.publicBundle, blobID: blobID)
        let data = Data("attachment bytes".utf8)
        let encrypted = try BlobCrypto.encrypt(data, key: k1)
        #expect(try BlobCrypto.decrypt(encrypted, key: k2) == data)
    }

    @Test func blobIDBindsTheKey() throws {
        let pair = makePair()
        let data = Data("x".utf8)
        let encrypted = try BlobCrypto.encrypt(
            data,
            key: try pair.aAgree.blobKey(with: pair.b.publicBundle, blobID: "blob-1")
        )
        #expect(throws: Error.self) {
            _ = try BlobCrypto.decrypt(
                encrypted,
                key: try pair.aAgree.blobKey(with: pair.b.publicBundle, blobID: "blob-2")
            )
        }
    }
}
