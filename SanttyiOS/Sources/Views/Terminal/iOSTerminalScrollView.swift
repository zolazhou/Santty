import GhosttyVt
import SwiftTerm
import UIKit

/// UIKit terminal render view backed by SwiftTerm's external-frame `TerminalRenderView`
/// (never instantiating `SwiftTerm.Terminal`), adding `UITextInput` (for full Chinese/CJK IME
/// & dictation support), hardware keyboard, and a customizable 3-pill accessory bar routed
/// directly into `GhosttyVTDriver`.
@MainActor
final class iOSTerminalInputRenderView: TerminalRenderView {
    weak var terminalOutput: NativeTerminalOutput?
    var onUserInputActivity: (() -> Void)?
    var onModifierBarStateChange: (() -> Void)?
    var onOpenCommandPalette: ((Bool) -> Void)?
    var onFocusChange: ((Bool) -> Void)?

    private(set) var stickyCtrl = false
    private(set) var stickyAlt = false
    private(set) var stickyShift = false

    // UITextInput backing state (referenced by `iOSTerminalTextInput.swift`)
    var imeBuffer = TerminalIMEBuffer()
    var markedTextStyle: [NSAttributedString.Key: Any]?
    weak var inputDelegate: (any UITextInputDelegate)?
    lazy var tokenizer: any UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    var currentCursorRect: CGRect = CGRect(x: 0, y: 0, width: 8, height: 16)
    private var markedTextOverlay: TerminalMarkedTextOverlayView?

    private lazy var accessoryBar = TerminalAccessoryToolbar(target: self)

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { accessoryBar }

    // Disable smart punctuation/autocorrect so shell commands are never mangled,
    // while keeping full UITextInput marked-text IME (Chinese Pinyin, Zhuyin, Japanese, etc.).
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
        if ok {
            onFocusChange?(true)
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        accessoryBar.dismissTransientOverlays()
        resetIMEComposition()
        let ok = super.resignFirstResponder()
        hasFocus = false
        if ok {
            onFocusChange?(false)
        }
        return ok
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil, isFirstResponder {
            _ = resignFirstResponder()
        }
        super.willMove(toWindow: newWindow)
    }

    func updateCursorRect(_ rect: CGRect) {
        currentCursorRect = rect
        if markedTextOverlay != nil {
            refreshMarkedTextOverlay()
        }
    }

    func refreshMarkedTextOverlay() {
        guard let marked = imeBuffer.markedText, !marked.isEmpty else {
            markedTextOverlay?.removeFromSuperview()
            markedTextOverlay = nil
            return
        }
        let overlay: TerminalMarkedTextOverlayView
        if let existing = markedTextOverlay {
            overlay = existing
        } else {
            overlay = TerminalMarkedTextOverlayView()
            addSubview(overlay)
            markedTextOverlay = overlay
        }
        overlay.update(text: marked, font: font, cursorRect: currentCursorRect, containerBounds: bounds)
        bringSubviewToFront(overlay)
    }

    func resetIMEComposition() {
        guard !imeBuffer.storage.isEmpty || imeBuffer.hasMarkedText else { return }
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        imeBuffer.reset()
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
        refreshMarkedTextOverlay()
    }

    func openCommandPalette(startInGoToPane: Bool = false) {
        onOpenCommandPalette?(startInGoToPane)
    }

    func toggleStickyCtrl() {
        stickyCtrl.toggle()
        accessoryBar.updateModifiers(ctrl: stickyCtrl, alt: stickyAlt, shift: stickyShift)
        onModifierBarStateChange?()
    }

    func toggleStickyAlt() {
        stickyAlt.toggle()
        accessoryBar.updateModifiers(ctrl: stickyCtrl, alt: stickyAlt, shift: stickyShift)
        onModifierBarStateChange?()
    }

    func toggleStickyShift() {
        stickyShift.toggle()
        accessoryBar.updateModifiers(ctrl: stickyCtrl, alt: stickyAlt, shift: stickyShift)
        onModifierBarStateChange?()
    }

    func activeStickyModifiers() -> GhosttyMods {
        var mods: GhosttyMods = 0
        if stickyCtrl { mods |= GhosttyMods(GHOSTTY_MODS_CTRL) }
        if stickyAlt { mods |= GhosttyMods(GHOSTTY_MODS_ALT) }
        if stickyShift { mods |= GhosttyMods(GHOSTTY_MODS_SHIFT) }
        return mods
    }

    func clearStickyModifiers() {
        guard stickyCtrl || stickyAlt || stickyShift else { return }
        stickyCtrl = false
        stickyAlt = false
        stickyShift = false
        accessoryBar.updateModifiers(ctrl: false, alt: false, shift: false)
    }

