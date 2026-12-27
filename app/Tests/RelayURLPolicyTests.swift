import MeshCore
import XCTest
@testable import Meshage

/// Pure helpers behind the any-URL contract (PLAN-v5 §3).
@MainActor
final class RelayURLPolicyTests: XCTestCase {
    func testPlainHTTPFallbackIsLimitedToLocalHosts() {
        // Local / private / CGNAT (Tailscale) hosts: an implicit-scheme relay
        // that fails TLS is reasonably retried as plain http.
        for host in [
            "localhost", "MacBook.local", "nas.lan", "box.home.arpa",
            "127.0.0.1", "10.1.2.3", "172.16.0.5", "172.31.255.1", "192.168.0.10",
            "169.254.3.4", "100.64.0.7", "100.100.100.100",
            "[fd00::1]", "fe80::1", "::1",
        ] {
            XCTAssertTrue(RelayClient.isPlainHTTPFallbackAllowed(host), host)
        }
        // Public names and addresses: a TLS failure is an honest error to
        // surface, never a silent downgrade.
        for host in [
            "relay.example.com", "chat.example.org", "8.8.8.8", "1.1.1.1",
            "172.15.0.1", "172.32.0.1", "192.169.0.1", "100.63.0.1", "100.128.0.1",
            "", nil,
        ] {
            XCTAssertFalse(RelayClient.isPlainHTTPFallbackAllowed(host), host ?? "nil")
        }
    }

    func testRelayURLNormalizationMatchesTheBaseKeyClientsAreGroupedBy() {
        // Contacts' card relay URLs and the saved relay URL both go through
        // RelayURL.normalize before they are compared (cross-relay routing).
        XCTAssertEqual(RelayURL.normalize("https://relay.example.com/")?.baseURL, "https://relay.example.com")
        XCTAssertEqual(RelayURL.normalize("relay.example.com")?.baseURL, "https://relay.example.com")
        XCTAssertEqual(RelayURL.normalize("http://192.168.1.10:8080")?.baseURL, "http://192.168.1.10:8080")
    }
}
