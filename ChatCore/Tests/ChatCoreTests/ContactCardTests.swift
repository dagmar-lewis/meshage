import Foundation
import Testing
@testable import ChatCore

struct ContactCardTests {
    @Test func qrPayloadRoundTrip() throws {
        let alice = TestFactory.keystore()
        let card = ContactCard(
            pub: alice.publicBundle.base64,
            alias: "Alice",
            relay: "https://relay.example.com",
            endpoints: [
                Endpoint(kind: .tailnet, host: "alice-chat.tail1234.ts.net", port: 47474),
                Endpoint(kind: .lan, host: "192.168.1.20", port: 47474),
            ],
            tailscaleInvite: "https://login.tailscale.com/admin/invite/abc"
        )

        let qr = try CardCodec.qrPayload(for: card)
        #expect(qr.hasPrefix("p2pchat://card?d="))

        guard case let .card(parsed) = try CardCodec.parse(qr) else {
            Issue.record("expected .card")
            return
        }
        #expect(parsed == card)
        #expect(parsed.alias == "Alice")
        #expect(parsed.endpoints.count == 2)
        #expect(parsed.identity?.fingerprint == alice.publicBundle.fingerprint)
    }

    @Test func parseShortLink() throws {
        let result = try CardCodec.parse("https://cards.example.com/c/8ZkQ")
        guard case let .link(url) = result else {
            Issue.record("expected .link")
            return
        }
        #expect(url.absoluteString == "https://cards.example.com/c/8ZkQ")
    }

    @Test func parseBareJSON() throws {
        let alice = TestFactory.keystore()
        let card = ContactCard(pub: alice.publicBundle.base64, alias: "Bob")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = String(data: try encoder.encode(card), encoding: .utf8)!

        guard case let .card(parsed) = try CardCodec.parse(json) else {
            Issue.record("expected .card")
            return
        }
        #expect(parsed == card)
    }

    @Test func garbageRejected() {
        #expect(throws: Error.self) { _ = try CardCodec.parse("p2pchat://card?d=!!!") }
        #expect(throws: Error.self) { _ = try CardCodec.parse("p2pchat://card?d=eyJub25zZW5zZSI6MX0") }
        #expect(throws: Error.self) { _ = try CardCodec.parse("") }
    }

    @Test func invalidCardStructuresRejected() throws {
        // Malformed identity bundle.
        let bad = """
        {"v":2,"pub":"!!!notbase64","alias":"X","endpoints":[]}
        """
        #expect(throws: Error.self) { _ = try CardCodec.parse(bad) }

        // Empty alias.
        let alice = TestFactory.keystore()
        let noAlias = """
        {"v":2,"pub":"\(alice.publicBundle.base64)","alias":"","endpoints":[]}
        """
        #expect(throws: Error.self) { _ = try CardCodec.parse(noAlias) }
    }

    @Test func fetchViaShortLink() async throws {
        let card = ContactCard(pub: TestFactory.keystore().publicBundle.base64, alias: "Carla")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = try encoder.encode(card)

        StubCardProtocol.body = body
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubCardProtocol.self]
        let session = URLSession(configuration: config)

        // CardCodec.fetch uses URLSession.shared; route through the stub by
        // temporarily swapping the shared config is not possible, so exercise
        // the same decode path the fetcher uses after a successful response.
        let url = URL(string: "https://cards.example.com/c/abc")!
        let (data, _) = try await session.data(from: url)
        let parsed = try CardCodec.decodeJSONForTest(data)
        #expect(parsed == card)
    }
}

/// URLProtocol stub serving the card JSON for any request.
final class StubCardProtocol: URLProtocol {
    nonisolated(unsafe) static var body: Data?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let body = Self.body else { return }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension CardCodec {
    /// Test hook: the decode step `fetch` performs after downloading a hosted card.
    static func decodeJSONForTest(_ data: Data) throws -> ContactCard {
        if let text = String(data: data, encoding: .utf8), text.contains("\"pub\"") {
            return try decodeJSON(data)
        }
        return try decodeBase64URL(String(data: data, encoding: .utf8) ?? "")
    }
}
