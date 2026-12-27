import Foundation
import MeshCore

/// Which wake-up the gateway should send (M6): a new-message alert or a
/// PushKit VoIP push for an incoming call. Wire strings match the gateway's
/// `/push` body contract.
public enum PushNotifyKind: String, Sendable {
    case alert
    case voip
}

/// What the relay knows about a push beyond "someone has mail". Everything
/// here is opaque to the relay: `preview` is the sender's sealed
/// `Envelope.push` (never read, only forwarded) and `conv` is the envelope's
/// conversation id, already visible to the relay, carried so a tap can open
/// the right thread.
public struct PushContext: Sendable, Equatable {
    public var preview: String?
    public var conv: String?

    public init(preview: String? = nil, conv: String? = nil) {
        self.preview = preview
        self.conv = conv
    }

    public static let none = PushContext()
}

/// Notifies the push gateway (PLAN §8) that an offline identity has queued
/// mail (or is being called, M6), and forwards app-registered push tokens to
/// the gateway's `/register` (PLAN-v5 §5.5 — the binding is authenticated on
/// the relay socket, so a client can only register tokens for itself).
public protocol PushNotifying: Sendable {
    /// Fire-and-forget: implementations must never throw into the routing
    /// path and should return immediately (do the network work in a Task).
    func notifyOffline(routingID: String, kind: PushNotifyKind, context: PushContext) async
    /// Bind a push token (kind "alert" or "voip") to an authenticated identity.
    func registerToken(routingID: String, token: RelayPushToken) async
}

public extension PushNotifying {
    /// Queued user mail with no sealed preview — the content-free form.
    func notifyOffline(routingID: String, kind: PushNotifyKind) async {
        await notifyOffline(routingID: routingID, kind: kind, context: .none)
    }
}

/// No-op hook used when `RELAY_PUSH_GATEWAY_URL` is unset.
public struct NoopPushNotifier: PushNotifying {
    public init() {}
    public func notifyOffline(routingID: String, kind: PushNotifyKind, context: PushContext) async {}
    public func registerToken(routingID: String, token: RelayPushToken) async {}
}
