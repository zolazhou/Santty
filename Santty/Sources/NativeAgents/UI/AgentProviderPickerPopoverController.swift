import AppKit

/// Keyboard-driven floating key panel (`NSPanel`) for choosing an Agent
/// (`Antigravity`, `Codex`, `pi`, or installed/custom ACP adapters).
/// Can be shown centered in the window (like Command Palette) or anchored above the Composer.
@MainActor
final class AgentProviderPickerPopoverController: NSObject {
    private var panelController: AgentFloatingPanelController?
    private let pickerView: AgentProviderPickerView

    init(
        providers: [NativeAgentProviderDescriptor] = NativeAgentProviderDescriptor.builtInDefaults,
        title: String = "New Agent Chat",
        activeProviderID: NativeAgentProviderID? = nil,
        previousFirstResponder: NSResponder?,
        restoreFocusOnSelect: Bool = false,
        onSelect: @escaping (NativeAgentProviderID) -> Void,
        onClose: @escaping () -> Void = {}
    ) {
        self.pickerView = AgentProviderPickerView(
            providers: providers,
            title: title,
            activeProviderID: activeProviderID
        )
        super.init()

        let controller = AgentFloatingPanelController(
            contentView: pickerView,
            initialSize: pickerView.preferredSize,
            previousFirstResponder: previousFirstResponder,
            onKeyDown: { [weak pickerView] event in
                pickerView?.handleKeyDown(event) ?? false
            },
            onClose: onClose
        )
        self.panelController = controller

        pickerView.onSelect = { [weak self] providerID in
            self?.panelController?.close(restoreFocus: restoreFocusOnSelect)
            onSelect(providerID)
        }
        pickerView.onCancel = { [weak self] in
            self?.panelController?.close(restoreFocus: true)
        }
    }

    var isShown: Bool { panelController?.isShown == true }

    func showCentered(in window: NSWindow) {
        panelController?.show(
            placement: .centeredInWindow(window),
            size: pickerView.preferredSize,
            initialFirstResponder: { [weak pickerView] in pickerView }
        )
    }

    func show(relativeTo anchorView: NSView, preferredEdge: NSRectEdge = .minY) {
        let placement: AgentFloatingPanelController.Placement = preferredEdge == .maxY
            ? .belowView(anchorView, alignment: .trailing)
            : .aboveView(anchorView, alignment: .trailing)
        panelController?.show(
            placement: placement,
            size: pickerView.preferredSize,
            initialFirstResponder: { [weak pickerView] in pickerView }
        )
    }

    func close() {
        panelController?.close(restoreFocus: true)
    }
}

@MainActor
private final class AgentProviderPickerView: NSView {
    private let providers: [NativeAgentProviderDescriptor]
    private var selectedIndex = 0
    private let titleLabel = NSTextField(labelWithString: "New Agent Chat")
    private let hintLabel = NSTextField(labelWithString: "↑↓ · 1-3 · ⏎ · Esc")
    private var rowViews: [AgentProviderRowView] = []

    var onSelect: ((NativeAgentProviderID) -> Void)?
    var onCancel: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    var preferredSize: NSSize {
        let rowsHeight = CGFloat(providers.count) * 44 + CGFloat(max(0, providers.count - 1)) * 4
        return NSSize(width: 340, height: 42 + rowsHeight + 14)
    }

