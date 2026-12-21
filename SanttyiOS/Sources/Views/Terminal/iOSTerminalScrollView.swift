import GhosttyVt
import SwiftTerm
import UIKit

/// UIKit terminal render view backed by SwiftTerm's external-frame `TerminalRenderView`
/// (never instantiating `SwiftTerm.Terminal`), adding `UIKeyInput`, hardware keyboard,
/// and a customizable terminal accessory bar routed directly into `GhosttyVTDriver`.
@MainActor
final class iOSTerminalInputRenderView: TerminalRenderView, UIKeyInput {
    weak var terminalOutput: NativeTerminalOutput?
    var onUserInputActivity: (() -> Void)?
    var onModifierBarStateChange: (() -> Void)?

    private(set) var stickyCtrl = false
    private(set) var stickyAlt = false

    private lazy var accessoryBar = TerminalAccessoryToolbar(target: self)

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { accessoryBar }

    // Disable smart punctuation/autocorrect so shell commands are never mangled.
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark

    var hasText: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        hasFocus = ok
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        hasFocus = false
        return ok
    }

    func toggleStickyCtrl() {
        stickyCtrl.toggle()
        accessoryBar.updateModifiers(ctrl: stickyCtrl, alt: stickyAlt)
        onModifierBarStateChange?()
    }

    func toggleStickyAlt() {
        stickyAlt.toggle()
        accessoryBar.updateModifiers(ctrl: stickyCtrl, alt: stickyAlt)
        onModifierBarStateChange?()
    }

    func clearStickyModifiers() {
        guard stickyCtrl || stickyAlt else { return }
        stickyCtrl = false
        stickyAlt = false
        accessoryBar.updateModifiers(ctrl: false, alt: false)
    }

    func sendSpecialKey(_ key: GhosttyKey, modifiers: GhosttyMods = 0) {
        var mods = modifiers
        if stickyCtrl { mods |= GhosttyMods(GHOSTTY_MODS_CTRL) }
        if stickyAlt { mods |= GhosttyMods(GHOSTTY_MODS_ALT) }
        clearStickyModifiers()
        let event = NativeTerminalKeyEvent(
            keyCode: 0,
            key: key,
            text: nil,
            unshiftedCodepoint: 0,
            modifiers: mods,
            consumedModifiers: 0,
            action: GHOSTTY_KEY_ACTION_PRESS,
            composing: false,
            optionAsAlt: true
        )
        _ = try? terminalOutput?.send(.key(event))
        onUserInputActivity?()
    }

    func sendCtrlLetter(_ scalar: UnicodeScalar) {
        clearStickyModifiers()
        let lower = Character(scalar).lowercased().unicodeScalars.first?.value ?? scalar.value
        let key: GhosttyKey
        if (97...122).contains(lower) {
            key = GhosttyKey(rawValue: GHOSTTY_KEY_A.rawValue + (lower - 97))
        } else {
            key = GHOSTTY_KEY_UNIDENTIFIED
        }
        let event = NativeTerminalKeyEvent(
            keyCode: 0,
            key: key,
            text: nil,
            unshiftedCodepoint: lower,
            modifiers: GhosttyMods(GHOSTTY_MODS_CTRL),
            consumedModifiers: 0,
            action: GHOSTTY_KEY_ACTION_PRESS,
            composing: false,
            optionAsAlt: true
        )
        _ = try? terminalOutput?.send(.key(event))
        onUserInputActivity?()
    }

    func pasteFromClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        _ = try? terminalOutput?.send(.paste(text))
        onUserInputActivity?()
    }

    // MARK: - UIKeyInput

    func insertText(_ text: String) {
        guard !text.isEmpty else { return }
        if text == "\n" || text == "\r" {
            sendSpecialKey(GHOSTTY_KEY_ENTER)
            return
        }
        if text == "\t" {
            sendSpecialKey(GHOSTTY_KEY_TAB)
            return
        }
        if stickyCtrl || stickyAlt {
            var mods: GhosttyMods = 0
            if stickyCtrl { mods |= GhosttyMods(GHOSTTY_MODS_CTRL) }
            if stickyAlt { mods |= GhosttyMods(GHOSTTY_MODS_ALT) }
            clearStickyModifiers()

            if let scalar = text.lowercased().unicodeScalars.first {
                let key = Self.ghosttyKey(forScalar: scalar.value)
                let event = NativeTerminalKeyEvent(
                    keyCode: 0,
                    key: key,
                    text: stickyCtrl ? nil : text,
                    unshiftedCodepoint: scalar.value,
                    modifiers: mods,
                    consumedModifiers: 0,
                    action: GHOSTTY_KEY_ACTION_PRESS,
                    composing: false,
                    optionAsAlt: true
                )
                _ = try? terminalOutput?.send(.key(event))
                onUserInputActivity?()
                return
            }
        }
        _ = try? terminalOutput?.send(.committedText(text))
        onUserInputActivity?()
    }

    func deleteBackward() {
        sendSpecialKey(GHOSTTY_KEY_BACKSPACE)
    }

    // MARK: - Hardware Keyboard (Bluetooth / Magic Keyboard)

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let uiKey = press.key else { continue }
            if handleHardwareKey(uiKey) {
                handled = true
            }
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    private func handleHardwareKey(_ uiKey: UIKey) -> Bool {
        var mods: GhosttyMods = 0
        if uiKey.modifierFlags.contains(.shift) { mods |= GhosttyMods(GHOSTTY_MODS_SHIFT) }
        if uiKey.modifierFlags.contains(.control) { mods |= GhosttyMods(GHOSTTY_MODS_CTRL) }
        if uiKey.modifierFlags.contains(.alternate) { mods |= GhosttyMods(GHOSTTY_MODS_ALT) }
        if uiKey.modifierFlags.contains(.command) { return false } // Let iOS handle Cmd+V/C/etc.

        let mappedKey = Self.ghosttyKey(forHIDUsage: uiKey.keyCode)
        let isSpecial = mappedKey != GHOSTTY_KEY_UNIDENTIFIED
            && (mods & GhosttyMods(GHOSTTY_MODS_CTRL | GHOSTTY_MODS_ALT) != 0
                || Self.isNonPrintableKey(mappedKey))

        if isSpecial {
            let base = uiKey.charactersIgnoringModifiers.lowercased().unicodeScalars.first?.value ?? 0
            let keyEvent = NativeTerminalKeyEvent(
                keyCode: UInt16(uiKey.keyCode.rawValue),
                key: mappedKey,
                text: (mods & GhosttyMods(GHOSTTY_MODS_CTRL) != 0) ? nil : NativeKeyNormalizer.printable(uiKey.characters),
                unshiftedCodepoint: base,
                modifiers: mods,
                consumedModifiers: (mods & GhosttyMods(GHOSTTY_MODS_SHIFT)),
                action: GHOSTTY_KEY_ACTION_PRESS,
                composing: false,
                optionAsAlt: true
            )
            _ = try? terminalOutput?.send(.key(keyEvent))
            onUserInputActivity?()
            return true
        }
        return false
    }

    private static func isNonPrintableKey(_ key: GhosttyKey) -> Bool {
        switch key {
        case GHOSTTY_KEY_ENTER, GHOSTTY_KEY_ESCAPE, GHOSTTY_KEY_BACKSPACE, GHOSTTY_KEY_TAB,
             GHOSTTY_KEY_ARROW_UP, GHOSTTY_KEY_ARROW_DOWN, GHOSTTY_KEY_ARROW_LEFT, GHOSTTY_KEY_ARROW_RIGHT,
             GHOSTTY_KEY_HOME, GHOSTTY_KEY_END, GHOSTTY_KEY_PAGE_UP, GHOSTTY_KEY_PAGE_DOWN,
             GHOSTTY_KEY_DELETE, GHOSTTY_KEY_F1, GHOSTTY_KEY_F2, GHOSTTY_KEY_F3, GHOSTTY_KEY_F4,
             GHOSTTY_KEY_F5, GHOSTTY_KEY_F6, GHOSTTY_KEY_F7, GHOSTTY_KEY_F8,
             GHOSTTY_KEY_F9, GHOSTTY_KEY_F10, GHOSTTY_KEY_F11, GHOSTTY_KEY_F12:
            return true
        default:
            return false
        }
    }

    private static func ghosttyKey(forScalar scalar: UInt32) -> GhosttyKey {
        if (97...122).contains(scalar) {
            return GhosttyKey(rawValue: GHOSTTY_KEY_A.rawValue + (scalar - 97))
        }
        if (48...57).contains(scalar) {
            return GhosttyKey(rawValue: GHOSTTY_KEY_DIGIT_0.rawValue + (scalar - 48))
        }
        switch scalar {
        case 32: return GHOSTTY_KEY_SPACE
        case 45: return GHOSTTY_KEY_MINUS
        case 47: return GHOSTTY_KEY_SLASH
        case 91: return GHOSTTY_KEY_BRACKET_LEFT
        case 92: return GHOSTTY_KEY_BACKSLASH
        case 93: return GHOSTTY_KEY_BRACKET_RIGHT
        default: return GHOSTTY_KEY_UNIDENTIFIED
        }
    }

    private static func ghosttyKey(forHIDUsage code: UIKeyboardHIDUsage) -> GhosttyKey {
        switch code {
        case .keyboardReturnOrEnter: return GHOSTTY_KEY_ENTER
        case .keyboardEscape: return GHOSTTY_KEY_ESCAPE
        case .keyboardDeleteOrBackspace: return GHOSTTY_KEY_BACKSPACE
        case .keyboardDeleteForward: return GHOSTTY_KEY_DELETE
        case .keyboardTab: return GHOSTTY_KEY_TAB
        case .keyboardSpacebar: return GHOSTTY_KEY_SPACE
        case .keyboardUpArrow: return GHOSTTY_KEY_ARROW_UP
        case .keyboardDownArrow: return GHOSTTY_KEY_ARROW_DOWN
        case .keyboardLeftArrow: return GHOSTTY_KEY_ARROW_LEFT
        case .keyboardRightArrow: return GHOSTTY_KEY_ARROW_RIGHT
        case .keyboardHome: return GHOSTTY_KEY_HOME
        case .keyboardEnd: return GHOSTTY_KEY_END
        case .keyboardPageUp: return GHOSTTY_KEY_PAGE_UP
        case .keyboardPageDown: return GHOSTTY_KEY_PAGE_DOWN
        case .keyboardF1: return GHOSTTY_KEY_F1
        case .keyboardF2: return GHOSTTY_KEY_F2
        case .keyboardF3: return GHOSTTY_KEY_F3
        case .keyboardF4: return GHOSTTY_KEY_F4
        case .keyboardF5: return GHOSTTY_KEY_F5
        case .keyboardF6: return GHOSTTY_KEY_F6
        case .keyboardF7: return GHOSTTY_KEY_F7
        case .keyboardF8: return GHOSTTY_KEY_F8
        case .keyboardF9: return GHOSTTY_KEY_F9
        case .keyboardF10: return GHOSTTY_KEY_F10
        case .keyboardF11: return GHOSTTY_KEY_F11
        case .keyboardF12: return GHOSTTY_KEY_F12
        default:
            let raw = code.rawValue
            if raw >= UIKeyboardHIDUsage.keyboardA.rawValue && raw <= UIKeyboardHIDUsage.keyboardZ.rawValue {
                return GhosttyKey(rawValue: GHOSTTY_KEY_A.rawValue + UInt32(raw - UIKeyboardHIDUsage.keyboardA.rawValue))
            }
            return GHOSTTY_KEY_UNIDENTIFIED
        }
    }
}

