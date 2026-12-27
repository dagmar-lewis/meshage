import Foundation
import MeshCore

/// Result of an in-app relay health check (Settings → Relay → Test connection).
struct RelayHealthResult: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case reachable(version: Int?, latencyMs: Int)
        case unreachable(String)
    }

    let status: Status

    var isReachable: Bool {
        if case .reachable = status { return true }
        return false
    }

    var summary: String {
        switch status {
        case let .reachable(version, latencyMs):
            let versionText = version.map { " · protocol v\($0)" } ?? ""
            return "Reachable · \(latencyMs) ms\(versionText)"
        case let .unreachable(reason):
            return "Unreachable · \(reason)"
        }
    }
}

/// Probes `<relay>/health` with a short timeout. Injected transport keeps it
/// testable without sockets.
enum RelayHealthProbe {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static func probe(
        baseURL: URL,
        timeout: TimeInterval = 6,
        transport: Transport? = nil
    ) async -> RelayHealthResult {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        components?.path = "/health"
        guard let url = components?.url else {
            return RelayHealthResult(status: .unreachable("bad relay URL"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let started = ContinuousClock.now
        do {
            let data: Data
            let response: URLResponse
            if let transport {
                (data, response) = try await transport(request)
            } else {
                (data, response) = try await URLSession.shared.data(for: request)
            }
            let elapsed = ContinuousClock.now - started
            let latency = Int(elapsed.components.seconds * 1000)
                + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
            guard let http = response as? HTTPURLResponse else {
                return RelayHealthResult(status: .unreachable("not an HTTP response"))
            }
            guard (200..<300).contains(http.statusCode) else {
                return RelayHealthResult(status: .unreachable("HTTP \(http.statusCode)"))
            }
            struct Health: Decodable {
                let ok: Bool?
                let version: Int?
            }
            let decoded = try? JSONDecoder().decode(Health.self, from: data)
            if let decoded, decoded.ok == false {
                return RelayHealthResult(status: .unreachable("relay reported not ok"))
            }
            return RelayHealthResult(status: .reachable(version: decoded?.version, latencyMs: max(0, latency)))
        } catch {
            return RelayHealthResult(status: .unreachable(Self.shortReason(error)))
        }
    }

    private static func shortReason(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut: return "timed out"
            case NSURLErrorCannotFindHost: return "host not found"
            case NSURLErrorCannotConnectToHost: return "connection refused"
            case NSURLErrorNotConnectedToInternet: return "no internet"
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
                return "TLS handshake failed"
            default: break
            }
        }
        return ns.localizedDescription
    }
}
