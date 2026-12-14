import AppKit

/// Floating key-capable `NSPanel` modeled after `CommandPalettePanel`.
/// Unlike `NSPopover`, an `NSPanel` with `canBecomeKey = true` reliably becomes key window
/// and receives keyboard events immediately when opened from shortcuts, Return submission,
/// or Command Palette dismissal.
@MainActor
final class AgentFloatingPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentView: NSView, initialSize: NSSize) {
        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        self.contentView = contentView
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.transient, .ignoresCycle]
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = true
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        toolbarStyle = .unified
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKeyDown?(event) == true {
            return
        }
        super.sendEvent(event)
    }
}

/// Dark translucent container view providing consistent vibrancy and crisp border for floating pickers.
@MainActor
final class AgentFloatingPanelContainerView: NSView {
    private let vibrancyView = AppAppearanceDefaults.makeVibrancyView()
    private let contentHost = FlippedContainerView()
    private let embeddedView: NSView

    override var isFlipped: Bool { true }

    init(contentView: NSView) {
        self.embeddedView = contentView
        super.init(frame: contentView.frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true

        vibrancyView.material = .popover
        vibrancyView.blendingMode = .behindWindow
        addSubview(vibrancyView)

        addSubview(contentHost)
        contentHost.addSubview(embeddedView)
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateAppearance),
            name: AppAppearanceSettings.didChangeNotification, object: nil
        )
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        vibrancyView.frame = bounds
        contentHost.frame = bounds
        embeddedView.frame = contentHost.bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    @objc private func updateAppearance() {
        vibrancyView.isHidden = updateGlassBackground(cornerRadius: 12) != nil
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderWidth = vibrancyView.isHidden ? 0 : 1
            layer?.borderColor = NSColor.white.withAlphaComponent(0.13).cgColor
        }
    }
}

/// Shared presenter for keyboard-driven Agent pickers (Provider, Model+Reasoning, Permissions, Sessions).
/// Supports either Command-Palette-style window centering or view-anchored positioning, guarantees
/// key-window focus on show, auto-dismisses on focus loss, and restores focus cleanly on close.
@MainActor
final class AgentFloatingPanelController: NSObject, NSWindowDelegate {
    enum HorizontalAlignment {
        case leading
        case center
        case trailing
    }

    enum Placement {
        case centeredInWindow(NSWindow)
        case aboveView(NSView, alignment: HorizontalAlignment = .leading)
        case belowView(NSView, alignment: HorizontalAlignment = .leading)
    }

    private let panel: AgentFloatingPanel
    private let containerView: AgentFloatingPanelContainerView
    private weak var parentWindow: NSWindow?
    private weak var previousFirstResponder: NSResponder?
    private var isOrderingOut = false
    private var isPresenting = false
    private var shouldRestoreFocusOnClose = true
    private var activePlacement: Placement?

    var onClose: (() -> Void)?

    var isShown: Bool { panel.isVisible }

    init(
        contentView: NSView,
        initialSize: NSSize,
        previousFirstResponder: NSResponder?,
        onKeyDown: @escaping (NSEvent) -> Bool,
        onClose: (() -> Void)? = nil
    ) {
        self.containerView = AgentFloatingPanelContainerView(contentView: contentView)
        self.panel = AgentFloatingPanel(contentView: containerView, initialSize: initialSize)
        self.previousFirstResponder = previousFirstResponder
        self.onClose = onClose
        super.init()
        panel.delegate = self
        panel.onKeyDown = onKeyDown
    }