    init(
        providers: [NativeAgentProviderDescriptor],
        title: String = "New Agent Chat",
        activeProviderID: NativeAgentProviderID? = nil
    ) {
        self.providers = providers
        if let activeProviderID, let idx = providers.firstIndex(where: { $0.id == activeProviderID }) {
            self.selectedIndex = idx
        }
        super.init(frame: NSRect(origin: .zero, size: NSSize(width: 310, height: 200)))
        wantsLayer = true

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = ListPaneStyle.primaryTextColor
        addSubview(titleLabel)

        let maxKey = min(9, max(1, providers.count))
        hintLabel.stringValue = "↑↓ · 1-\(maxKey) · ⏎ · Esc"
        hintLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        hintLabel.textColor = ListPaneStyle.tertiaryTextColor
        hintLabel.alignment = .right
        addSubview(hintLabel)

        for (index, provider) in providers.enumerated() {
            let row = AgentProviderRowView(
                descriptor: provider,
                indexNumber: index + 1,
                isActive: provider.id == activeProviderID
            )
            row.onClick = { [weak self] in
                self?.selectedIndex = index
                self?.confirmSelection()
            }
            addSubview(row)
            rowViews.append(row)
        }
        refreshSelection()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let pad: CGFloat = 12
        titleLabel.frame = NSRect(x: pad, y: 12, width: 150, height: 18)
        hintLabel.frame = NSRect(x: bounds.width - pad - 130, y: 13, width: 130, height: 16)

        var y: CGFloat = 40
        for row in rowViews {
            row.frame = NSRect(x: pad, y: y, width: max(40, bounds.width - pad * 2), height: 44)
            y += 48
        }
    }

    override func keyDown(with event: NSEvent) {
        if !handleKeyDown(event) {
            super.keyDown(with: event)
        }
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if event.keyCode == 53 { // Escape
            onCancel?()
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 { // Return
            confirmSelection()
            return true
        }
        if event.keyCode == 126 || (mods == .control && chars == "p") { // Up / Ctrl-P
            moveSelection(by: -1)
            return true
        }
        if event.keyCode == 125 || (mods == .control && chars == "n") { // Down / Ctrl-N
            moveSelection(by: 1)
            return true
        }
        if mods.isEmpty, let digit = Int(chars), digit >= 1, digit <= providers.count {
            selectedIndex = digit - 1
            refreshSelection()
            confirmSelection()
            return true
        }
        return false
    }

    private func moveSelection(by delta: Int) {
        guard !providers.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + providers.count) % providers.count
        refreshSelection()
    }

    private func confirmSelection() {
        guard providers.indices.contains(selectedIndex) else { return }
        onSelect?(providers[selectedIndex].id)
    }

    private func refreshSelection() {
        for (idx, row) in rowViews.enumerated() {
            row.isSelectedRow = (idx == selectedIndex)
        }
    }
}

@MainActor
private final class AgentProviderRowView: NSView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let shortcutLabel = NSTextField(labelWithString: "")

    var onClick: (() -> Void)?
    var isSelectedRow = false { didSet { updateAppearance() } }

    override var isFlipped: Bool { true }

    init(descriptor: NativeAgentProviderDescriptor, indexNumber: Int, isActive: Bool = false) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8

        iconView.image = descriptor.brandIcon?.image(size: 18)
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        titleLabel.stringValue = descriptor.displayName
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = ListPaneStyle.primaryTextColor
        addSubview(titleLabel)

        let protocolLabel: String
        switch descriptor.protocolKind {
        case .acp: protocolLabel = "ACP · \(descriptor.executableName)"
        case .codexAppServer: protocolLabel = "App Server · \(descriptor.executableName)"
        case .piRPC: protocolLabel = "RPC · \(descriptor.executableName)"
        }
        subtitleLabel.stringValue = protocolLabel
        subtitleLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        subtitleLabel.textColor = ListPaneStyle.secondaryTextColor
        addSubview(subtitleLabel)

        shortcutLabel.stringValue = isActive ? "✓" : "\(indexNumber)"
        shortcutLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: isActive ? .semibold : .medium)
        shortcutLabel.textColor = isActive ? ListPaneStyle.primaryTextColor : ListPaneStyle.tertiaryTextColor
        shortcutLabel.alignment = .right
        addSubview(shortcutLabel)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        iconView.frame = NSRect(x: 10, y: 13, width: 18, height: 18)
        shortcutLabel.frame = NSRect(x: bounds.width - 28, y: 14, width: 18, height: 16)
        let textW = max(20, bounds.width - 68)
        titleLabel.frame = NSRect(x: 36, y: 6, width: textW, height: 17)
        subtitleLabel.frame = NSRect(x: 36, y: 23, width: textW, height: 15)
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (isSelectedRow
                ? ListPaneStyle.selectedRowBackgroundColor
                : ListPaneStyle.rowBackgroundColor).cgColor
        }
    }
}
