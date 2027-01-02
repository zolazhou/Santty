import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSWindowController {
    private let navigation = SettingsNavigation()
    private lazy var settingsViewController = NSHostingController(rootView: SettingsView(navigation: navigation))

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 816, height: 614),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Settings"
        window.titleVisibility = .visible
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 720, height: 460)
        window.isReleasedWhenClosed = true
        super.init(window: window)
        window.contentViewController = settingsViewController
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func show(relativeTo parentWindow: NSWindow?, section: SettingsSection? = nil,
              createWorkspace: @escaping (HerdrRemote) -> Bool) {
        if let section {
            navigation.search = ""
            navigation.destination = SettingsDestination(section: section)
        }
        settingsViewController.rootView = SettingsView(navigation: navigation, createWorkspace: createWorkspace)

        if let parentWindow, window?.isVisible == false {
            window?.center(relativeTo: parentWindow)
        } else if parentWindow == nil, window?.isVisible == false {
            window?.center()
        }

        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

extension NSWindow {
    fileprivate func center(relativeTo parentWindow: NSWindow) {
        let parentFrame = parentWindow.frame
        let origin = NSPoint(
            x: parentFrame.midX - frame.width / 2,
            y: parentFrame.midY - frame.height / 2
        )
        setFrameOrigin(origin)
    }
}
