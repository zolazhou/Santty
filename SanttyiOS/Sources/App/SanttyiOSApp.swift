import SwiftUI
import UIKit

@MainActor
enum MobileKeyboard {
    /// Resigns any active first responder (including custom `UIView` responders such as
    /// `iOSTerminalInputRenderView` that may remain inside hidden `UITabBarController` tabs).
    static func dismiss() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.endEditing(true)
            }
        }
    }
}

struct SanttyMobileRootView: View {
    @Bindable var store: SanttyMobileAppStore

    var body: some View {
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
        .onChange(of: store.selectedTab) { _, _ in
            MobileKeyboard.dismiss()
        }
    }
}

@main
struct SanttyiOSApp: App {
    @State private var store = SanttyMobileAppStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            SanttyMobileRootView(store: store)
                .onChange(of: scenePhase) { _, phase in
                    store.handleScenePhaseChanged(isActive: phase == .active)
                }
        }
    }
}
