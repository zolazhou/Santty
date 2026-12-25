import SwiftUI
import UIKit

/// Imperative handle bridging SwiftUI (`MobileAgentPaneView`) to the underlying
/// `UITextView` so Composer palette actions can focus, inspect caret position, and
/// replace exact UTF-16 trigger ranges without re-triggering the palette.
@MainActor
final class MobileComposerTextController {
    weak var textView: MobileComposerInputTextView?

    var isFocused: Bool {
        textView?.isFirstResponder == true
    }

    var selectedRange: NSRange {
        guard let textView else { return NSRange(location: 0, length: 0) }
        return textView.selectedRange
    }

    func focus() {
        guard let textView, textView.window != nil else { return }
        if !textView.isFirstResponder {
            textView.becomeFirstResponder()
        }
    }

    func blur() {
        guard let textView, textView.isFirstResponder else { return }
        textView.resignFirstResponder()
    }

    /// Replaces `range` (or the current selection when `range == nil`) with `replacement`
    /// while suppressing inline palette re-triggering.
    @discardableResult
    func insertPaletteResult(_ replacement: String, replacing range: NSRange? = nil) -> Bool {
        guard let textView else { return false }
        let current = textView.text ?? ""
        let ns = current as NSString
        let target: NSRange
        if let range {
            guard range.location >= 0, NSMaxRange(range) <= ns.length else { return false }
            target = range
        } else {
            let sel = textView.selectedRange
            let loc = max(0, min(sel.location, ns.length))
            let len = max(0, min(sel.length, ns.length - loc))
            target = NSRange(location: loc, length: len)
        }
        let updated = ns.replacingCharacters(in: target, with: replacement)
        let nextCaret = target.location + (replacement as NSString).length
        textView.applyProgrammaticText(updated, cursorUTF16Location: nextCaret)
        return true
    }

    /// Removes the trigger token if it is still intact at the caret (used when backspacing
    /// out of an empty `/` palette search field).
    @discardableResult
    func deleteSlashTriggerIfIntact(_ trigger: AgentComposerTrigger) -> Bool {
        guard case let .slashCommand(range, "") = trigger,
              let textView else { return false }
        let current = textView.text ?? ""
        guard textView.selectedRange == NSRange(location: NSMaxRange(range), length: 0),
              let swiftRange = Range(range, in: current),
              current[swiftRange] == "/" else {
            return false
        }
        return insertPaletteResult("", replacing: range)
    }
}

/// Custom `UITextView` for the iOS Agent Composer with IME-safe trigger detection,
/// placeholder rendering, and hardware keyboard shortcuts (`⌘⇧P`, `⌘Return`, `Esc`).
final class MobileComposerInputTextView: UITextView {
    private let placeholderLabel = UILabel()
    var onProgrammaticTextApplied: ((String) -> Void)?
    var onToggleCommandPalette: (() -> Void)?
    var onDismissCommandPalette: (() -> Void)?
    var onSubmitShortcut: (() -> Void)?
    var isPaletteVisibleProvider: (() -> Bool)?
    var isApplyingProgrammaticEdit = false

    var placeholderText: String = "" {
        didSet {
            guard oldValue != placeholderText else { return }
            placeholderLabel.text = placeholderText
            placeholderLabel.isHidden = !(text?.isEmpty ?? true)
            setNeedsLayout()
        }
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        configure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configure() {
        backgroundColor = .clear
        font = UIFont.preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        textColor = .label
        tintColor = .tintColor
        textContainerInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        textContainer.lineFragmentPadding = 0
        isScrollEnabled = false
        showsHorizontalScrollIndicator = false
        keyboardDismissMode = .interactive
        autocapitalizationType = .sentences
        autocorrectionType = .default
        smartQuotesType = .no
        smartDashesType = .no

        placeholderLabel.font = font
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = .tertiaryLabel
        placeholderLabel.numberOfLines = 1
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.isUserInteractionEnabled = false
        addSubview(placeholderLabel)
    }

    func updatePlaceholderVisibility() {
        placeholderLabel.isHidden = !(text?.isEmpty ?? true)
    }

    func applyProgrammaticText(_ updated: String, cursorUTF16Location: Int) {
        isApplyingProgrammaticEdit = true
        defer { isApplyingProgrammaticEdit = false }
        text = updated
        let clamped = max(0, min(cursorUTF16Location, (updated as NSString).length))
        selectedRange = NSRange(location: clamped, length: 0)
        updatePlaceholderVisibility()
        onProgrammaticTextApplied?(updated)
        invalidateIntrinsicContentSize()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeholderLabel.font = font
        let inset = textContainerInset
        let width = max(0, bounds.width - inset.left - inset.right)
        let lineHeight = font?.lineHeight ?? 20
        placeholderLabel.frame = CGRect(
            x: inset.left,
            y: inset.top,
            width: width,
            height: ceil(lineHeight)
        )
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands: [UIKeyCommand] = [
            UIKeyCommand(
                input: "p",
                modifierFlags: [.command, .shift],
                action: #selector(handleTogglePaletteShortcut)
            ),
            UIKeyCommand(
                input: "\r",
                modifierFlags: [.command],
                action: #selector(handleSubmitShortcut)
            ),
        ]
        if isPaletteVisibleProvider?() == true {
            commands.append(
                UIKeyCommand(
                    input: UIKeyCommand.inputEscape,
                    modifierFlags: [],
                    action: #selector(handleEscapeShortcut)
                )
            )
        }
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return commands
    }

    @objc private func handleTogglePaletteShortcut() {
        onToggleCommandPalette?()
    }

    @objc private func handleEscapeShortcut() {
        onDismissCommandPalette?()
    }

    @objc private func handleSubmitShortcut() {
        onSubmitShortcut?()
    }
}

/// Self-sizing SwiftUI wrapper around `MobileComposerInputTextView` (1...5 lines, then scrolls).
struct MobileComposerTextView: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let controller: MobileComposerTextController
    let slashTrigger: ComposerSlashPaletteTrigger
    let isPaletteVisible: Bool
    let onPaletteTrigger: (AgentComposerTrigger) -> Void
    let onDidBeginEditing: () -> Void
    let onToggleCommandPalette: () -> Void
    let onDismissCommandPalette: () -> Void
    let onSubmitShortcut: () -> Void

