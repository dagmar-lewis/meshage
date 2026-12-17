import Testing
import Foundation
@testable import MeshCore

/// The any-URL contract (PLAN-v5 §3): whatever the operator types — bare
/// host, IP, port, any scheme — normalizes to one canonical base.
@Suite struct RelayURLTests {

    @Test func bareHostsDefaultToHTTPS() {
        #expect(RelayURL.normalize("chat.example.com")?.baseURL == "https://chat.example.com")
        #expect(RelayURL.normalize("  chat.example.com  ")?.baseURL == "https://chat.example.com")
        #expect(RelayURL.normalize("chat.example.com")?.schemeExplicit == false)
        // Single-label MagicDNS names are valid.
        #expect(RelayURL.normalize("my-box")?.baseURL == "https://my-box")
    }

    @Test func hostWithPortKeepsPort() {
        #expect(RelayURL.normalize("192.168.1.10:8080")?.baseURL == "https://192.168.1.10:8080")
        #expect(RelayURL.normalize("192.168.1.10:8080")?.schemeExplicit == false)
    }

    @Test func explicitHTTPPreserved() {
        let n = RelayURL.normalize("http://192.168.1.10:8080")
        #expect(n?.baseURL == "http://192.168.1.10:8080")
        #expect(n?.schemeExplicit == true)
        #expect(n?.webSocketURL == "ws://192.168.1.10:8080/ws")
    }

    @Test func wsSchemesMapToHTTP() {
        #expect(RelayURL.normalize("wss://chat.example.com")?.baseURL == "https://chat.example.com")
        #expect(RelayURL.normalize("ws://10.0.0.2:9000")?.baseURL == "http://10.0.0.2:9000")
        #expect(RelayURL.normalize("WS://10.0.0.2:9000")?.baseURL == "http://10.0.0.2:9000")
    }

    @Test func defaultPortsAreDropped() {
        #expect(RelayURL.normalize("https://chat.example.com:443")?.baseURL == "https://chat.example.com")
        #expect(RelayURL.normalize("http://host.example:80")?.baseURL == "http://host.example")
        #expect(RelayURL.normalize("https://chat.example.com:8443")?.baseURL == "https://chat.example.com:8443")
    }

    @Test func trailingSlashesAndPathsAreDropped() {
        #expect(RelayURL.normalize("https://chat.example.com/")?.baseURL == "https://chat.example.com")
        #expect(RelayURL.normalize("https://chat.example.com/some/prefix?x=1")?.baseURL == "https://chat.example.com")
    }

    @Test func userInfoStripped() {
        #expect(RelayURL.normalize("https://user:pass@chat.example.com")?.baseURL == "https://chat.example.com")
    }

    @Test func tsNetAndLocalNamesPassThrough() {
        #expect(RelayURL.normalize("https://my-node.tail-scale.ts.net")?.baseURL == "https://my-node.tail-scale.ts.net")
        #expect(RelayURL.normalize("my-imac.local:8080")?.baseURL == "https://my-imac.local:8080")
    }

    @Test func ipv6Bracketed() {
        #expect(RelayURL.normalize("fd7a:115c:a1e0::1")?.baseURL == "https://[fd7a:115c:a1e0::1]")
        #expect(RelayURL.normalize("[fd7a:115c:a1e0::1]:8080")?.baseURL == "https://[fd7a:115c:a1e0::1]:8080")
    }

    @Test func garbageRejected() {
        #expect(RelayURL.normalize("") == nil)
        #expect(RelayURL.normalize("   ") == nil)
        #expect(RelayURL.normalize("ftp://host") == nil)
        #expect(RelayURL.normalize("https://") == nil)
        #expect(RelayURL.normalize("ht!tp://host") == nil)
        // A space can't be a host.
        #expect(RelayURL.normalize("hello world") == nil)
    }

    @Test func derivedWebSocketEndpoint() {
        #expect(RelayURL.normalize("https://chat.example.com")?.webSocketURL == "wss://chat.example.com/ws")
    }
}
