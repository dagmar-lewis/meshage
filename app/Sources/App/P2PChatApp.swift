import SwiftUI
import UserNotifications

/// Composition root: database, identity, messaging, push.
@MainActor
final class AppEnvironment: ObservableObject {
    let database: AppDatabase
    let store: ChatStore
    let identity: IdentityManager
    let messages: MessageService
    let push: PushService

    init() {
        do {
            database = try AppDatabase.shared()
        } catch {
            fatalError("Database failed to open: \(error)")
        }
        identity = IdentityManager.shared
        store = ChatStore(database: database)
        messages = MessageService(store: store, identity: identity)
        push = PushService(store: store)
    }

    private var servicesStarted = false

    /// Idempotent: safe to call from both onAppear and scenePhase changes (a
    /// cold launch may go straight to .active and never fire onChange).
    func startServices() {
        guard !servicesStarted else { return }
        servicesStarted = true
        messages.start()
        // Cache the routing ID for push registration.
        UserDefaults.standard.set(identity.routingID, forKey: "identity.routingID")
        debugSendIfRequested()
    }

    /// Debug/verification hook (matches the existing `-debug.*` launch-argument
    /// convention): `-debug.send <convID>|<text>` composes and sends one message
    /// shortly after launch, so end-to-end delivery can be driven without UI
    /// automation. Read from ProcessInfo directly: UserDefaults' argument domain
    /// is not populated for `simctl launch` arguments (same constraint as the
    /// `-debug.noNotifications` hook).
    private func debugSendIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-debug.send"), idx + 1 < args.count else { return }
        let parts = args[idx + 1].split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let (convID, text) = (parts[0], parts[1])
        Task { [messages] in
            try? await Task.sleep(for: .seconds(3))
            await messages.send(convID: convID, text: text)
        }
    }

    func configureNotifications() {
        // Debug/verification hook: `-debug.noNotifications` skips the prompt.
        if ProcessInfo.processInfo.arguments.contains("-debug.noNotifications") { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            if granted {
                Task { @MainActor in
                    UIApplication.shared.registerForRemoteNotifications()
                }
            }
        }
    }
}

@main
struct P2PChatApp: App {
    @StateObject private var app = AppEnvironment()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if app.identity.isOnboarded {
                    RootView()
                } else {
                    OnboardingView()
                }
            }
            .environmentObject(app.store)
            .environmentObject(app.identity)
            .environmentObject(app.messages)
            .environmentObject(app.messages.blob)
            .environmentObject(app.push)
            .environmentObject(app)
            .animation(Theme.Motion.defaultSpring, value: app.identity.isOnboarded)
            .onAppear { if app.identity.isOnboarded { app.startServices() } }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active && app.identity.isOnboarded {
                    app.startServices()
                }
            }
        }
    }
}

/// APNs token capture (content-free push registration, PLAN §8).
extension AppEnvironment {
    func handleAPNsToken(_ token: Data) {
        push.registerDeviceToken(token)
    }
}