    private static let maxVisibleLines: CGFloat = 5

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> MobileComposerInputTextView {
        let view = MobileComposerInputTextView()
        view.delegate = context.coordinator
        view.text = text
        view.placeholderText = placeholder
        view.updatePlaceholderVisibility()
        controller.textView = view
        wireCallbacks(on: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: MobileComposerInputTextView, context: Context) {
        context.coordinator.parent = self
        controller.textView = uiView
        wireCallbacks(on: uiView, coordinator: context.coordinator)

        if uiView.placeholderText != placeholder {
            uiView.placeholderText = placeholder
        }
        // Only sync external binding resets (e.g. clearing after send) when IME is idle.
        if uiView.markedTextRange == nil, uiView.text != text {
            uiView.isApplyingProgrammaticEdit = true
            uiView.text = text
            let end = (text as NSString).length
            uiView.selectedRange = NSRange(location: end, length: 0)
            uiView.isApplyingProgrammaticEdit = false
            uiView.updatePlaceholderVisibility()
            uiView.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: MobileComposerInputTextView,
        context: Context
    ) -> CGSize? {
        let targetWidth = proposal.width ?? max(200, uiView.bounds.width)
        let lineHeight = uiView.font?.lineHeight ?? 20
        let verticalInset = uiView.textContainerInset.top + uiView.textContainerInset.bottom
        let minHeight = ceil(lineHeight + verticalInset)
        let maxHeight = ceil(lineHeight * Self.maxVisibleLines + verticalInset)
        let fitting = uiView.sizeThatFits(CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
        let clampedHeight = min(maxHeight, max(minHeight, ceil(fitting.height)))
        let shouldScroll = fitting.height > maxHeight + 1
        if uiView.isScrollEnabled != shouldScroll {
            uiView.isScrollEnabled = shouldScroll
        }
        return CGSize(width: targetWidth, height: clampedHeight)
    }

    private func wireCallbacks(on view: MobileComposerInputTextView, coordinator: Coordinator) {
        view.onProgrammaticTextApplied = { [weak coordinator] updated in
            guard let coordinator else { return }
            if coordinator.parent.text != updated {
                coordinator.parent.text = updated
            }
        }
        view.onToggleCommandPalette = { [weak coordinator] in
            coordinator?.parent.onToggleCommandPalette()
        }
        view.onDismissCommandPalette = { [weak coordinator] in
            coordinator?.parent.onDismissCommandPalette()
        }
        view.onSubmitShortcut = { [weak coordinator] in
            coordinator?.parent.onSubmitShortcut()
        }
        view.isPaletteVisibleProvider = { [weak coordinator] in
            coordinator?.parent.isPaletteVisible ?? false
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MobileComposerTextView
        private var pendingEditRange: NSRange?

        init(parent: MobileComposerTextView) {
            self.parent = parent
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.onDidBeginEditing()
        }

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText text: String
        ) -> Bool {
            pendingEditRange = NSRange(location: range.location, length: (text as NSString).length)
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            guard let inputView = textView as? MobileComposerInputTextView else { return }
            let edit = pendingEditRange
            pendingEditRange = nil

            let updated = inputView.text ?? ""
            inputView.updatePlaceholderVisibility()
            if parent.text != updated {
                parent.text = updated
            }
            inputView.invalidateIntrinsicContentSize()

            guard !inputView.isApplyingProgrammaticEdit,
                  inputView.markedTextRange == nil,
                  let edit else {
                return
            }

            if let trigger = AgentComposerTrigger.detect(
                in: updated,
                cursorUTF16Location: inputView.selectedRange.location,
                editedRange: edit,
                slashTrigger: parent.slashTrigger
            ) {
                parent.onPaletteTrigger(trigger)
            }
        }
    }
}
