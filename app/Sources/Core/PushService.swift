import Foundation

/// APNs device-token registration with the push gateway (PLAN §8). The push
/// itself is content-free ("New message") — the app wakes and pulls.
@MainActor
final class PushService: ObservableObject {
    let store: ChatStore

    init(store: ChatStore) {
        self.store = store
    }

    /// Called when APNs hands us a device token.
    func registerDeviceToken(_ tokenData: Data) {
        let token = tokenData.map { String(format: "%02x", $0) }.joined()
        store.setSetting("push.token", token)
        pushTokenRegistration(token: token)
    }

    func pushTokenRegistration(token: String) {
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
        ])

        URLSession.shared.dataTask(with: request).resume()
    }
}
