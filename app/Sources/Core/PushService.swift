import CallKit
import Foundation
import PushKit

/// APNs device-token registration with the push gateway (PLAN §8). The push
/// itself is content-free ("New message") — the app wakes and pulls.
///
/// M6 D5 adds PushKit VoIP: a *second*, separate token (PushKit issues its
/// own) registered under kind "voip". VoIP pushes wake a killed app for
/// incoming calls; Apple requires the app to then report the call to CallKit
/// promptly — `CallService` does that when the offer arrives over the relay.
@MainActor
final class PushService: ObservableObject {
    let store: ChatStore
    /// Fired on a VoIP push so the composition root can start services and
    /// tell CallService a call is coming.
    var incomingVoIPPush: ((String?) -> Void)?

    private var voipRegistry: PKPushRegistry?
    /// PKPushRegistry.delegate is weak — keep our delegate alive.
    private var voipDelegate: VoIPDelegate?

    init(store: ChatStore) {
        self.store = store
    }

    /// Called when APNs hands us a device token.
    func registerDeviceToken(_ tokenData: Data) {
        let token = tokenData.map { String(format: "%02x", $0) }.joined()
        store.setSetting("push.token", token)
        pushTokenRegistration(token: token, kind: "alert")
    }

    /// Register for PushKit VoIP pushes (M6). Idempotent; call at startup.
    func registerVoIP() {
        guard voipRegistry == nil else { return }
        let registry = PKPushRegistry(queue: .main)
        let delegate = VoIPDelegate(service: self)
        registry.delegate = delegate
        registry.desiredPushTypes = [PKPushType.voIP]
        voipDelegate = delegate
        voipRegistry = registry
    }

    /// v5: push tokens bind over the authenticated relay socket (relayPushToken →
    /// gateway /register, PLAN-v5 §5.5) — the app never sees the gateway URL.
    /// Set by the composition root; when nil the legacy direct-HTTP path runs.
    var relayTokenSender: ((_ kind: String, _ token: String) -> Void)?

    func pushTokenRegistration(token: String, kind: String) {
        if let relayTokenSender {
            relayTokenSender(kind, token)
            return
        }
        guard let routingID = UserDefaults.standard.string(forKey: "identity.routingID"),
              let gatewayURL = store.setting("push.gatewayURL") else { return }

        var components = URLComponents(string: gatewayURL)
        components?.path = "/register"
        guard let url = components?.url else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode([
            "routingID": routingID,
            "token": token,
            "kind": kind,
        ])

        URLSession.shared.dataTask(with: request).resume()
    }

    /// PushKit VoIP credential → gateway (kind "voip", separate token space).
    /// Internal (not private): the same-file PushKit delegate calls it across
    /// type boundaries.
    func registerVoIPToken(_ tokenData: Data) {
        let token = tokenData.map { String(format: "%02x", $0) }.joined()
        store.setSetting("push.voipToken", token)
        pushTokenRegistration(token: token, kind: "voip")
    }

    func handleVoIPPush(payload: PKPushPayload) {
        // Content-free payload: at most a callID under "c" for correlation.
        let callID = (payload.dictionaryPayload["aps"] as? [String: Any]).flatMap { dict in
            dict["c"] as? String
        } ?? (payload.dictionaryPayload["c"] as? String)
        incomingVoIPPush?(callID)
    }
}

/// PKPushRegistryDelegate lives off PushKit's queue; hops to the main-actor
/// service. Kept as a separate NSObject because PushKit delegates are ObjC.
private final class VoIPDelegate: NSObject, PKPushRegistryDelegate {
    private weak var service: PushService?

    init(service: PushService) {
        self.service = service
        super.init()
    }

    func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
        let data = credentials.token
        Task { @MainActor in
            self.service?.registerVoIPToken(data)
        }
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        // Token rotated/invalid — a fresh one arrives via didUpdate on next launch.
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        Task { @MainActor in
            self.service?.handleVoIPPush(payload: payload)
            completion()
        }
    }
}
