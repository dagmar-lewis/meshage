import Foundation

/// One live relay connection — the seam between `RelayClient` and the network.
/// `RelaySocket` is the WebSocket implementation; tests drive the same client
/// over an in-memory wire that speaks to a real `RelayCore.WebSocketHub`.
protocol RelayWire: Sendable {
    var isOpen: Bool { get async }
    /// Open (or re-open) the connection. A live one is left untouched.
    func open(_ url: URL) async
    /// Close. Pending receives/pings resume with errors.
    func close() async
    /// Send one wire frame; throws when the write fails (connection dead).
    func send(_ data: Data) async throws
    /// Await the next frame. Throws on close/failure — the caller's loop ends.
    func receiveOnce() async throws -> Data
    /// Round-trip liveness probe with a hard deadline.
    func ping(timeout: Duration) async throws
}

/// One live relay WebSocket, owned by an actor so sends and receives are
/// serialized and every failure surfaces to the caller (PLAN-v5 §6.1).
///
/// Cancellation model: closing the socket (`close()`) is what unwinds pending
/// operations — `URLSessionWebSocketTask` callbacks fire with an error when the
/// task is cancelled, resuming continuations. Cancelling the *tasks awaiting*
/// the socket does nothing (checked continuations don't observe cancellation),
/// so teardown always goes through `close()`.
actor RelaySocket {
    enum SocketError: Error {
        case closed
        case pingTimeout
    }

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    /// Racing ping callback vs. its timeout — resumed exactly once.
    private var pendingPing: OnceContinuation?

    var isOpen: Bool { task != nil }

    /// Open (or re-open) the socket. A connected socket is left untouched.
    func open(_ url: URL) {
        guard task == nil else { return }
        let session = URLSession(configuration: .ephemeral)
        self.session = session
        let task = session.webSocketTask(with: url)
        self.task = task
        task.resume()
    }

    /// Close the socket. Pending receives/pings resume with errors.
    func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        pendingPing?.resume(.failure(SocketError.closed))
        pendingPing = nil
    }

    /// Send one wire frame; throws when the write fails (socket dead).
    func send(_ data: Data) async throws {
        guard let task else { throw SocketError.closed }
        let text = String(data: data, encoding: .utf8) ?? ""
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            task.send(.string(text)) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    /// Await the next frame. Throws on close/failure — the caller's loop ends.
    func receiveOnce() async throws -> Data {
        guard let task else { throw SocketError.closed }
        let message: URLSessionWebSocketTask.Message = try await withCheckedThrowingContinuation { cont in
            task.receive { result in
                switch result {
                case let .success(message): cont.resume(returning: message)
                case let .failure(error): cont.resume(throwing: error)
                }
            }
        }
        switch message {
        case let .string(text):
            return Data(text.utf8)
        case let .data(data):
            return data
        @unknown default:
            throw SocketError.closed
        }
    }

    /// Round-trip liveness probe with a hard deadline — a half-open socket
    /// fails here within `timeout` instead of silently eating messages.
    func ping(timeout: Duration) async throws {
        guard let task else { throw SocketError.closed }
        let box = OnceContinuation()
        pendingPing = box
        defer { pendingPing = nil }
        return try await withCheckedThrowingContinuation { cont in
            box.store(cont)
            task.sendPing { [weak box] error in
                if let error {
                    _ = box?.resume(.failure(error))
                } else {
                    _ = box?.resume(.success(()))
                }
            }
            Task.detached(priority: .utility) { [weak box] in
                try? await Task.sleep(for: timeout)
                _ = box?.resume(.failure(SocketError.pingTimeout))
            }
        }
    }
}

extension RelaySocket: RelayWire {}

/// Resume-once wrapper: `sendPing`'s completion and its timeout task race, and
/// a continuation must resume exactly once.
private final class OnceContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var resumed = false

    func store(_ cont: CheckedContinuation<Void, Error>) {
        lock.lock()
        if resumed {
            lock.unlock()
            cont.resume(throwing: RelaySocket.SocketError.closed)
            return
        }
        continuation = cont
        lock.unlock()
    }

    /// Returns false when someone already resumed it.
    @discardableResult
    func resume(_ result: Result<Void, Error>) -> Bool {
        lock.lock()
        guard !resumed else {
            lock.unlock()
            return false
        }
        resumed = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
        return true
    }
}
