import OSLog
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
        // PushKit must be live during launch: a VoIP push that wakes a killed
        // app arrives before any scene exists (`onAppear` never runs on that
        // path). Idempotent — AppEnvironment.init also registers it.
        Self.environment?.push.registerVoIP()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Self.environment?.push.registerDeviceToken(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Logger(subsystem: "app.meshage", category: "push").error("APNs registration failed: \(error.localizedDescription, privacy: .public)")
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
    let theme: ThemeManager
    let appLock: AppLockManager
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
        theme = ThemeManager(store: store)
        appLock = AppLockManager(store: store)
        messages = MessageService(store: store, identity: identity)
        calls = CallService(store: store, identity: identity, messages: messages)
        messages.calls = calls
        // Identity handoff (PLAN §2): a NEW identity replacing the current one
        // first announces its successor bundle to every contact, sealed and
        // signed by the old identity and queued in the outbox.
        identity.willSwitchIdentity = { [weak messages] successor in
            _ = messages?.queueIdentityHandoff(to: successor)
        }
        push = PushService(store: store)
        push.incomingVoIPPush = { [weak self] callID in
            self?.handleVoIPPush(callID: callID)
        }
        // v5: push tokens bind over the authenticated relay socket (PLAN-v5 §5.5).
        push.relayTokenSender = { [weak messages] kind, token in
            Task { try? await messages?.relayClient?.sendPushToken(kind: kind, token: token) }
        }
        AppDelegate.environment = self
        // Register PushKit at launch (not only from onAppear): a VoIP push
        // for a call has to find a PKPushRegistry when the app was woken in
        // the background with no UI.
        push.registerVoIP()
    }

    /// Notification tap-through: surface the conversation. `id` is whatever
    /// the notification carried — a local conversation id, or the peer routing
    /// id a sealed preview names (`conv` = sender routing id, the receiver's
    /// thread key; conversation ids are local to each device).
    func openConversation(id: String) async {
        if store.conversation(id: id) != nil {
            pendingConversationID = id
        } else if let conv = store.conversation(peerRoutingID: id) {
            pendingConversationID = conv.id
        } else if let group = store.groupConversation(groupID: id) {
            // Group push previews carry the shared group id.
            pendingConversationID = group.id
        }
        // Opened from a push: the backlog behind it still has to be pulled.
        messages.ensureConnected()
    }

    private var servicesStarted = false

    /// Idempotent: safe to call from both onAppear and scenePhase changes (a
    /// cold launch may go straight to .active and never fire onChange).
    /// True when the process is a test host (unit tests run inside the app).
    /// The environment variables XCTest sets at launch are the reliable
    /// signal: `onAppear` can fire before the test bundle is injected, so
    /// checking for the class alone once let the host app's own relay client
    /// start dialing the user's real relay during a test run.
    static var isRunningTests: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    func startServices() {
        guard !servicesStarted, !Self.isRunningTests else { return }
        servicesStarted = true
        debugOnboardIfNeeded()
        messages.start()
        push.registerVoIP()
        // Cache the account routing ID for push registration (relays address
        // pushes to the account identity; every linked device binds its token
        // to it).
        UserDefaults.standard.set(identity.accountRoutingID, forKey: "identity.routingID")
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
        Logger(subsystem: "app.meshage", category: "debug").info("creating identity via -debug.onboard")
        Task { [identity] in
            try? await identity.createIdentity(alias: args[idx + 1])
            Logger(subsystem: "app.meshage", category: "debug").info("-debug.onboard finished, isOnboarded=\(identity.isOnboarded)")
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
        // Under XCTest the host app must not prompt or register for push.
        if ProcessInfo.processInfo.arguments.contains("-debug.noNotifications") || Self.isRunningTests { return }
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
            ThemeHost {
                RootSelector()
                    // CallScreenPresenter must sit *below* the environmentObject
                    // injections — later chain transforms wrap earlier ones, and
                    // environment values only flow downward, never up to ancestors.
                    .modifier(CallScreenPresenter())
            }
            .environmentObject(app.store)
            .environmentObject(app.identity)
            .environmentObject(app.theme)
            .environmentObject(app.appLock)
            .environmentObject(app.messages)
            .environmentObject(app.messages.blob)
            .environmentObject(app.calls)
            .environmentObject(app.push)
            .environmentObject(app)
            .animation(Theme.Motion.defaultSpring, value: app.identity.isOnboarded)
        }
    }
}

/// Keeps the theme-selection sheet outside the subtree that is rebuilt when
/// the palette changes. Changing a theme bumps `ThemeManager.state.generation`,
/// which recreates the app content below so every static `Palette` dynamic
/// color resolves with the new theme; the sheet itself stays presented.
private struct ThemeHost<Content: View>: View {
    @EnvironmentObject private var theme: ThemeManager
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ZStack {
            content
                .id(theme.state.generation)
                .tint(Palette.accent)
        }
        .sheet(isPresented: $theme.showingAppearance) {
            AppearanceView()
                .environmentObject(theme)
        }
    }
}

/// Root switch. Observes `identity` directly — the old code read
/// `app.identity.isOnboarded` through the app object, which never publishes,
/// so onboarding→app transitions only worked by luck of unrelated re-renders.
private struct RootSelector: View {
    @EnvironmentObject private var identity: IdentityManager
    @EnvironmentObject private var app: AppEnvironment
    @EnvironmentObject private var appLock: AppLockManager
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if identity.isOnboarded {
                RootView()
            } else {
                OnboardingView()
            }
        }
        .overlay {
            if scenePhase != .active || appLock.isLocked {
                PrivacyCoverView(isLocked: appLock.isLocked) {
                    Task { await appLock.unlockIfNeeded() }
                }
                .animation(Theme.Motion.quickFade, value: appLock.isLocked)
            }
        }
        .onAppear {
            app.debugOnboardIfNeeded()
            if identity.isOnboarded { app.startServices() }
            if appLock.isLocked {
                Task { await appLock.unlockIfNeeded() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard identity.isOnboarded else { return }
            switch phase {
            case .active:
                app.startServices()
                // iOS killed our sockets while suspended — validate with
                // a ping, reconnect if dead, then drain + sync (PLAN-v5 §6.4).
                app.messages.ensureConnected()
                Task { await appLock.unlockIfNeeded() }
            case .background:
                // Privacy gate: lock before the app-switcher snapshot is taken
                // (the cover above is already up while inactive).
                appLock.lockIfNeeded()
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
