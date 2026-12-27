import SwiftUI

/// Four tabs, named for their contents (wayfinding, apple-design §16).
/// The tab bar is system chrome: on iOS 26+ it floats as Liquid Glass over
/// content; we only tint it and badge the unread count.
struct RootView: View {
    @EnvironmentObject private var app: AppEnvironment
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var messages: MessageService
    /// Debug/verification hook: `-debug.tab <chats|calls|contacts|settings>`
    /// launch arg. Otherwise the last selected tab is restored across the
    /// root rebuild that happens when a theme palette changes.
    @State private var selection: String = UserDefaults.standard.string(forKey: "debug.tab")
        ?? UserDefaults.standard.string(forKey: "app.selectedTab")
        ?? "chats"

    var body: some View {
        if UserDefaults.standard.string(forKey: "debug.tab") == "chat" {
            // Debug/verification hook: open the thread through the REAL
            // navigation (Chats tab → pushed conversation), so the pushed
            // screen behaves exactly as when a row is tapped (including the
            // tab bar hiding on iPhone).
            tabs
                .task {
                    let id = UserDefaults.standard.string(forKey: "debug.conv") ?? "conv-1"
                    await app.openConversation(id: id)
                }
        } else {
            tabs
        }
    }

    private var unreadTotal: Int {
        store.conversations.filter { !$0.isMuted }.reduce(0) { $0 + $1.unreadCount }
    }

    private var tabs: some View {
        TabView(selection: Binding(
            get: { selection },
            set: { selection = $0 }
        )) {
            ConversationsView()
                .tabItem { Label("Chats", systemImage: "bubble.left.and.bubble.right.fill") }
                .badge(unreadTotal)
                .tag("chats")
            CallsView()
                .tabItem { Label("Calls", systemImage: "phone.fill") }
                .tag("calls")
            ContactsView()
                .tabItem { Label("Contacts", systemImage: "person.2.fill") }
                .tag("contacts")
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                .tag("settings")
        }
        .onAppear {
            app.configureNotifications()
            UserDefaults.standard.set(selection, forKey: "app.selectedTab")
        }
        .onChange(of: selection) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: "app.selectedTab")
        }
        .tint(Palette.accent)
        // Linked devices: a new device scanned the pairing QR and is asking to
        // join this account. Nothing is authorized until the user approves.
        .alert(
            "Link “\(messages.pendingDeviceLinkRequest?.label ?? "new device")”?",
            isPresented: Binding(
                get: { messages.pendingDeviceLinkRequest != nil },
                set: { _ in
                    // Dismissal is driven by the buttons below: Approve
                    // authorizes the captured request; Deny rejects it.
                }
            )
        ) {
            Button("Approve") {
                if let request = messages.pendingDeviceLinkRequest {
                    Task { @MainActor in _ = await messages.approveDeviceLinkRequest(request) }
                }
            }
            Button("Deny", role: .cancel) {
                messages.denyDeviceLinkRequest()
            }
        } message: {
            let fp = messages.pendingDeviceLinkRequest?.deviceRoutingID.prefix(16) ?? ""
            Text("A device that scanned your pairing code is asking to join your account. Only approve it if you are holding that device right now.\n\nDevice key \(fp)…")
        }
    }
}
