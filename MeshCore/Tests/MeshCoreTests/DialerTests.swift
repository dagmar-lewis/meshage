import Crypto
import Foundation
import Testing
@testable import MeshCore

struct DialerTests {
    /// Connector that succeeds for endpoints whose host contains "good"
    /// (with the given latency), fails otherwise.
    final class MockConnector: EndpointConnector, @unchecked Sendable {
        let latency: Duration
        let successHosts: Set<String>
        private let lock = NSLock()
        private var _attempts: [Endpoint] = []

        init(latency: Duration = .milliseconds(10), successHosts: Set<String>) {
            self.latency = latency
            self.successHosts = successHosts
        }

        var attempts: [Endpoint] {
            lock.lock(); defer { lock.unlock() }
            return _attempts
        }

        func connect(_ endpoint: Endpoint, pinnedFingerprint: Data) async throws -> any PeerTransport {
            record(endpoint)
            try await Task.sleep(for: latency)
            if successHosts.contains(endpoint.host) {
                return MockTransport()
            }
            throw MeshCoreError.transportClosed
        }

        private func record(_ endpoint: Endpoint) {
            lock.lock(); defer { lock.unlock() }
            _attempts.append(endpoint)
        }
    }

    struct MockTransport: PeerTransport {
        func send(_ envelope: Envelope) async throws {}
        func receive() async throws -> Envelope { Envelope(type: .hello) }
        func close() async {}
    }

    let pinned = Data(repeating: 0xAB, count: 32)

    @Test func candidateOrderingDedupesAndPutsLastGoodFirst() {
        let tail = Endpoint(kind: .tailnet, host: "a.ts.net", port: 47474)
        let lan = Endpoint(kind: .lan, host: "192.168.1.2", port: 47474)
        let relay = Endpoint(kind: .public, host: "relay.example.com", port: 443)

        let candidates = DialerPlan.candidates(
            contactEndpoints: [tail, lan],
            lastGood: lan,
            relayFallback: relay
        )

        #expect(candidates == [lan, tail, relay])

        // No last-good → card order, relay last.
        let plain = DialerPlan.candidates(contactEndpoints: [tail, lan], lastGood: nil, relayFallback: relay)
        #expect(plain == [tail, lan, relay])
    }

    @Test func lastGoodWinsFastPath() async throws {
        let good = Endpoint(kind: .tailnet, host: "good.ts.net")
        let slow = Endpoint(kind: .lan, host: "also-good-lan")
        let connector = MockConnector(successHosts: ["good.ts.net", "also-good-lan"])

        let plan = DialerPlan()
        let (transport, outcomes) = try await plan.dial(
            connector: connector,
            pinnedFingerprint: pinned,
            candidates: [good, slow]
        )

        _ = transport
        #expect(outcomes.count == 1)
        #expect(outcomes[0].result == .connected(good))
        #expect(connector.attempts == [good]) // never raced the second
    }

    @Test func racesWhenFirstFails() async throws {
        let dead = Endpoint(kind: .tailnet, host: "dead.ts.net")
        let good1 = Endpoint(kind: .lan, host: "good-lan-1")
        let good2 = Endpoint(kind: .netbird, host: "good-netbird")
        let connector = MockConnector(successHosts: ["good-lan-1", "good-netbird"])

        let plan = DialerPlan()
        let (transport, outcomes) = try await plan.dial(
            connector: connector,
            pinnedFingerprint: pinned,
            candidates: [dead, good1, good2]
        )

        _ = transport
        // All three attempted; one connected outcome among results.
        #expect(connector.attempts.count == 3)
        #expect(outcomes.contains { if case .connected = $0.result { return true } else { return false } })
        #expect(outcomes.first?.result == .failed(dead, MeshCoreError.transportClosed.localizedDescription))
    }

