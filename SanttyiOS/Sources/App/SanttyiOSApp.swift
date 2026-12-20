import SwiftUI

@main
struct SanttyiOSApp: App {
    @State private var store = SanttyMobileAppStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            TabView(selection: $store.selectedTab) {
                WorkspacesRootView()
                    .tabItem {
                        Label("Workspaces", systemImage: "square.grid.2x2")
                    }
                    .tag(SanttyMobileAppStore.AppTab.workspaces)

                MobileInboxView()
                    .tabItem {
                        Label("Inbox", systemImage: "tray")
                    }
                    .badge(store.attentionBadgeCount)
                    .tag(SanttyMobileAppStore.AppTab.inbox)

                HostsAndSettingsView()
                    .tabItem {
                        Label("Hosts", systemImage: "server.rack")
                    }
                    .tag(SanttyMobileAppStore.AppTab.hosts)
            }
            .environment(store)
            .preferredColorScheme(.dark)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    store.reconnectAllOnForeground()
                }
            }
        }
    }
}