/// Sleek horizontal accessory bar docked above the iOS software keyboard for terminal control keys.
@MainActor
private final class TerminalAccessoryToolbar: UIInputView {
    private weak var target: iOSTerminalInputRenderView?
    private var ctrlButton: UIButton?
    private var altButton: UIButton?

    init(target: iOSTerminalInputRenderView) {
        self.target = target
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 44), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        buildUI()
    }

    required init?(coder: NSCoder) { nil }

    func updateModifiers(ctrl: Bool, alt: Bool) {
        styleToggle(ctrlButton, active: ctrl)
        styleToggle(altButton, active: alt)
    }

    private func buildUI() {
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 44),

            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])

        stack.addArrangedSubview(makeKeyButton("Esc") { [weak self] in self?.target?.sendSpecialKey(GHOSTTY_KEY_ESCAPE) })
        stack.addArrangedSubview(makeKeyButton("Tab") { [weak self] in self?.target?.sendSpecialKey(GHOSTTY_KEY_TAB) })

        let ctrl = makeKeyButton("Ctrl") { [weak self] in self?.target?.toggleStickyCtrl() }
        ctrlButton = ctrl
        stack.addArrangedSubview(ctrl)

        let alt = makeKeyButton("Alt") { [weak self] in self?.target?.toggleStickyAlt() }
        altButton = alt
        stack.addArrangedSubview(alt)

        stack.addArrangedSubview(makeKeyButton("^C") { [weak self] in self?.target?.sendCtrlLetter("c") })
        stack.addArrangedSubview(makeKeyButton("^D") { [weak self] in self?.target?.sendCtrlLetter("d") })
        stack.addArrangedSubview(makeKeyButton("↑") { [weak self] in self?.target?.sendSpecialKey(GHOSTTY_KEY_ARROW_UP) })
        stack.addArrangedSubview(makeKeyButton("↓") { [weak self] in self?.target?.sendSpecialKey(GHOSTTY_KEY_ARROW_DOWN) })
        stack.addArrangedSubview(makeKeyButton("←") { [weak self] in self?.target?.sendSpecialKey(GHOSTTY_KEY_ARROW_LEFT) })
        stack.addArrangedSubview(makeKeyButton("→") { [weak self] in self?.target?.sendSpecialKey(GHOSTTY_KEY_ARROW_RIGHT) })
        stack.addArrangedSubview(makeKeyButton("Paste") { [weak self] in self?.target?.pasteFromClipboard() })
        stack.addArrangedSubview(makeKeyButton("⌄") { [weak self] in _ = self?.target?.resignFirstResponder() })
    }

    private func makeKeyButton(_ title: String, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title
        config.baseBackgroundColor = UIColor.secondarySystemFill
        config.baseForegroundColor = .label
        config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
        config.cornerStyle = .medium
        var titleAttr = AttributedString(title)
        titleAttr.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
        config.attributedTitle = titleAttr
        return UIButton(configuration: config, primaryAction: UIAction { _ in action() })
    }

    private func styleToggle(_ button: UIButton?, active: Bool) {
        guard let button, var config = button.configuration else { return }
        config.baseBackgroundColor = active ? UIColor.systemBlue : UIColor.secondarySystemFill
        config.baseForegroundColor = active ? .white : .label
        button.configuration = config
    }
}

