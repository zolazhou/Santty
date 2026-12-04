import AppKit

@MainActor
final class CommandPaletteWindowController: NSWindowController, NSWindowDelegate {
    var onCommand: ((AppCommand) -> Void)?
    var onDismiss: (() -> Void)?
    var commandsProvider: (() -> [AppCommand])?

    private let commandPaletteView = CommandPaletteView()
    private var isOrderingOut = false
    private var refreshTimer: Timer?
    private var displayedItems: [AppCommandSnapshot] = []

    init() {
        let panel = CommandPalettePanel(contentView: commandPaletteView)
        super.init(window: panel)
        panel.delegate = self
        panel.onKeyDown = { [weak commandPaletteView] event in
            commandPaletteView?.handleKeyDown(event) ?? false
        }

        commandPaletteView.onDismiss = { [weak self] in
            self?.dismiss()
        }
        commandPaletteView.onPerformCommand = { [weak self] command in
            self?.dismiss(notify: false)
            self?.onCommand?(command)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func show(
        commands: [AppCommand],
        relativeTo parentWindow: NSWindow,
        initialPage: CommandPalettePage? = nil,
        initialQuery: String = "",
        presentation: CommandPalettePresentation = .centered
    ) {
        guard let panel = window as? NSPanel else {
            return
        }

        if let initialPage {
            refreshTimer?.invalidate()
            refreshTimer = nil
            commandPaletteView.pushPage(initialPage, standalone: true, initialQuery: initialQuery)
            presentPanel(panel, over: parentWindow, presentation: presentation)
            return
        }

        commandPaletteView.updateCommands(commands, resetSearch: true)
        displayedItems = commands.map(\.paletteSnapshot)
        refreshTimer?.invalidate()
        if commandsProvider != nil {
            refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self,
                          self.window?.isVisible == true,
                          !self.commandPaletteView.isShowingSubpage,
                          let items = self.commandsProvider?()
                    else { return }
                    let snapshot = items.map(\.paletteSnapshot)
                    guard snapshot != self.displayedItems else { return }
                    self.displayedItems = snapshot
                    self.commandPaletteView.updateCommands(items, resetSearch: false)
                }
            }
        }
        presentPanel(panel, over: parentWindow, presentation: presentation)
    }

    /// Opens the shared Command Palette directly onto a specific initial page
    /// with optional custom size and screen/view-anchored coordinates.
    func showPage(
        _ page: CommandPalettePage,
        relativeTo parentWindow: NSWindow,
        presentation: CommandPalettePresentation = .centered,
        initialQuery: String = ""
    ) {
        show(
            commands: [],
            relativeTo: parentWindow,
            initialPage: page,
            initialQuery: initialQuery,
            presentation: presentation
        )
    }

    private func presentPanel(
        _ panel: NSPanel,
        over parentWindow: NSWindow,
        presentation: CommandPalettePresentation
    ) {
        let resolvedSize = presentation.size ?? commandPaletteView.preferredContentSize
        commandPaletteView.setContentSize(resolvedSize)
        panel.contentMinSize = resolvedSize
        panel.contentMaxSize = resolvedSize
        panel.setContentSize(resolvedSize)
        positionPanel(panel, over: parentWindow, presentation: presentation)
        PaneInputSourceCoordinator.shared.paletteWillOpen()
        panel.makeKeyAndOrderFront(nil)
        commandPaletteView.focusSearchField()
        if let editor = panel.firstResponder as? NSView {
            PaneInputSourceCoordinator.shared.paletteDidFocus(editor)
        }
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, let panel, panel.isVisible, !self.isOrderingOut else { return }
            panel.makeKeyAndOrderFront(nil)
            self.commandPaletteView.focusSearchField()
        }
    }

    func dismiss() {
        dismiss(notify: true)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard notification.object as AnyObject? === window else {
            return
        }

        guard !isOrderingOut else {
            return
        }

        dismiss()
    }

    private func dismiss(notify: Bool) {
        guard window?.isVisible == true else { return }
        refreshTimer?.invalidate()
        refreshTimer = nil
        commandPaletteView.cancelPendingPageLoad()
        isOrderingOut = true
        window?.endEditing(for: nil)
        window?.makeFirstResponder(nil)
        window?.orderOut(nil)
        PaneInputSourceCoordinator.shared.paletteDidClose()
        DispatchQueue.main.async { [weak self] in
            self?.isOrderingOut = false
        }

        if notify {
            onDismiss?()
        }
    }

    private func positionPanel(
        _ panel: NSPanel,
        over parentWindow: NSWindow,
        presentation: CommandPalettePresentation
    ) {
        let panelSize = panel.frame.size
        let screenFrame = (parentWindow.screen ?? NSScreen.main)?.visibleFrame

        let rawOrigin: NSPoint
        switch presentation.anchor {
        case .centeredInWindow:
            let parentFrame = parentWindow.frame
            rawOrigin = NSPoint(
                x: parentFrame.midX - panelSize.width / 2,
                y: parentFrame.maxY - panelSize.height - 86
            )
            panel.setFrameOrigin(rawOrigin)
            return

        case let .screenOrigin(origin):
            rawOrigin = origin

        case let .aboveView(view, spacing):
            if let viewWindow = view.window {
                let rectInWindow = view.convert(view.bounds, to: nil)
                let anchorScreen = viewWindow.convertToScreen(rectInWindow)
                let x = anchorScreen.midX - panelSize.width / 2
                let aboveY = anchorScreen.maxY + spacing
                if let screenFrame, aboveY + panelSize.height > screenFrame.maxY - 8 {
                    rawOrigin = NSPoint(x: x, y: anchorScreen.minY - panelSize.height - spacing)
                } else {
                    rawOrigin = NSPoint(x: x, y: aboveY)
                }
            } else {
                let parentFrame = parentWindow.frame
                rawOrigin = NSPoint(
                    x: parentFrame.midX - panelSize.width / 2,
                    y: parentFrame.maxY - panelSize.height - 86
                )
            }
        }

        if let screenFrame {
            let margin: CGFloat = 8
            let clampedX = min(
                max(screenFrame.minX + margin, rawOrigin.x),
                max(screenFrame.minX + margin, screenFrame.maxX - panelSize.width - margin)
            )
            let clampedY = min(
                max(screenFrame.minY + margin, rawOrigin.y),
                max(screenFrame.minY + margin, screenFrame.maxY - panelSize.height - margin)
            )
            panel.setFrameOrigin(NSPoint(x: floor(clampedX), y: floor(clampedY)))
        } else {
            panel.setFrameOrigin(rawOrigin)
        }
    }
}
