import SwiftUI

/// Three tabs, named for their contents (wayfinding, apple-design §16).
struct RootView: View {
    @EnvironmentObject private var app: AppEnvironment
    /// Debug/verification hook: `-debug.tab <chats|contacts|settings>` launch arg.
    @State private var selection: String = UserDefaults.standard.string(forKey: "debug.tab") ?? "chats"

    var body: some View {
        if UserDefaults.standard.string(forKey: "debug.tab") == "chat" {
            // Debug/verification hook: render the thread directly.
            NavigationStack {
                ChatView(conversationID: UserDefaults.standard.string(forKey: "debug.conv") ?? "conv-1")
            }
        } else {
            tabs
        }
    }

    private var tabs: some View {
        TabView(selection: Binding(
            get: { selection },
            set: { selection = $0 }
        )) {
            ConversationsView()
                .tabItem { Label("Chats", systemImage: "bubble.left.and.bubble.right") }
                .tag("chats")
            ContactsView()
                .tabItem { Label("Contacts", systemImage: "person.2") }
                .tag("contacts")
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag("settings")
        }
        .onAppear { app.configureNotifications() }
        .tint(Palette.accent)
    }
}
