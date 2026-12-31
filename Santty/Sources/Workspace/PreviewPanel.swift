import AppKit

@MainActor
private final class PreviewSurface: NSView {
    private let controlsHeight: CGFloat = 46
    private let name = NSTextField(labelWithString: "")
    private let actions: [NSView]

    override var isFlipped: Bool { true }

    init(body: NSView, actions: [NSView], size: NSSize) {
        self.actions = actions
        super.init(frame: NSRect(origin: .zero, size: size))

        body.frame = NSRect(x: 0, y: controlsHeight, width: size.width, height: size.height - controlsHeight)
        body.autoresizingMask = [.width, .height]
        body.clipsToBounds = true
        addSubview(body)

        name.font = .systemFont(ofSize: 13, weight: .medium)
        name.textColor = SanttyColors.textSecondary
        name.lineBreakMode = .byTruncatingMiddle
        name.maximumNumberOfLines = 1
        addSubview(name)
        for item in self.actions {
            if let button = item as? NSButton {
                button.controlSize = .small
                button.refusesFirstResponder = true
                button.imageHugsTitle = true
                button.isBordered = false
                button.wantsLayer = true
                button.font = .systemFont(ofSize: 11.5, weight: .medium)
                button.contentTintColor = SanttyColors.textPrimary
            }
            addSubview(item)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(updateActions),
                                               name: AppAppearanceSettings.didChangeNotification, object: nil)
        updateActions()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === name ? self : hit
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateActions()
    }

    @objc private func updateActions() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for case let button as NSButton in actions {
                button.updatePreviewBezel()
                button.layer?.cornerRadius = 12
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        layoutActions()
    }

    func layoutActions() {
        var right = bounds.width - 14
        for item in actions.reversed() where !item.isHidden {
            let size: NSSize
            if let button = item as? NSButton {
                let padding: CGFloat = button.image == nil ? 22 : 40
                let width = button.title.isEmpty ? 24 : max(28, ceil(button.attributedTitle.size().width) + padding)
                size = NSSize(width: width, height: 24)
            } else {
                size = item.fittingSize
            }
            right -= size.width
            item.frame = NSRect(x: right, y: floor((controlsHeight - size.height) / 2), width: size.width, height: size.height)
            right -= 7
        }
        let title = window?.title ?? ""
        if name.stringValue != title { name.stringValue = title }
        let width = max(0, right - 28)
        name.frame = NSRect(x: 18, y: (controlsHeight - 18) / 2, width: width, height: 18)
    }
}

@MainActor
class PreviewPanel: NSPanel {
    enum Kind: String {
        case markdown, image, diff

        var minimumWidth: CGFloat {
            switch self {
            case .markdown: 420
            case .image: 560
            case .diff: 620
            }
        }
    }

    static let defaultFrame = NSRect(x: 0, y: 0, width: 1280, height: 900)
    private let sizeKey: String
    private let defaults: UserDefaults
    private var lastSize: NSSize?
    private(set) weak var owner: NSWindow?
    var onKeyDown: ((NSEvent) -> Bool)?
    var onClose: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(title: String, kind: Kind, defaults: UserDefaults = .standard) {
        sizeKey = "preview.\(kind.rawValue).size"
        self.defaults = defaults
        super.init(contentRect: PreviewPanel.defaultFrame,
                   styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        AppAppearanceDefaults.applyWindowPresentation(to: self, isWindowHidden: false)
        titlebarSeparatorStyle = .none
        backgroundColor = NSColor(white: 0.09, alpha: 1)
        self.title = title
        minSize = NSSize(width: kind.minimumWidth, height: 300)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    func setContent(_ body: NSView, actions: [NSView]) {
        let close = NSButton(title: "", target: self, action: #selector(performClose(_:)))
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close preview")
        close.imagePosition = .imageOnly
        close.toolTip = "Close preview (Esc)"
        close.setAccessibilityLabel("Close preview")
        let surface = PreviewSurface(body: body, actions: actions + [close], size: frame.size)
        contentView = surface
        surface.layoutActions()
    }

    func layoutActions() {
        (contentView as? PreviewSurface)?.layoutActions()
    }

    func preferredFrame(centeredOn anchor: NSRect, within visible: NSRect) -> NSRect {
        var size = NSSize(width: min(Self.defaultFrame.width, floor(visible.width * 0.9)),
                          height: min(Self.defaultFrame.height, floor(visible.height * 0.9)))
        if let value = defaults.string(forKey: sizeKey) {
            let saved = NSSizeFromString(value)
            if saved.width.isFinite, saved.height.isFinite, saved.width > 0, saved.height > 0 {
                size = saved
            }
        }
        size.width = min(visible.width, max(minSize.width, size.width))
        size.height = min(visible.height, max(minSize.height, size.height))
        let x = min(visible.maxX - size.width, max(visible.minX, floor(anchor.midX - size.width / 2)))
        let y = min(visible.maxY - size.height, max(visible.minY, floor(anchor.midY - size.height / 2)))
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    @objc private func rememberSize() {
        guard let lastSize, frame.size != lastSize else { return }
        self.lastSize = frame.size
        defaults.set(NSStringFromSize(frame.size), forKey: sizeKey)
    }

    func show(in parent: NSWindow?, firstResponder: NSResponder) {
        owner = parent
        if let visible = (parent?.screen ?? NSScreen.main)?.visibleFrame {
            setFrame(preferredFrame(centeredOn: parent?.frame ?? visible, within: visible), display: false)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(rememberSize),
                                               name: NSWindow.didEndLiveResizeNotification, object: self)
        if let parent {
            NotificationCenter.default.addObserver(self, selector: #selector(ownerWillClose),
                                                   name: NSWindow.willCloseNotification, object: parent)
        }
        contentView?.layoutSubtreeIfNeeded()
        makeKeyAndOrderFront(nil)
        makeFirstResponder(firstResponder)
        // Fitting a saved size to a smaller display must not replace the user's preference.
        lastSize = frame.size
    }

    @objc private func ownerWillClose() {
        owner = nil
        close()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            if onKeyDown?(event) == true { return }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad])
            let escape = event.keyCode == 53 && (firstResponder as? NSTextView)?.hasMarkedText() != true
            if escape || (mods == .command && event.charactersIgnoringModifiers?.lowercased() == "w") {
                close()
                return
            }
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) { close() }

    override func close() {
        rememberSize()
        lastSize = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didEndLiveResizeNotification, object: self)
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: owner)
        let callback = onClose
        onClose = nil
        super.close()
        callback?()
    }
}

extension NSButton {
    func updatePreviewBezel() {
        updateGlassBezel()
        layer?.backgroundColor = isBordered ? nil : NSColor.white.withAlphaComponent(0.07).cgColor
        layer?.borderWidth = isBordered ? 0 : 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
    }
}