/// Virtualized `UIScrollView` host mirroring macOS `NativeTerminalScrollView`:
/// keeps one bounded `TerminalRenderView` surface and relocates it across the tall virtual document.
@MainActor
final class iOSTerminalContainerView: UIView, UIScrollViewDelegate {
    let scrollView = UIScrollView()
    let renderer: iOSTerminalInputRenderView
    let source = SwiftTermFrameSource()
    let session: MobileTerminalSessionController

    var onFontScaleChange: ((CGFloat) -> Void)?
    var onScrolledStateChange: ((Bool) -> Void)?

    private var currentSettings: NativeTerminalSettings
    private var currentEngine: TerminalSettings.RenderingEngine
    private var geometry: NativeViewport?
    private var isUpdating = false
    private var lastRenderedTopRow: Int?
    private var lastViewport: TerminalStreamViewport?
    private var pinchBaseFontSize: CGFloat = 12
    private var isAtLiveBottom = true

    init(
        session: MobileTerminalSessionController,
        settings: NativeTerminalSettings,
        engine: TerminalSettings.RenderingEngine
    ) {
        self.session = session
        self.currentSettings = settings
        self.currentEngine = engine
        self.renderer = iOSTerminalInputRenderView(frame: .zero, font: settings.uiFont)
        super.init(frame: .zero)

        backgroundColor = settings.theme.background.uiColor
        scrollView.backgroundColor = .clear
        scrollView.delegate = self
        scrollView.alwaysBounceVertical = true
        scrollView.alwaysBounceHorizontal = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.keyboardDismissMode = .interactive
        addSubview(scrollView)

        renderer.frameSource = source
        renderer.bidiHostPolicy = .legacyLeftToRight
        renderer.terminalOutput = session.output
        renderer.onUserInputActivity = { [weak self] in
            self?.scrollToLiveBottom()
        }
        scrollView.addSubview(renderer)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        scrollView.addGestureRecognizer(tap)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        scrollView.addGestureRecognizer(pinch)

        applyAppearance(settings: settings, engine: engine)

        session.onPresentation = { [weak self] reset in
            if reset {
                self?.source.resetPresentation()
                self?.lastRenderedTopRow = nil
            }
            self?.refreshPresentation(force: reset)
        }
        session.onReset = { [weak self] in
            self?.source.resetPresentation()
            self?.lastRenderedTopRow = nil
            self?.renderer.presentExternalFrame()
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let contentFrame = bounds.width > 16 && bounds.height > 8
            ? bounds.insetBy(dx: 8, dy: 4)
            : bounds
        scrollView.frame = contentFrame
        synchronizeViewportAndRender()
    }

    func applyAppearance(settings: NativeTerminalSettings, engine: TerminalSettings.RenderingEngine) {
        currentSettings = settings
        backgroundColor = settings.theme.background.uiColor
        renderer.font = settings.uiFont
        renderer.nativeForegroundColor = settings.theme.foreground.uiColor
        renderer.nativeBackgroundColor = settings.theme.background.uiColor
        if let cursor = settings.theme.cursor {
            renderer.caretColor = cursor.uiColor
        }
        if let cursorText = settings.theme.cursorText {
            renderer.caretTextColor = cursorText.uiColor
        }
        if let selBg = settings.theme.selectionBackground {
            source.selectionBackground = selBg
        }
        if let selFg = settings.theme.selectionForeground {
            source.selectionForeground = selFg
        }
        try? session.driver.applySettings(settings)

        if engine != currentEngine || renderer.isUsingMetalRenderer != (engine == .metal) {
            currentEngine = engine
            try? renderer.setUseMetal(engine == .metal)
        }
        lastRenderedTopRow = nil
        synchronizeViewportAndRender()
    }

    func scrollToLiveBottom() {
        let maxOffsetY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        if abs(scrollView.contentOffset.y - maxOffsetY) > 1 {
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: maxOffsetY), animated: false)
        }
        refreshPresentation(force: true)
    }

    func focusKeyboard() {
        _ = renderer.becomeFirstResponder()
    }

    func copyVisibleText() -> String {
        (try? session.driver.readScreenText()) ?? ""
    }

    @objc private func handleTap() {
        _ = renderer.becomeFirstResponder()
    }

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began:
            pinchBaseFontSize = currentSettings.fontSize
        case .changed:
            let next = min(28, max(8, (pinchBaseFontSize * recognizer.scale).rounded()))
            if abs(next - currentSettings.fontSize) >= 1 {
                onFontScaleChange?(next)
            }
        default:
            break
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isUpdating else { return }
        refreshPresentation(force: false)
    }

    private func synchronizeViewportAndRender() {
        let contentSize = scrollView.bounds.size
        guard contentSize.width > 10, contentSize.height > 10 else { return }
        let cell = renderer.cellSize
        guard cell.width > 0, cell.height > 0 else { return }

        let grid = renderer.gridSize(for: contentSize)
        let scale = window?.screen.scale ?? traitCollection.displayScale
        let effectiveScale = scale > 0 ? scale : 2.0
        let viewport = TerminalStreamViewport(
            columns: UInt16(max(20, grid.columns)),
            rows: UInt16(max(5, grid.rows)),
            widthPixels: UInt32((contentSize.width * effectiveScale).rounded()),
            heightPixels: UInt32((contentSize.height * effectiveScale).rounded()),
            cellWidthPixels: UInt32((cell.width * effectiveScale).rounded()),
            cellHeightPixels: UInt32((cell.height * effectiveScale).rounded())
        )
        if lastViewport != viewport {
            lastViewport = viewport
            session.updateViewport(viewport)
        }
        refreshPresentation(force: true)
    }

    private func refreshPresentation(force: Bool) {
        guard !isUpdating else { return }
        guard scrollView.bounds.width > 10, scrollView.bounds.height > 10 else { return }
        let cell = renderer.cellSize
        guard cell.width > 0, cell.height > 0 else { return }

        isUpdating = true
        defer { isUpdating = false }

        let requestedOffset: CGFloat? = force ? nil : scrollView.contentOffset.y
        guard let presentation = try? session.driver.presentation(
            rowHeight: cell.height,
            viewportHeight: scrollView.bounds.height,
            previous: geometry,
            requestedOffset: requestedOffset
        ) else { return }

        let vp = presentation.viewport
        let frame = presentation.frame
        geometry = vp

        let docWidth = max(scrollView.bounds.width, CGFloat(max(1, frame.columns)) * cell.width)
        let targetContentSize = CGSize(width: docWidth, height: vp.documentHeight)
        if abs(scrollView.contentSize.height - targetContentSize.height) > 0.5
            || abs(scrollView.contentSize.width - targetContentSize.width) > 0.5 {
            scrollView.contentSize = targetContentSize
        }
        if abs(scrollView.contentOffset.y - vp.clampedOffset) > 0.5, !scrollView.isTracking, !scrollView.isDecelerating {
            scrollView.contentOffset = CGPoint(x: scrollView.contentOffset.x, y: vp.clampedOffset)
        }

        if vp.isAtBottom != isAtLiveBottom {
            isAtLiveBottom = vp.isAtBottom
            onScrolledStateChange?(vp.isAtBottom)
        }

        let targetFrame = CGRect(x: 0, y: vp.renderOrigin, width: docWidth, height: vp.renderHeight)
        let frameChanged = renderer.frame != targetFrame
        if frameChanged {
            renderer.frame = targetFrame
        }

        if !force && !frameChanged && lastRenderedTopRow == vp.firstRow {
            return
        }

        source.apply(frame, topLine: vp.firstRow, renderRows: vp.renderRows)
        lastRenderedTopRow = vp.firstRow
        renderer.presentExternalFrame()
    }
}
