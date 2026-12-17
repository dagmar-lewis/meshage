import SwiftUI
import UIKit
import UserNotifications

/// APNs token capture + notification presentation (PLAN-v5 §6.4). Before the
/// v5 overhaul nothing implemented `didRegisterForRemoteNotifications`, so the
/// device token was never captured and push could not work end to end (R9).
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Composition root, set by AppEnvironment.init.
    static weak var environment: AppEnvironment?
    /// The adaptor instance, set at launch — the notification-center delegate
    /// must be a live object, not a throwaway.
    static private(set) var current: AppDelegate?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Self.current = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Self.environment?.push.registerDeviceToken(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("meshage-push: APNs registration failed: \(error.localizedDescription)")
    }

    /// Show banners while the app is foregrounded (the default is silent).
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .badge]
    }

    /// Tap → open the conversation when the push carried one (best effort).
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let convID = response.notification.request.content.userInfo["conv"] as? String
        guard let convID else { return }
        await Self.environment?.openConversation(id: convID)
    }
}

/// Composition root: database, identity, messaging, calls, push.
@MainActor
final class AppEnvironment: ObservableObject {
    let database: AppDatabase
    let store: ChatStore
    let identity: IdentityManager
    let messages: MessageService
    let calls: CallService
    let push: PushService
    /// Tap-through navigation target (set from a notification response).
    @Published var pendingConversationID: String?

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
        // v5: push tokens bind over the authenticated relay socket (PLAN-v5 §5.5).
        push.relayTokenSender = { [weak messages] kind, token in
            Task { try? await messages?.relayClient?.sendPushToken(kind: kind, token: token) }
        }
        AppDelegate.environment = self
    }

    /// Notification tap-through: surface the conversation (RootView consumes).
    func openConversation(id: String) async {
        pendingConversationID = id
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

    /// VoIP push landed (PLAN-v5 §6.5): ring through CallKit immediately with
    /// placeholder details (Apple requires prompt reporting) while the relay
    /// fetch that delivers the sealed offer runs in parallel — `handleOffer`
    /// then fills in the real caller via reportCall(with:updated:).
    func handleVoIPPush(callID: String?) {
        startServices()
        messages.ensureConnected()
        calls.noteIncomingPush(callID: callID)
        calls.ringForPush()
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
        if let appDelegate = AppDelegate.current {
            UNUserNotificationCenter.current().delegate = appDelegate
        }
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
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var app = AppEnvironment()

    var body: some Scene {
        WindowGroup {
            RootSelector()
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
        }
    }
}

/// Root switch. Observes `identity` directly — the old code read
/// `app.identity.isOnboarded` through the app object, which never publishes,
/// so onboarding→app transitions only worked by luck of unrelated re-renders.
private struct RootSelector: View {
    @EnvironmentObject private var identity: IdentityManager
    @EnvironmentObject private var app: AppEnvironment
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if identity.isOnboarded {
                RootView()
            } else {
                OnboardingView()
            }
        }
        .onAppear {
            app.debugOnboardIfNeeded()
            if identity.isOnboarded { app.startServices() }
        }
        .onChange(of: scenePhase) { _, phase in
            guard identity.isOnboarded else { return }
            switch phase {
            case .active:
                app.startServices()
                // iOS killed our sockets while suspended — validate with
                // a ping, reconnect if dead, then drain + sync (PLAN-v5 §6.4).
                app.messages.ensureConnected()
            case .background:
                // Flush in-flight sends/acks inside a background task and
                // close the socket cleanly instead of leaving it half-open.
                app.messages.flushForBackground()
            default:
                break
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
