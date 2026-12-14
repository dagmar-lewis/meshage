import Foundation

/// A live, ordered-envelope transport to one peer. Implemented over
/// WebSocket-with-pinned-TLS in the app; faked in tests.
public protocol PeerTransport: Sendable {
    /// Send one envelope. Throws on connection failure.
    func send(_ envelope: Envelope) async throws
    /// Receive the next envelope (ordered).
    func receive() async throws -> Envelope
    /// Close the transport.
    func close() async
}

/// Dials one endpoint and, on success, returns a live transport. The connector
/// performs TLS verification: the peer cert's SPKI must hash to the contact's
/// fingerprint (pin, hostname-independent by design — PLAN §4).
public protocol EndpointConnector: Sendable {
    func connect(_ endpoint: Endpoint, pinnedFingerprint: Data) async throws -> any PeerTransport
}

/// Outcome of a dial attempt, for persistence and UI (PLAN §3 "remember what worked").
public struct DialOutcome: Sendable, Equatable {
    public enum Result: Sendable, Equatable {
        case connected(Endpoint)
        case failed(Endpoint, String)
    }
    public var result: Result
    /// Wall-clock duration of the attempt.
    public var elapsed: Duration

    public init(result: Result, elapsed: Duration) {
        self.result = result
        self.elapsed = elapsed
    }
}

/// Dialer strategy (PLAN §3): try the last-good endpoint first with a short
/// timeout, then race all remaining candidates in parallel; the first live
/// transport wins and losers are cancelled. Relay fallback is appended by the
/// caller when the contact has one.
public struct DialerPlan: Sendable {
    /// Timeout for the first (last-good) attempt.
    public var firstTimeout: Duration
    /// Timeout for each raced candidate.
    public var raceTimeout: Duration
    /// Called when a candidate connects — record as last-good for the contact.
    public var onConnected: (@Sendable (Endpoint, any PeerTransport) -> Void)?

    public init(
        firstTimeout: Duration = .seconds(3),
        raceTimeout: Duration = .seconds(8),
        onConnected: (@Sendable (Endpoint, any PeerTransport) -> Void)? = nil
    ) {
        self.firstTimeout = firstTimeout
        self.raceTimeout = raceTimeout
        self.onConnected = onConnected
    }

    /// Ordered candidate list: last-good endpoint first, then the rest in card
    /// order, de-duplicated.
    public static func candidates(
        contactEndpoints: [Endpoint],
        lastGood: Endpoint?,
        relayFallback: Endpoint? = nil
    ) -> [Endpoint] {
        var seen = Set<Endpoint>()
        var ordered: [Endpoint] = []
        func add(_ e: Endpoint?) {
            guard let e, seen.insert(e).inserted else { return }
            ordered.append(e)
        }
        add(lastGood)
        contactEndpoints.forEach { add($0) }
        add(relayFallback)
        return ordered
    }

    /// Dial the plan against a connector. Returns the first live transport and
    /// per-attempt outcomes.
    public func dial(
        connector: any EndpointConnector,
        pinnedFingerprint: Data,
        candidates: [Endpoint]
    ) async throws -> (transport: any PeerTransport, outcomes: [DialOutcome]) {
        var outcomes: [DialOutcome] = []
        var remaining = candidates
        guard !remaining.isEmpty else {
            throw ChatCoreError.invalidEndpoint("no candidate endpoints")
        }

        // Phase 1: last-good (or simply the first candidate) alone, short timeout.
        let first = remaining.removeFirst()
        let firstStart = ContinuousClock.now
        do {
            let transport = try await withTimeout(firstTimeout) {
                try await connector.connect(first, pinnedFingerprint: pinnedFingerprint)
            }
            onConnected?(first, transport)
            outcomes.append(DialOutcome(result: .connected(first), elapsed: ContinuousClock.now - firstStart))
            return (transport, outcomes)
        } catch {
            outcomes.append(
                DialOutcome(result: .failed(first, error.localizedDescription), elapsed: ContinuousClock.now - firstStart)
            )
        }

        // Phase 2: race the rest in parallel; first success wins, losers cancelled.
        guard !remaining.isEmpty else {
            throw ChatCoreError.transportClosed
        }
        return try await withThrowingTaskGroup(of: (Int, any PeerTransport, Duration).self) { group in
            let clock = ContinuousClock()
            for (index, endpoint) in remaining.enumerated() {
                group.addTask {
                    let start = clock.now
                    do {
                        let t = try await withTimeout(raceTimeout) {
                            try await connector.connect(endpoint, pinnedFingerprint: pinnedFingerprint)
                        }
                        return (index, t, clock.now - start)
                    } catch {
                        return (index, FailedTransport(error: error), clock.now - start)
                    }
                }
            }
            var successes: [Int: any PeerTransport] = [:]
            var index = 0
            for try await (i, transport, elapsed) in group {
                index += 1
                if let failed = transport as? FailedTransport {
                    outcomes.append(DialOutcome(result: .failed(remaining[i], failed.error.localizedDescription), elapsed: elapsed))
                    continue
                }
                onConnected?(remaining[i], transport)
                outcomes.append(DialOutcome(result: .connected(remaining[i]), elapsed: elapsed))
                successes[i] = transport
                if !successes.isEmpty {
                    // First winner is enough — stop waiting on the rest.
                    break
                }
            }
            group.cancelAll()
            guard let winnerKey = successes.keys.min(), let winner = successes[winnerKey] else {
                throw ChatCoreError.transportClosed
            }
            return (winner, outcomes)
        }
    }

    /// Placeholder transport that always throws — used so raced losers surface
    /// their failure in outcomes instead of swallowing it.
    private struct FailedTransport: PeerTransport {
        let error: Error
        func send(_ envelope: Envelope) async throws { throw error }
        func receive() async throws -> Envelope { throw error }
        func close() async {}
    }
}

/// Run an async operation with a hard timeout.
public func withTimeout<T: Sendable>(
    _ timeout: Duration,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw ChatCoreError.transportClosed
        }
        let result = try await group.next()!
        group.cancelAll()
        return result
    }
}