    func sendSpecialKey(_ key: GhosttyKey, modifiers: GhosttyMods = 0, clearModifiers: Bool = true) {
        if key != GHOSTTY_KEY_BACKSPACE {
            resetIMEComposition()
        }
        var mods = modifiers
        if clearModifiers {
            mods |= activeStickyModifiers()
            clearStickyModifiers()
        }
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
        resetIMEComposition()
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
            resetIMEComposition()
            let hadCtrl = stickyCtrl
            let hadShift = stickyShift
            let mods = activeStickyModifiers()
            clearStickyModifiers()

            if let scalar = text.lowercased().unicodeScalars.first {
                let key = Self.ghosttyKey(forScalar: scalar.value)
                let shiftedText = hadShift ? text.uppercased() : text
                let event = NativeTerminalKeyEvent(
                    keyCode: 0,
                    key: key,
                    text: hadCtrl ? nil : shiftedText,
                    unshiftedCodepoint: scalar.value,
                    modifiers: mods,
                    consumedModifiers: hadShift ? GhosttyMods(GHOSTTY_MODS_SHIFT) : 0,
                    action: GHOSTTY_KEY_ACTION_PRESS,
                    composing: false,
                    optionAsAlt: true
                )
                _ = try? terminalOutput?.send(.key(event))
                onUserInputActivity?()
                return
            }
        }
        let outgoing: String
        if stickyShift {
            clearStickyModifiers()
            outgoing = text.uppercased()
        } else {
            outgoing = text
        }
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        imeBuffer.commitInsertedText(outgoing)
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
        refreshMarkedTextOverlay()

        _ = try? terminalOutput?.send(.committedText(outgoing))
        onUserInputActivity?()
    }

    func deleteBackward() {
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        let handledInComposition = imeBuffer.deleteBackward()
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
        refreshMarkedTextOverlay()

        guard !handledInComposition else { return }
        sendSpecialKey(GHOSTTY_KEY_BACKSPACE)
    }

    // MARK: - Hardware Keyboard (Bluetooth / Magic Keyboard)

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // While an IME composition (e.g. Chinese Pinyin) is active on a hardware keyboard,
        // let UIKit handle Enter/Space/Backspace/Arrows for candidate selection.
        if imeBuffer.hasMarkedText {
            super.pressesBegan(presses, with: event)
            return
        }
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
        if uiKey.modifierFlags.contains(.command) {
            if uiKey.keyCode == .keyboardK && !uiKey.modifierFlags.contains(.shift) {
                openCommandPalette(startInGoToPane: true)
                return true
            }
            if uiKey.keyCode == .keyboardP && uiKey.modifierFlags.contains(.shift) {
                openCommandPalette(startInGoToPane: false)
                return true
            }
            return false // Let iOS handle Cmd+V/C/etc.
        }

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
    var onOpenCommandPalette: ((Bool) -> Void)?
    var onKeyboardFocusChange: ((Bool) -> Void)?

    private var currentSettings: NativeTerminalSettings
    private var currentEngine: TerminalSettings.RenderingEngine
    private var geometry: NativeViewport?
    private var isUpdating = false
    private var needsDeferredPresentation = false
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
        clipsToBounds = true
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
        renderer.onOpenCommandPalette = { [weak self] goToPane in
            self?.onOpenCommandPalette?(goToPane)
        }
        renderer.onFocusChange = { [weak self] focused in
            self?.onKeyboardFocusChange?(focused)
        }
        scrollView.addSubview(renderer)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        scrollView.addGestureRecognizer(pinch)

        applyAppearance(settings: settings, engine: engine)

        session.onPresentation = { [weak self] reset in
            if reset {
                self?.source.resetPresentation()
                self?.lastRenderedTopRow = nil
            }
            // Always push newly parsed VT output to SwiftTermFrameSource & present immediately,
            // even when `firstRow` did not change (e.g. typing characters on the same line).
            self?.refreshPresentation(force: true)
        }
        session.onReset = { [weak self] in
            self?.source.resetPresentation()
            self?.lastRenderedTopRow = nil
            self?.renderer.presentExternalFrame()
        }
    }

    required init?(coder: NSCoder) { nil }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let safeBounds = bounds.inset(by: safeAreaInsets)
        let contentFrame = safeBounds.width > 16 && safeBounds.height > 8
            ? safeBounds.insetBy(dx: 8, dy: 4)
            : safeBounds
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
        guard !session.observeMode else { return }
        _ = renderer.becomeFirstResponder()
    }

    func dismissKeyboard() {
        _ = renderer.resignFirstResponder()
    }

    func sendCtrlLetter(_ scalar: UnicodeScalar) {
        renderer.sendCtrlLetter(scalar)
    }

    func pasteFromClipboard() {
        renderer.pasteFromClipboard()
    }

    var isKeyboardFocused: Bool {
        renderer.isFirstResponder
    }

    func copyVisibleText() -> String {
        (try? session.driver.readScreenText()) ?? ""
    }

    @objc private func handleTap() {
        guard !session.observeMode else { return }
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
        guard !isUpdating else {
            if force { needsDeferredPresentation = true }
            return
        }
        guard scrollView.bounds.width > 10, scrollView.bounds.height > 10 else { return }
        let cell = renderer.cellSize
        guard cell.width > 0, cell.height > 0 else { return }

        isUpdating = true
        defer {
            isUpdating = false
            if needsDeferredPresentation {
                needsDeferredPresentation = false
                refreshPresentation(force: true)
            }
        }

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

        let cursorScreenRow = max(0, frame.cursor.line - vp.firstRow)
        let cursorCol = max(0, frame.cursor.column)
        renderer.updateCursorRect(
            CGRect(
                x: CGFloat(cursorCol) * cell.width,
                y: CGFloat(cursorScreenRow) * cell.height,
                width: max(2, cell.width),
                height: cell.height
            )
        )

        if !force && !frameChanged && lastRenderedTopRow == vp.firstRow {
            return
        }

        source.apply(frame, topLine: vp.firstRow, renderRows: vp.renderRows)
        lastRenderedTopRow = vp.firstRow
        renderer.presentExternalFrame()
    }
}
