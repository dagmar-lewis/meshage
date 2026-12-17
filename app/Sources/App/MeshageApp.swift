import SwiftUI
import UserNotifications

/// Composition root: database, identity, messaging, calls, push.
@MainActor
final class AppEnvironment: ObservableObject {
    let database: AppDatabase
    let store: ChatStore
    let identity: IdentityManager
    let messages: MessageService
    let calls: CallService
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
        calls = CallService(store: store, identity: identity, messages: messages)
        messages.calls = calls
        push = PushService(store: store)
        push.incomingVoIPPush = { [weak self] callID in
            self?.handleVoIPPush(callID: callID)
        }
    }

    private var servicesStarted = false

    /// Idempotent: safe to call from both onAppear and scenePhase changes (a
    /// cold launch may go straight to .active and never fire onChange).
    func startServices() {
        guard !servicesStarted else { return }
        servicesStarted = true
        debugOnboardIfNeeded()
        messages.start()
        push.registerVoIP()
        // Cache the routing ID for push registration.
        UserDefaults.standard.set(identity.routingID, forKey: "identity.routingID")
        debugSendIfRequested()
    }

    /// Debug/verification hook: `-debug.onboard <name>` creates an identity at
    /// startup, so the onboarding/crypto path can be driven without UI
    /// automation (same convention as `-debug.send`). Runs unconditionally —
    /// `startServices` is gated on `isOnboarded`, which an un-onboarded app
    /// never satisfies.
    func debugOnboardIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-debug.onboard"), idx + 1 < args.count,
              !identity.isOnboarded else { return }
        print("meshage-debug: creating identity via -debug.onboard")
        Task {
            try? await identity.createIdentity(alias: args[idx + 1])
            print("meshage-debug: -debug.onboard finished, isOnboarded=\(identity.isOnboarded)")
        }
    }

    /// VoIP push landed (M6 D5): content-free, so the offer itself arrives
    /// via the relay fetch that `startServices()` triggers; CallService rings
    /// through CallKit the moment it decrypts.
    func handleVoIPPush(callID: String?) {
        startServices()
        calls.noteIncomingPush(callID: callID)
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
struct MeshageApp: App {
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
            // CallScreenPresenter must sit *below* the environmentObject
            // injections — later chain transforms wrap earlier ones, and
            // environment values only flow downward, never up to ancestors.
            .modifier(CallScreenPresenter())
            .environmentObject(app.store)
            .environmentObject(app.identity)
            .environmentObject(app.messages)
            .environmentObject(app.messages.blob)
            .environmentObject(app.calls)
            .environmentObject(app.push)
            .environmentObject(app)
            .animation(Theme.Motion.defaultSpring, value: app.identity.isOnboarded)
            .onAppear {
                app.debugOnboardIfNeeded()
                if app.identity.isOnboarded { app.startServices() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active && app.identity.isOnboarded {
                    app.startServices()
                    // iOS killed our sockets while suspended — re-dial.
                    app.messages.ensureConnected()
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