    @Test func allFailThrows() async throws {
        let dead1 = Endpoint(kind: .tailnet, host: "dead-1")
        let dead2 = Endpoint(kind: .lan, host: "dead-2")
        let connector = MockConnector(successHosts: [])

        let plan = DialerPlan()
        do {
            _ = try await plan.dial(connector: connector, pinnedFingerprint: pinned, candidates: [dead1, dead2])
            Issue.record("expected throw")
        } catch {
            // expected
        }
    }

    @Test func noCandidatesThrows() async {
        let plan = DialerPlan()
        do {
            _ = try await plan.dial(
                connector: MockConnector(successHosts: []),
                pinnedFingerprint: pinned,
                candidates: []
            )
            Issue.record("expected throw")
        } catch {
            // expected
        }
    }

    @Test func onConnectedCallbackFires() async throws {
        let good = Endpoint(kind: .tailnet, host: "good.ts.net")
        let recorded = Locked<Endpoint?>(nil)
        let plan = DialerPlan(onConnected: { endpoint, _ in
            recorded.set(endpoint)
        })
        let connector = MockConnector(successHosts: ["good.ts.net"])
        _ = try await plan.dial(connector: connector, pinnedFingerprint: pinned, candidates: [good])
        #expect(recorded.get() == good)
    }
}

/// Tiny mutex wrapper for values touched from concurrent closures in tests.
final class Locked<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()

    init(_ initial: T) { value = initial }

    func get() -> T {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set(_ newValue: T) {
        lock.lock(); defer { lock.unlock() }
        value = newValue
    }
}

struct SequencingTests {
    @Test func allocatorIsMonotonicPerConversation() {
        let alloc = SeqAllocator()
        #expect(alloc.nextSeq(conversation: "c1") == 1)
        #expect(alloc.nextSeq(conversation: "c1") == 2)
        #expect(alloc.nextSeq(conversation: "c2") == 1)
        #expect(alloc.nextSeq(conversation: "c1") == 3)
    }

    @Test func classify() {
        #expect(Sequencing.classify(incoming: 1, watermark: 0) == .ok)
        #expect(Sequencing.classify(incoming: 5, watermark: 2) == .gap(expected: 3, got: 5))
        #expect(Sequencing.classify(incoming: 2, watermark: 2) == .duplicate)
        #expect(Sequencing.classify(incoming: 1, watermark: 2) == .duplicate)
    }

    @Test func chunkingRoundTrip() throws {
        let blobID = UUID().uuidString
        var data = Data()
        for i in 0..<600_000 { data.append(UInt8(truncatingIfNeeded: i)) }

        let chunks = Chunker.split(data, blobID: blobID)
        #expect(chunks.count == 3) // 600k / 256k → 3

        let assembler = BlobAssembler(blobID: blobID, totalChunks: chunks.count)
        for chunk in chunks { try assembler.add(chunk) }
        let out = try assembler.assemble()
        #expect(out == data)
    }

    @Test func assemblerVerifiesSHA256() throws {
        let blobID = UUID().uuidString
        let data = Data(repeating: 0x42, count: 300_000)
        let chunks = Chunker.split(data, blobID: blobID)
        let sha = Data(SHA256.hash(data: data)).hexString

        let assembler = BlobAssembler(blobID: blobID, totalChunks: chunks.count)
        for chunk in chunks { try assembler.add(chunk) }
        let out = try assembler.assemble(expectedSHA256: sha)
        #expect(out == data)

        // Wrong hash must fail.
        #expect(throws: Error.self) {
            _ = try assembler.assemble(expectedSHA256: String(repeating: "00", count: 32))
        }
    }

    @Test func duplicateChunkRejected() throws {
        let blobID = UUID().uuidString
        let data = Data(repeating: 1, count: 300_000)
        let chunks = Chunker.split(data, blobID: blobID)
        let assembler = BlobAssembler(blobID: blobID, totalChunks: chunks.count)
        try assembler.add(chunks[0])
        #expect(throws: Error.self) { try assembler.add(chunks[0]) }
    }
}