    func show(
        placement: Placement,
        size: NSSize,
        initialFirstResponder: @escaping () -> NSResponder?
    ) {
        activePlacement = placement
        switch placement {
        case let .centeredInWindow(win):
            parentWindow = win
        case let .aboveView(view, _), let .belowView(view, _):
            parentWindow = view.window
        }

        panel.setContentSize(size)
        positionPanel(for: placement, size: size)

        isOrderingOut = false
        isPresenting = true
        panel.makeKeyAndOrderFront(nil)
        if let target = initialFirstResponder() {
            panel.makeFirstResponder(target)
        }

        // Re-assert key window + first responder on the next main-loop turn so invocation
        // from Command Palette dismissal or `performKeyEquivalent` never drops keyboard focus.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isPresenting = false
            guard self.panel.isVisible, !self.isOrderingOut else { return }
            self.panel.makeKeyAndOrderFront(nil)
            if let target = initialFirstResponder() {
                self.panel.makeFirstResponder(target)
            }
        }
    }

    func updateSize(_ newSize: NSSize, keepBottomEdgePinned: Bool = true) {
        let oldFrame = panel.frame
        let newHeight = newSize.height
        let newOriginY = keepBottomEdgePinned
            ? oldFrame.origin.y
            : oldFrame.maxY - newHeight
        var targetFrame = NSRect(x: oldFrame.origin.x, y: newOriginY, width: newSize.width, height: newHeight)
        if let screenFrame = (panel.screen ?? parentWindow?.screen ?? NSScreen.main)?.visibleFrame {
            targetFrame = Self.clampedFrame(targetFrame, within: screenFrame)
        }
        panel.setFrame(targetFrame, display: true)
    }

    func close(restoreFocus: Bool = true) {
        shouldRestoreFocusOnClose = restoreFocus
        guard panel.isVisible else {
            if !isOrderingOut {
                let closeCallback = onClose
                onClose = nil
                closeCallback?()
            }
            return
        }
        isOrderingOut = true
        isPresenting = false

        // Cleanly end any active NSTextField field editor BEFORE ordering out the panel
        // so its NSTextInputContext teardown never corrupts the parent window's text view.
        panel.endEditing(for: nil)
        panel.makeFirstResponder(nil)
        panel.delegate = nil
        panel.onKeyDown = nil
        panel.orderOut(nil)

        let targetWindow = parentWindow
        let targetResponder = previousFirstResponder
        let shouldRestore = shouldRestoreFocusOnClose
        let retainedPanel = panel

        if shouldRestore, let targetWindow {
            Self.restoreKeyAndResponder(targetResponder, in: targetWindow)
        }

        let closeCallback = onClose
        onClose = nil

        // Keep `panel` alive until the current sendEvent/mouseDown stack unwinds, and
        // confirm parent window key status + responder on the next main-loop turn.
        DispatchQueue.main.async { [weak self] in
            self?.isOrderingOut = false
            _ = retainedPanel
            if shouldRestore, let targetWindow {
                Self.restoreKeyAndResponder(targetResponder, in: targetWindow)
            }
        }
        closeCallback?()
    }

    private static func restoreKeyAndResponder(_ responder: NSResponder?, in window: NSWindow) {
        guard window.isVisible else { return }
        window.makeKeyAndOrderFront(nil)
        guard let responder else { return }
        // While the NSPanel was key, `window.firstResponder` stayed set to `responder`.
        // Calling `makeFirstResponder(responder)` directly would be a no-op and skip
        // reactivating NSTextView's caret and NSTextInputContext; cycling through `nil`
        // forces a clean becomeFirstResponder + inputContext activation.
        if window.firstResponder === responder {
            window.makeFirstResponder(nil)
        }
        window.makeFirstResponder(responder)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard notification.object as AnyObject? === panel else { return }
        guard !isOrderingOut, !isPresenting else { return }
        let targetWindow = parentWindow
        let targetResponder = previousFirstResponder
        close(restoreFocus: false)
        // If dismissing the floating panel returned key status to the parent window
        // without changing its firstResponder, reactivate its text input context cleanly.
        DispatchQueue.main.async {
            guard let targetWindow, targetWindow.isKeyWindow, let targetResponder else { return }
            if targetWindow.firstResponder === targetResponder,
               let textView = targetResponder as? NSTextView,
               textView.inputContext !== NSTextInputContext.current {
                Self.restoreKeyAndResponder(targetResponder, in: targetWindow)
            }
        }
    }

    /// Returns `true` when the panel's current field editor has active IME composition (CJK marked text).
    var hasActiveMarkedText: Bool {
        (panel.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    // MARK: - Positioning

    private func positionPanel(for placement: Placement, size: NSSize) {
        let screenFrame = (parentWindow?.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let rawFrame: NSRect
        switch placement {
        case let .centeredInWindow(window):
            let parentFrame = window.frame
            let x = parentFrame.midX - size.width / 2
            let y = parentFrame.maxY - size.height - 96
            rawFrame = NSRect(x: x, y: y, width: size.width, height: size.height)

        case let .aboveView(view, alignment):
            if let window = view.window {
                let rectInWindow = view.convert(view.bounds, to: nil)
                let anchorScreen = window.convertToScreen(rectInWindow)
                let x = alignedX(for: anchorScreen, width: size.width, alignment: alignment)
                let aboveY = anchorScreen.maxY + 8
                if aboveY + size.height <= screenFrame.maxY - 8 {
                    rawFrame = NSRect(x: x, y: aboveY, width: size.width, height: size.height)
                } else {
                    rawFrame = NSRect(x: x, y: anchorScreen.minY - size.height - 8, width: size.width, height: size.height)
                }
            } else {
                rawFrame = NSRect(
                    x: screenFrame.midX - size.width / 2,
                    y: screenFrame.midY - size.height / 2,
                    width: size.width,
                    height: size.height
                )
            }

        case let .belowView(view, alignment):
            if let window = view.window {
                let rectInWindow = view.convert(view.bounds, to: nil)
                let anchorScreen = window.convertToScreen(rectInWindow)
                let x = alignedX(for: anchorScreen, width: size.width, alignment: alignment)
                let belowY = anchorScreen.minY - size.height - 8
                if belowY >= screenFrame.minY + 8 {
                    rawFrame = NSRect(x: x, y: belowY, width: size.width, height: size.height)
                } else {
                    rawFrame = NSRect(x: x, y: anchorScreen.maxY + 8, width: size.width, height: size.height)
                }
            } else {
                rawFrame = NSRect(
                    x: screenFrame.midX - size.width / 2,
                    y: screenFrame.midY - size.height / 2,
                    width: size.width,
                    height: size.height
                )
            }
        }

        panel.setFrame(Self.clampedFrame(rawFrame, within: screenFrame), display: false)
    }

    private func alignedX(for anchorScreen: NSRect, width: CGFloat, alignment: HorizontalAlignment) -> CGFloat {
        switch alignment {
        case .leading:
            return anchorScreen.minX
        case .center:
            return anchorScreen.midX - width / 2
        case .trailing:
            return anchorScreen.maxX - width
        }
    }

    private static func clampedFrame(_ frame: NSRect, within bounds: NSRect) -> NSRect {
        let margin: CGFloat = 10
        let x = min(max(bounds.minX + margin, frame.origin.x), max(bounds.minX + margin, bounds.maxX - frame.width - margin))
        let y = min(max(bounds.minY + margin, frame.origin.y), max(bounds.minY + margin, bounds.maxY - frame.height - margin))
        return NSRect(x: floor(x), y: floor(y), width: frame.width, height: frame.height)
    }
}
