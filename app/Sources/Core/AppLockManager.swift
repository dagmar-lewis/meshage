import LocalAuthentication
import SwiftUI

/// App-level privacy gate (privacy & notifications): when enabled, Meshage
/// requires Face ID / Touch ID or the device passcode to open, and covers its
/// content whenever the app is not active (app-switcher snapshot).
@MainActor
final class AppLockManager: ObservableObject {
    private let store: ChatStore

    /// True while the app content must stay behind the lock screen.
    @Published private(set) var isLocked: Bool = false
    /// Why enabling/unlocking failed (shown by Settings).
    @Published var lastError: String?

    init(store: ChatStore) {
        self.store = store
        if isEnabled { isLocked = true }
    }

    var isEnabled: Bool {
        store.setting(SettingKey.appLock) == "1"
    }

    /// Toggle App Lock. Enabling authenticates first so the user proves the
    /// device credential works before they can lock themselves out; disabling
    /// also authenticates. Returns the new enabled state.
    @discardableResult
    func setEnabled(_ enabled: Bool) async -> Bool {
        lastError = nil
        if !enabled {
            // Disabling requires a successful authentication too.
            guard await authenticate(reason: "Turn off App Lock") else { return true }
            store.setSetting(SettingKey.appLock, nil)
            isLocked = false
            return false
        }
        guard await authenticate(reason: "Turn on App Lock") else { return false }
        store.setSetting(SettingKey.appLock, "1")
        isLocked = false
        return true
    }

    /// Called when the app leaves the foreground.
    func lockIfNeeded() {
        guard isEnabled else { return }
        isLocked = true
    }

    /// Called when the app becomes active: prompts for Face ID / passcode if
    /// the lock is up.
    func unlockIfNeeded() async {
        guard isEnabled, isLocked else { return }
        if await authenticate(reason: "Unlock Meshage") {
            isLocked = false
        }
    }

    private func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            lastError = "Set a device passcode or Face ID first — App Lock needs one of them."
            return false
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok
        } catch {
            let ns = error as NSError
            if ns.code != LAError.userCancel.rawValue && ns.code != LAError.appCancel.rawValue {
                lastError = "Couldn't verify your identity. Try again."
            }
            return false
        }
    }
}

/// Full-screen cover shown over the app whenever it is not active (hides
/// content from the app switcher and screen recordings) and while locked.
struct PrivacyCoverView: View {
    let isLocked: Bool
    let onUnlock: () -> Void

    var body: some View {
        ZStack {
            Palette.background.ignoresSafeArea()
            VStack(spacing: Theme.Space.md) {
                Image(systemName: isLocked ? "lock.fill" : "key.horizontal.fill")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(Palette.accent)
                Text(isLocked ? "Meshage is locked" : "Meshage")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Palette.textPrimary)
                if isLocked {
                    Text("Unlock to see your messages.")
                        .font(.subheadline)
                        .foregroundStyle(Palette.textSecondary)
                    Button("Unlock", action: onUnlock)
                        .buttonStyle(PrimaryButtonStyle())
                        .padding(.horizontal, Theme.Space.xxl)
                        .padding(.top, Theme.Space.xs)
                }
            }
            .padding(Theme.Space.lg)
        }
        .transition(.opacity)
        .accessibilityElement(children: .contain)
    }
}
