import AppKit

/// Interactive multi-step question panel supporting both standalone docked presentation and
/// embedded rendering inside `AgentComposerView`'s darker outer frosted-glass shell.
/// Follows a clean stepper card layout: bold question title (no close button), radio/checkbox
/// options with optional descriptions + inline "Other"/text input, and a footer row with
/// step pills/dots + `1/N` counter on the left and `Skip` + `Continue`/`Submit` on the right.
@MainActor
final class AgentQuestionPanelView: NSView, NSTextFieldDelegate {
    enum PresentationMode: Equatable {
        case standalone
        case embedded
    }

    private struct DraftAnswer: Equatable {
        var selectedOptionIDs: [String] = []
        var isOtherSelected: Bool = false
        var customText: String = ""
    }

    let presentationMode: PresentationMode
    private let cardView = FlippedContainerView()
    private let glassBackgroundView = NSVisualEffectView()
    private let glassTintView = NSView()
    let countdown = AgentDialogCountdown(labelWithString: "")
    private let eyebrowLabel = NSTextField(labelWithString: "")
    private let promptLabel = NSTextField(wrappingLabelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let bodyScrollView = NSScrollView()
    private let bodyContentView = FlippedContainerView()
    private var optionRows: [AgentQuestionOptionRowView] = []
    private let inputContainerView = FlippedContainerView()
    private var textInputField: NSTextField?
    private let progressView = AgentQuestionProgressView()
    private let skipButton = AgentQuestionSkipButton()
    private let primaryButton = AgentQuestionPrimaryButton()

    private(set) var currentRequest: AgentQuestionRequest?
    private(set) var currentQuestionIndex: Int = 0
    private(set) var focusedOptionIndex: Int?
    private var drafts: [String: DraftAnswer] = [:]
    private var queueCount: Int = 0
    private var isFloatingPane = false
    private(set) var typography: AgentPaneTypography = .default

    var onResolution: ((String, AgentQuestionResolution) -> Void)?
    var onFocusRequest: (() -> Void)?
    var onReturnFocusToComposer: (() -> Void)?
    var onWillCollapse: (() -> Void)?
    var onContentChange: (() -> Void)?

    var hasPendingQuestion: Bool {
        currentRequest != nil
    }

    var currentQuestion: AgentQuestionItem? {
        guard let request = currentRequest, request.questions.indices.contains(currentQuestionIndex) else {
            return nil
        }
        return request.questions[currentQuestionIndex]
    }

    var primaryButtonTitle: String { primaryButton.titleText }
    var isPrimaryButtonEnabled: Bool { primaryButton.isEnabled }
    var progressCounterText: String { progressView.counterText }
    var isProgressVisible: Bool { !progressView.isHidden }
    var promptText: String { promptLabel.stringValue }
    var promptTextField: NSTextField { promptLabel }
    var optionRowFrames: [NSRect] { optionRows.map(\.frame) }
    var optionTitleLabels: [NSTextField] { optionRows.map(\.titleTextField) }
    var optionDescriptionLabels: [NSTextField] { optionRows.map(\.descriptionTextField) }
    var skipButtonFrame: NSRect { skipButton.frame }
    var primaryButtonFrame: NSRect { primaryButton.frame }
    var skipButtonLabelAlignment: NSTextAlignment { skipButton.effectiveLabelAlignment }
    var primaryButtonLabelAlignment: NSTextAlignment { primaryButton.effectiveLabelAlignment }
    var activeTextInputField: NSTextField? { textInputField }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    init(frame frameRect: NSRect = .zero, presentationMode: PresentationMode = .standalone) {
        self.presentationMode = presentationMode
        super.init(frame: frameRect)
        wantsLayer = true
        configureSubviews()
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureSubviews() {
        cardView.wantsLayer = true
        cardView.layer?.cornerRadius = presentationMode == .embedded ? 0 : 16
        cardView.layer?.masksToBounds = presentationMode != .embedded
        addSubview(cardView)

        glassBackgroundView.blendingMode = .withinWindow
        glassBackgroundView.material = .hudWindow
        glassBackgroundView.state = .active
        glassBackgroundView.isHidden = presentationMode == .embedded
        cardView.addSubview(glassBackgroundView)

        glassTintView.wantsLayer = true
        glassTintView.isHidden = presentationMode == .embedded
        cardView.addSubview(glassTintView)

        eyebrowLabel.font = typography.bodyFont(ofSize: typography.approvalBadgeFontSize, weight: .medium)
        eyebrowLabel.textColor = SanttyColors.textTertiary
        eyebrowLabel.lineBreakMode = .byTruncatingTail
        eyebrowLabel.maximumNumberOfLines = 1
        eyebrowLabel.isHidden = true
        cardView.addSubview(eyebrowLabel)
        countdown.font = typography.codeFont(ofSize: typography.approvalBadgeFontSize, weight: .medium)
        countdown.alignment = .right
        cardView.addSubview(countdown)

        promptLabel.font = typography.bodyFont(ofSize: typography.approvalTitleFontSize + 1, weight: .semibold)
        promptLabel.textColor = SanttyColors.textPrimary
        promptLabel.lineBreakMode = .byWordWrapping
        promptLabel.maximumNumberOfLines = 4
        promptLabel.cell?.truncatesLastVisibleLine = true
        promptLabel.isEditable = false
        promptLabel.isSelectable = false
        cardView.addSubview(promptLabel)

        hintLabel.font = typography.bodyFont(ofSize: typography.approvalSubtitleFontSize, weight: .regular)
        hintLabel.textColor = SanttyColors.textTertiary
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.maximumNumberOfLines = 1
        hintLabel.isHidden = true
        cardView.addSubview(hintLabel)

        bodyScrollView.drawsBackground = false
        bodyScrollView.contentView.drawsBackground = false
        bodyScrollView.borderType = .noBorder
        bodyScrollView.hasVerticalScroller = true
        bodyScrollView.hasHorizontalScroller = false
        bodyScrollView.autohidesScrollers = true
        bodyScrollView.scrollerStyle = .overlay
        bodyScrollView.documentView = bodyContentView
        cardView.addSubview(bodyScrollView)

        inputContainerView.wantsLayer = true
        inputContainerView.layer?.cornerRadius = 10
        inputContainerView.layer?.masksToBounds = true
        inputContainerView.isHidden = true
        bodyContentView.addSubview(inputContainerView)

        progressView.onSelectIndex = { [weak self] idx in
            self?.selectQuestion(at: idx)
        }
        cardView.addSubview(progressView)

        skipButton.toolTip = "Skip (Esc)"
        skipButton.onPress = { [weak self] in
            self?.skipTapped()
        }
        cardView.addSubview(skipButton)

        primaryButton.toolTip = "Continue / Submit (Return)"
        primaryButton.onPress = { [weak self] in
            self?.primaryTapped()
        }
        cardView.addSubview(primaryButton)
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        guard self.typography != typography else { return }
        self.typography = typography
        eyebrowLabel.font = typography.bodyFont(ofSize: typography.approvalBadgeFontSize, weight: .medium)
        promptLabel.font = typography.bodyFont(ofSize: typography.approvalTitleFontSize + 1, weight: .semibold)
        hintLabel.font = typography.bodyFont(ofSize: typography.approvalSubtitleFontSize, weight: .regular)
        textInputField?.font = typography.bodyFont(ofSize: typography.approvalOptionFontSize, weight: .regular)
        countdown.font = typography.codeFont(ofSize: typography.approvalBadgeFontSize, weight: .medium)
        progressView.applyTypography(typography)
        skipButton.applyTypography(typography)
        primaryButton.applyTypography(typography)
        for row in optionRows {
            row.applyTypography(typography)
        }
        needsLayout = true
    }

    func update(pendingQuestions: [AgentQuestionRequest]) {
        queueCount = pendingQuestions.count
        let next = pendingQuestions.first
        countdown.expiresAt = next?.expiresAt
        let hadFocusedDescendant: Bool = {
            guard next == nil, let view = window?.firstResponder as? NSView else { return false }
            return view.isDescendant(of: self)
        }()
        if (next == nil || next?.questions.isEmpty == true), currentRequest != nil {
            onWillCollapse?()
        }
        isHidden = (next == nil)

        guard let next, !next.questions.isEmpty else {
            currentRequest = nil
            currentQuestionIndex = 0
            focusedOptionIndex = nil
            drafts.removeAll()
            clearOptionRows()
            removeTextInputField()
            inputContainerView.isHidden = true
            if hadFocusedDescendant {
                onReturnFocusToComposer?()
            }
            onContentChange?()
            return
        }

        let isNewRequest = currentRequest?.id != next.id
        currentRequest = next
        if isNewRequest {
            currentQuestionIndex = 0
            drafts = Self.initialDrafts(for: next)
            rebuildCurrentQuestionViews()
        } else if !next.questions.indices.contains(currentQuestionIndex) {
            currentQuestionIndex = 0
            rebuildCurrentQuestionViews()
        } else {
            refreshQuestionControlsState()
        }
        needsLayout = true
        onContentChange?()
    }

    func selectQuestion(at index: Int) {
        guard let request = currentRequest, request.questions.indices.contains(index), index != currentQuestionIndex else {
            return
        }
        onFocusRequest?()
        commitTextFieldToDraft()
        currentQuestionIndex = index
        rebuildCurrentQuestionViews()
        needsLayout = true
        onContentChange?()
    }

    func selectOption(at index: Int) {
        guard let question = currentQuestion else { return }
        let total = totalOptionCount(for: question)
        guard index >= 0, index < total else { return }
        var draft = drafts[question.id] ?? DraftAnswer()
        let isOtherRow = question.allowsOther && index == question.options.count

        switch question.inputKind {
        case .singleSelect:
            if isOtherRow {
                draft.selectedOptionIDs = []
                draft.isOtherSelected = true
            } else {
                let optionID = question.options[index].id
                draft.selectedOptionIDs = [optionID]
                draft.isOtherSelected = false
            }
        case .multiSelect:
            if isOtherRow {
                draft.isOtherSelected.toggle()
            } else {
                let optionID = question.options[index].id
                if let existingIdx = draft.selectedOptionIDs.firstIndex(of: optionID) {
                    draft.selectedOptionIDs.remove(at: existingIdx)
                } else {
                    draft.selectedOptionIDs.append(optionID)
                }
            }
        case .text:
            return
        }

        drafts[question.id] = draft
        focusedOptionIndex = index
        syncTextInputVisibility(for: question, draft: draft, focusIfShown: isOtherRow && draft.isOtherSelected)
        refreshQuestionControlsState()
        needsLayout = true
        onContentChange?()
    }

    func setCustomText(_ text: String) {
        guard let question = currentQuestion else { return }
        var draft = drafts[question.id] ?? DraftAnswer()
        draft.customText = text
        if question.allowsOther, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if question.inputKind == .singleSelect {
                draft.selectedOptionIDs = []
            }
            draft.isOtherSelected = true
        }
        drafts[question.id] = draft
        if let field = textInputField, field.stringValue != text {
            field.stringValue = text
        }
        refreshQuestionControlsState()
    }

    func moveSelection(by delta: Int) {
        guard let question = currentQuestion else { return }
        let total = totalOptionCount(for: question)
        guard total > 0 else { return }
        let nextIdx: Int
        if let current = focusedOptionIndex {
            nextIdx = (current + delta + total) % total
        } else {
            nextIdx = delta >= 0 ? 0 : (total - 1)
        }
        focusedOptionIndex = nextIdx
        if question.inputKind == .singleSelect {
            selectOption(at: nextIdx)
        } else {
            refreshQuestionControlsState()
        }
    }

    @discardableResult
    func activateOption(number: Int) -> Bool {
        guard let question = currentQuestion else { return false }
        let idx = number - 1
        let total = totalOptionCount(for: question)
        guard idx >= 0, idx < total else { return false }
        let isOtherRow = question.allowsOther && idx == question.options.count

        if question.inputKind == .singleSelect, !isOtherRow {
            let optionID = question.options[idx].id
            let alreadySelected = drafts[question.id]?.selectedOptionIDs == [optionID]
            if alreadySelected {
                continueOrSubmit()
            } else {
                selectOption(at: idx)
            }
            return true
        }
        selectOption(at: idx)
        return true
    }

    func continueOrSubmit() {
        guard let request = currentRequest, let question = currentQuestion else { return }
        commitTextFieldToDraft()
        guard hasValidAnswer(for: question) else { return }

        if currentQuestionIndex < request.questions.count - 1 {
            currentQuestionIndex += 1
            rebuildCurrentQuestionViews()
            needsLayout = true
            onContentChange?()
        } else {
            submitCollectedAnswers(for: request)
        }
    }

    func skipCurrentOrCancel() {
        guard let request = currentRequest, let question = currentQuestion else { return }
        // Clear current question's draft when explicitly skipped.
        drafts[question.id] = DraftAnswer()
        if currentQuestionIndex < request.questions.count - 1 {
            currentQuestionIndex += 1
            rebuildCurrentQuestionViews()
            needsLayout = true
            onContentChange?()
        } else {
            let answers = buildAnswers(for: request)
            if answers.contains(where: { !$0.isEmpty }) {
                onResolution?(request.id, .answered(answers))
            } else {
                onResolution?(request.id, .cancelled)
            }
        }
    }

    @discardableResult
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard hasPendingQuestion, let request = currentRequest else { return false }
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let ch = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if (event.keyCode == 126 && mods.isEmpty) || (mods == .control && ch == "p") {
            moveSelection(by: -1)
            return true
        }
        if (event.keyCode == 125 && mods.isEmpty) || (mods == .control && ch == "n") {
            moveSelection(by: 1)
            return true
        }
        if event.keyCode == 123, mods.isEmpty, request.questions.count > 1, currentQuestionIndex > 0 {
            selectQuestion(at: currentQuestionIndex - 1)
            return true
        }
        if event.keyCode == 124, mods.isEmpty, request.questions.count > 1, currentQuestionIndex < request.questions.count - 1 {
            selectQuestion(at: currentQuestionIndex + 1)
            return true
        }
        if event.keyCode == 49, mods.isEmpty, let question = currentQuestion, question.inputKind == .multiSelect {
            if let focused = focusedOptionIndex {
                selectOption(at: focused)
                return true
            }
        }
        if (event.keyCode == 36 || event.keyCode == 76), mods.isEmpty {
            continueOrSubmit()
            return true
        }
        if event.keyCode == 53, mods.isEmpty {
            skipCurrentOrCancel()
            return true
        }
        if mods.isEmpty, let num = Self.optionNumber(for: event) {
            return activateOption(number: num)
        }
        return false
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === textInputField, let question = currentQuestion else {
            return
        }
        var draft = drafts[question.id] ?? DraftAnswer()
        draft.customText = field.stringValue
        drafts[question.id] = draft
        refreshQuestionControlsState()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            continueOrSubmit()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            skipCurrentOrCancel()
            return true
        }
        return false
    }

    // MARK: - Layout & Appearance

    func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        guard let request = currentRequest, let question = currentQuestion else { return 0 }
        let plan = computeLayout(for: request, question: question, containerWidth: width, maxCardHeight: nil)
        return presentationMode == .embedded ? plan.cardHeight : (plan.cardHeight + 8)
    }

    override func layout() {
        super.layout()
        guard let request = currentRequest, let question = currentQuestion else { return }
        let availableCardH = presentationMode == .embedded
            ? max(96, bounds.height)
            : max(96, bounds.height - 8)
        let plan = computeLayout(for: request, question: question, containerWidth: bounds.width, maxCardHeight: availableCardH)

        if presentationMode == .embedded {
            cardView.frame = bounds
            glassBackgroundView.frame = .zero
            glassTintView.frame = .zero
        } else {
            let col = AgentColumnMetrics.columnFrame(in: bounds.width, typography: typography)
            let cardH = min(availableCardH, max(96, plan.cardHeight))
            cardView.frame = NSRect(x: col.x, y: 4, width: col.width, height: cardH)
            glassBackgroundView.frame = cardView.bounds
            glassTintView.frame = cardView.bounds
        }

        if !eyebrowLabel.isHidden {
            eyebrowLabel.frame = plan.eyebrowFrame
        }
        promptLabel.frame = plan.promptFrame
        countdown.frame = plan.countdownFrame
        if !hintLabel.isHidden {
            hintLabel.frame = plan.hintFrame
        }

        bodyScrollView.frame = plan.bodyFrame
        bodyContentView.frame = NSRect(x: 0, y: 0, width: plan.bodyFrame.width, height: max(plan.bodyFrame.height, plan.bodyContentHeight))

        for (idx, row) in optionRows.enumerated() where plan.optionFrames.indices.contains(idx) {
            row.frame = plan.optionFrames[idx]
        }

        if let inputFrame = plan.inputFrame {
            inputContainerView.frame = inputFrame
            if let field = textInputField {
                let insetX: CGFloat = 12
                let fieldH = max(22, inputFrame.height - 12)
                field.frame = NSRect(
                    x: insetX,
                    y: floor((inputFrame.height - fieldH) / 2),
                    width: max(20, inputFrame.width - insetX * 2),
                    height: fieldH
                )
            }
        } else {
            inputContainerView.frame = .zero
        }

        if !progressView.isHidden {
            progressView.frame = plan.progressFrame
        }
        skipButton.frame = plan.skipFrame
        primaryButton.frame = plan.primaryFrame
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hasPendingQuestion else { return nil }
        let localPoint = convert(point, from: superview)
        guard cardView.frame.contains(localPoint) else { return nil }
        return super.hitTest(point)
    }

    func updateAppearance(isFloating: Bool? = nil) {
        if let isFloating {
            isFloatingPane = isFloating
        }
        if presentationMode == .standalone {
            glassBackgroundView.blendingMode = .withinWindow
            glassBackgroundView.material = .hudWindow
            glassBackgroundView.state = .active
        }
        let tintAlpha: CGFloat = 0.52

        effectiveAppearance.performAsCurrentDrawingAppearance {
            cardView.layer?.backgroundColor = NSColor.clear.cgColor
            if presentationMode == .embedded {
                cardView.layer?.borderWidth = 0
                cardView.layer?.borderColor = nil
            } else {
                cardView.layer?.borderWidth = 1
                cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.15).cgColor
                glassTintView.layer?.backgroundColor = NSColor.black.withAlphaComponent(tintAlpha).cgColor
            }
            inputContainerView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
            inputContainerView.layer?.borderWidth = 1
            inputContainerView.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        }
        progressView.updateAppearance()
        skipButton.updateAppearance()
        primaryButton.updateAppearance()
        for row in optionRows {
            row.updateAppearance()
        }
    }

    // MARK: - Private Builders & Helpers

    private static func initialDrafts(for request: AgentQuestionRequest) -> [String: DraftAnswer] {
        var result: [String: DraftAnswer] = [:]
        for q in request.questions {
            var draft = DraftAnswer()
            if let def = q.defaultValue, !def.isEmpty {
                if q.inputKind == .text {
                    draft.customText = def
                } else if q.options.contains(where: { $0.id == def || $0.label == def }) {
                    let matchedID = q.options.first(where: { $0.id == def || $0.label == def })?.id ?? def
                    draft.selectedOptionIDs = [matchedID]
                }
            }
            result[q.id] = draft
        }
        return result
    }

    private func rebuildCurrentQuestionViews() {
        clearOptionRows()
        removeTextInputField()

        guard let request = currentRequest, let question = currentQuestion else { return }
        let draft = drafts[question.id] ?? DraftAnswer()

        // Optional eyebrow (header or multi-question overall title)
        let eyebrowText: String? = {
            if let header = question.header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty {
                return header
            }
            if let reqTitle = request.title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reqTitle.isEmpty,
               reqTitle != question.prompt {
                return reqTitle
            }
            if queueCount > 1 {
                return "Question \(1) of \(queueCount)"
            }
            return nil
        }()
        if let eyebrowText {
            eyebrowLabel.stringValue = eyebrowText
            eyebrowLabel.isHidden = false
        } else {
            eyebrowLabel.stringValue = ""
            eyebrowLabel.isHidden = true
        }

        promptLabel.stringValue = question.prompt

        if question.inputKind == .multiSelect {
            hintLabel.stringValue = "Select one or more"
            hintLabel.isHidden = false
        } else {
            hintLabel.stringValue = ""
            hintLabel.isHidden = true
        }

        if question.inputKind != .text {
            let isMulti = (question.inputKind == .multiSelect)
            for (idx, option) in question.options.enumerated() {
                let row = AgentQuestionOptionRowView(
                    title: option.label,
                    description: option.description,
                    isMultiSelect: isMulti,
                    typography: typography
                )
                row.onClick = { [weak self] in
                    guard let self else { return }
                    self.onFocusRequest?()
                    self.selectOption(at: idx)
                    if !(question.allowsOther && self.drafts[question.id]?.isOtherSelected == true) {
                        self.onReturnFocusToComposer?()
                    }
                }
                bodyContentView.addSubview(row)
                optionRows.append(row)
            }
            if question.allowsOther {
                let otherIndex = question.options.count
                let otherRow = AgentQuestionOptionRowView(
                    title: "Other",
                    description: "Provide a custom answer",
                    isMultiSelect: isMulti,
                    typography: typography
                )
                otherRow.onClick = { [weak self] in
                    guard let self else { return }
                    self.onFocusRequest?()
                    self.selectOption(at: otherIndex)
                }
                bodyContentView.addSubview(otherRow)
                optionRows.append(otherRow)
            }
        }

        // Focused option index for keyboard navigation
        if let firstSelectedID = draft.selectedOptionIDs.first,
           let idx = question.options.firstIndex(where: { $0.id == firstSelectedID }) {
            focusedOptionIndex = idx
        } else if draft.isOtherSelected, question.allowsOther {
            focusedOptionIndex = question.options.count
        } else {
            focusedOptionIndex = nil
        }

        syncTextInputVisibility(for: question, draft: draft, focusIfShown: question.inputKind == .text)
        bodyScrollView.contentView.scroll(to: .zero)
        bodyScrollView.reflectScrolledClipView(bodyScrollView.contentView)
        refreshQuestionControlsState()
    }

    private func syncTextInputVisibility(
        for question: AgentQuestionItem,
        draft: DraftAnswer,
        focusIfShown: Bool
    ) {
        let shouldShow = (question.inputKind == .text) || (question.allowsOther && draft.isOtherSelected)
        inputContainerView.isHidden = !shouldShow
        guard shouldShow else {
            if let field = textInputField, let firstResp = window?.firstResponder as? NSView, firstResp.isDescendant(of: field) {
                onReturnFocusToComposer?()
            }
            return
        }

        let needsNewField: Bool
        if let existing = textInputField {
            needsNewField = (existing is NSSecureTextField) != question.isSecret
        } else {
            needsNewField = true
        }

        if needsNewField {
            removeTextInputField()
            let field: NSTextField = question.isSecret ? NSSecureTextField() : NSTextField()
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.font = typography.bodyFont(ofSize: typography.approvalOptionFontSize, weight: .regular)
            field.textColor = SanttyColors.textPrimary
            field.delegate = self
            field.maximumNumberOfLines = 1
            field.lineBreakMode = .byTruncatingTail
            inputContainerView.addSubview(field)
            textInputField = field
        }

        if let field = textInputField {
            let placeholder = question.placeholder ?? (question.inputKind == .text ? "Type your answer…" : "Enter custom answer…")
            field.placeholderAttributedString = NSAttributedString(
                string: placeholder,
                attributes: [
                    .font: typography.bodyFont(ofSize: typography.approvalOptionFontSize, weight: .regular),
                    .foregroundColor: SanttyColors.textTertiary,
                ]
            )
            if field.stringValue != draft.customText {
                field.stringValue = draft.customText
            }
            if focusIfShown, let window {
                window.makeFirstResponder(field)
            }
        }
    }

    private func refreshQuestionControlsState() {
        guard let request = currentRequest, let question = currentQuestion else { return }
        let draft = drafts[question.id] ?? DraftAnswer()

        for (idx, row) in optionRows.enumerated() {
            let isOtherRow = question.allowsOther && idx == question.options.count
            let isSelected: Bool
            if isOtherRow {
                isSelected = draft.isOtherSelected
            } else if question.options.indices.contains(idx) {
                isSelected = draft.selectedOptionIDs.contains(question.options[idx].id)
            } else {
                isSelected = false
            }
            row.isSelectedOption = isSelected
            row.isKeyboardFocused = (focusedOptionIndex == idx)
        }

        let isMultiQuestion = request.questions.count > 1
        progressView.isHidden = !isMultiQuestion
        if isMultiQuestion {
            let answeredIndices = Set(request.questions.enumerated().compactMap { idx, q -> Int? in
                hasValidAnswer(for: q) ? idx : nil
            })
            progressView.configure(
                currentIndex: currentQuestionIndex,
                totalCount: request.questions.count,
                answeredIndices: answeredIndices,
                typography: typography
            )
        }

        let isLastQuestion = currentQuestionIndex >= request.questions.count - 1
        primaryButton.titleText = isLastQuestion ? "Submit" : "Continue"
        primaryButton.isEnabled = hasValidAnswer(for: question)
    }

    private func commitTextFieldToDraft() {
        guard let question = currentQuestion, let field = textInputField, !inputContainerView.isHidden else { return }
        var draft = drafts[question.id] ?? DraftAnswer()
        draft.customText = field.stringValue
        drafts[question.id] = draft
    }

    private func hasValidAnswer(for question: AgentQuestionItem) -> Bool {
        let draft = drafts[question.id] ?? DraftAnswer()
        let trimmedCustom = draft.customText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch question.inputKind {
        case .text:
            return !trimmedCustom.isEmpty
        case .singleSelect:
            if draft.isOtherSelected {
                return !trimmedCustom.isEmpty
            }
            return !draft.selectedOptionIDs.isEmpty
        case .multiSelect:
            if !draft.selectedOptionIDs.isEmpty {
                return true
            }
            return draft.isOtherSelected && !trimmedCustom.isEmpty
        }
    }

    private func buildAnswers(for request: AgentQuestionRequest) -> [AgentQuestionAnswer] {
        request.questions.map { question in
            let draft = drafts[question.id] ?? DraftAnswer()
            let trimmedCustom = draft.customText.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveCustom: String? = {
                if question.inputKind == .text {
                    return trimmedCustom.isEmpty ? nil : trimmedCustom
                }
                return (draft.isOtherSelected && !trimmedCustom.isEmpty) ? trimmedCustom : nil
            }()

            var displayValues: [String] = []
            for optionID in draft.selectedOptionIDs {
                let label = question.options.first(where: { $0.id == optionID })?.label ?? optionID
                displayValues.append(label)
            }
            if let effectiveCustom {
                displayValues.append(question.isSecret ? "••••••••" : effectiveCustom)
            }

            return AgentQuestionAnswer(
                questionID: question.id,
                selectedOptionIDs: draft.selectedOptionIDs,
                customText: effectiveCustom,
                displayValues: displayValues
            )
        }
    }

    private func submitCollectedAnswers(for request: AgentQuestionRequest) {
        let answers = buildAnswers(for: request)
        onResolution?(request.id, .answered(answers))
    }

    private func totalOptionCount(for question: AgentQuestionItem) -> Int {
        guard question.inputKind != .text else { return 0 }
        return question.options.count + (question.allowsOther ? 1 : 0)
    }

    private func clearOptionRows() {
        for row in optionRows { row.removeFromSuperview() }
        optionRows.removeAll()
    }

    private func removeTextInputField() {
        textInputField?.removeFromSuperview()
        textInputField = nil
    }

    private func skipTapped() {
        onFocusRequest?()
        skipCurrentOrCancel()
        if currentRequest == nil || inputContainerView.isHidden {
            onReturnFocusToComposer?()
        }
    }

    private func primaryTapped() {
        onFocusRequest?()
        continueOrSubmit()
        if currentRequest == nil || inputContainerView.isHidden {
            onReturnFocusToComposer?()
        }
    }

    private static func optionNumber(for event: NSEvent) -> Int? {
        if let ch = event.charactersIgnoringModifiers, ch.count == 1,
           let num = Int(ch), (1...9).contains(num) {
            return num
        }
        switch event.keyCode {
        case 18, 83: return 1
        case 19, 84: return 2
        case 20, 85: return 3
        case 21, 86: return 4
        case 23, 87: return 5
        case 22, 88: return 6
        case 26, 89: return 7
        case 28, 91: return 8
        case 25, 92: return 9
        default: return nil
        }
    }

    // MARK: - Unified Layout Engine

    private struct LayoutPlan {
        let cardHeight: CGFloat
        let eyebrowFrame: NSRect
        let countdownFrame: NSRect
        let promptFrame: NSRect
        let hintFrame: NSRect
        let bodyFrame: NSRect
        let bodyContentHeight: CGFloat
        let optionFrames: [NSRect]
        let inputFrame: NSRect?
        let progressFrame: NSRect
        let skipFrame: NSRect
        let primaryFrame: NSRect
    }

    private func computeLayout(
        for request: AgentQuestionRequest,
        question: AgentQuestionItem,
        containerWidth: CGFloat,
        maxCardHeight: CGFloat?
    ) -> LayoutPlan {
        let cardWidth: CGFloat = presentationMode == .embedded
            ? max(160, containerWidth)
            : AgentColumnMetrics.columnFrame(in: containerWidth, typography: typography).width
        let padX: CGFloat = 18
        let padTop: CGFloat = presentationMode == .embedded ? 14 : 16
        let padBottom: CGFloat = presentationMode == .embedded ? 12 : 16
        let innerW = max(120, cardWidth - padX * 2)

        var y = padTop

        let countdownW: CGFloat = request.expiresAt == nil ? 0 : ceil(58 * typography.chromeScale)
        let countdownFrame = NSRect(
            x: cardWidth - padX - countdownW, y: y, width: countdownW, height: ceil(typography.approvalBadgeFontSize + 5)
        )

        // 1. Optional eyebrow
        var eyebrowFrame = NSRect.zero
        if !eyebrowLabel.isHidden {
            let font = typography.bodyFont(ofSize: typography.approvalBadgeFontSize, weight: .medium)
            let h = ceil(font.ascender - font.descender + font.leading + 2)
            eyebrowFrame = NSRect(x: padX, y: y, width: innerW - countdownW, height: h)
            y += h + 4
        }

        // 2. Reserve space for the countdown on the first visible line.
        let promptW = eyebrowLabel.isHidden ? innerW - countdownW : innerW
        let promptFont = typography.bodyFont(ofSize: typography.approvalTitleFontSize + 1, weight: .semibold)
        let promptH = AgentQuestionLabelMetrics.measureHeight(
            text: question.prompt,
            font: promptFont,
            width: promptW,
            maximumNumberOfLines: 4,
            minLineExtra: 3
        )
        let promptFrame = NSRect(x: padX, y: y, width: promptW, height: promptH)
        y += promptH

        // 3. Optional multi-select hint
        var hintFrame = NSRect.zero
        if !hintLabel.isHidden {
            y += 4
            let hintFont = typography.bodyFont(ofSize: typography.approvalSubtitleFontSize, weight: .regular)
            let h = ceil(hintFont.ascender - hintFont.descender + hintFont.leading + 2)
            hintFrame = NSRect(x: padX, y: y, width: innerW, height: h)
            y += h
        }

        // 4. Measure options + optional text input inside scrollable body
        let bodyTopGap: CGFloat = 12
        y += bodyTopGap

        var optionFrames: [NSRect] = []
        var contentY: CGFloat = 0
        let optionGap: CGFloat = 4
        for (idx, row) in optionRows.enumerated() {
            let rowH = AgentQuestionOptionRowView.requiredHeight(
                title: row.titleText,
                description: row.descriptionText,
                width: innerW,
                typography: typography
            )
            optionFrames.append(NSRect(x: 0, y: contentY, width: innerW, height: rowH))
            contentY += rowH
            if idx < optionRows.count - 1 {
                contentY += optionGap
            }
        }

        var inputFrame: NSRect?
        if !inputContainerView.isHidden {
            if !optionFrames.isEmpty {
                contentY += 8
            }
            let inputH = max(36, ceil(typography.approvalOptionFontSize + 22))
            inputFrame = NSRect(x: 0, y: contentY, width: innerW, height: inputH)
            contentY += inputH
        }

        let bodyContentHeight = max(24, contentY)

        // 5. Measure footer controls
        let primarySize = primaryButton.preferredSize(typography: typography)
        let skipSize = skipButton.preferredSize(typography: typography)
        let progressSize = progressView.isHidden ? .zero : progressView.preferredSize(typography: typography)
        let footerTopGap: CGFloat = 14
        let footerH = max(primarySize.height, skipSize.height, progressSize.height)

        var visibleBodyH = bodyContentHeight
        let maxUnclampedBodyH = ceil(260 * max(1, typography.scale))
        visibleBodyH = min(visibleBodyH, maxUnclampedBodyH)
        if let maxCardHeight {
            let remaining = maxCardHeight - y - footerTopGap - footerH - padBottom
            visibleBodyH = max(min(bodyContentHeight, 44), min(visibleBodyH, remaining))
        }
        let bodyFrame = NSRect(x: padX, y: y, width: innerW, height: visibleBodyH)
        y += visibleBodyH + footerTopGap

        // 6. Position footer: left = stepper progress (dots + 1/N), right = Skip + Continue/Submit
        let actionsGap: CGFloat = 10
        let primaryFrame = NSRect(
            x: cardWidth - padX - primarySize.width,
            y: y + floor((footerH - primarySize.height) / 2),
            width: primarySize.width,
            height: primarySize.height
        )
        let skipFrame = NSRect(
            x: primaryFrame.minX - actionsGap - skipSize.width,
            y: y + floor((footerH - skipSize.height) / 2),
            width: skipSize.width,
            height: skipSize.height
        )
        let progressFrame = NSRect(
            x: padX,
            y: y + floor((footerH - progressSize.height) / 2),
            width: min(progressSize.width, max(0, skipFrame.minX - padX - 10)),
            height: progressSize.height
        )
        y += footerH

        let cardHeight = y + padBottom
        return LayoutPlan(
            cardHeight: cardHeight,
            eyebrowFrame: eyebrowFrame,
            countdownFrame: countdownFrame,
            promptFrame: promptFrame,
            hintFrame: hintFrame,
            bodyFrame: bodyFrame,
            bodyContentHeight: bodyContentHeight,
            optionFrames: optionFrames,
            inputFrame: inputFrame,
            progressFrame: progressFrame,
            skipFrame: skipFrame,
            primaryFrame: primaryFrame
        )
    }
}

// MARK: - Wrapping Label Measurement

@MainActor
private enum AgentQuestionLabelMetrics {
    private static let measurementField: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.isEditable = false
        field.isSelectable = false
        field.lineBreakMode = .byWordWrapping
        return field
    }()

    static func measureHeight(
        text: String,
        font: NSFont,
        width: CGFloat,
        maximumNumberOfLines: Int = 0,
        minLineExtra: CGFloat = 2
    ) -> CGFloat {
        let minSingleLineH = ceil(font.ascender - font.descender + font.leading + minLineExtra)
        guard width > 4, !text.isEmpty else {
            return minSingleLineH
        }
        measurementField.font = font
        measurementField.maximumNumberOfLines = maximumNumberOfLines
        measurementField.lineBreakMode = .byWordWrapping
        measurementField.cell?.truncatesLastVisibleLine = maximumNumberOfLines > 0
        measurementField.stringValue = text
        let fitted = measurementField.cell?.cellSize(
            forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
        ) ?? measurementField.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude))
        return max(minSingleLineH, ceil(fitted.height))
    }
}

// MARK: - Option Row View (Radio / Checkbox + Title + Optional Description)

@MainActor
private final class AgentQuestionOptionRowView: NSControl {
    let titleText: String
    let descriptionText: String?
    let isMultiSelect: Bool

    private let indicatorView = NSView()
    private let indicatorInnerView = NSView()
    private let checkIconView = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let descriptionLabel = NSTextField(wrappingLabelWithString: "")
    var titleTextField: NSTextField { titleLabel }
    var descriptionTextField: NSTextField { descriptionLabel }
    private var typography: AgentPaneTypography
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false

    var isSelectedOption: Bool = false {
        didSet {
            guard oldValue != isSelectedOption else { return }
            updateAppearance()
        }
    }

    var isKeyboardFocused: Bool = false {
        didSet {
            guard oldValue != isKeyboardFocused else { return }
            updateAppearance()
        }
    }

    var onClick: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    init(
        title: String,
        description: String?,
        isMultiSelect: Bool,
        typography: AgentPaneTypography
    ) {
        self.titleText = title
        let trimmedDesc = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.descriptionText = (trimmedDesc?.isEmpty == false) ? trimmedDesc : nil
        self.isMultiSelect = isMultiSelect
        self.typography = typography
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10

        indicatorView.wantsLayer = true
        addSubview(indicatorView)

        indicatorInnerView.wantsLayer = true
        indicatorInnerView.isHidden = isMultiSelect
        indicatorView.addSubview(indicatorInnerView)

        checkIconView.unregisterDraggedTypes()
        checkIconView.imageScaling = .scaleProportionallyDown
        checkIconView.contentTintColor = .white
        checkIconView.isHidden = !isMultiSelect
        indicatorView.addSubview(checkIconView)

        titleLabel.stringValue = title
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 0
        titleLabel.cell?.truncatesLastVisibleLine = false
        addSubview(titleLabel)

        if let desc = self.descriptionText {
            descriptionLabel.stringValue = desc
            descriptionLabel.isEditable = false
            descriptionLabel.isSelectable = false
            descriptionLabel.lineBreakMode = .byWordWrapping
            descriptionLabel.maximumNumberOfLines = 0
            descriptionLabel.cell?.truncatesLastVisibleLine = false
            descriptionLabel.isHidden = false
        } else {
            descriptionLabel.isHidden = true
        }
        addSubview(descriptionLabel)

        configureCheckIcon()
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func applyTypography(_ typography: AgentPaneTypography) {
        self.typography = typography
        configureCheckIcon()
        updateAppearance()
        needsLayout = true
    }

    private func configureCheckIcon() {
        let cfg = NSImage.SymbolConfiguration(
            pointSize: max(9, ceil(10 * typography.chromeScale)),
            weight: .bold
        )
        checkIconView.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Selected")?
            .withSymbolConfiguration(cfg)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        return bounds.contains(localPoint) ? self : nil
    }

    override func layout() {
        super.layout()
        let padX: CGFloat = 10
        let padY: CGFloat = 8
        let indicatorSize = ceil(16 * typography.chromeScale)
        let indicatorGap: CGFloat = 12
        let textX = padX + indicatorSize + indicatorGap
        let textW = max(40, bounds.width - textX - padX)

        let titleFont = typography.bodyFont(ofSize: typography.approvalOptionFontSize, weight: .medium)
        let singleTitleH = ceil(titleFont.ascender - titleFont.descender + titleFont.leading + 2)
        let titleH = AgentQuestionLabelMetrics.measureHeight(
            text: titleText,
            font: titleFont,
            width: textW,
            maximumNumberOfLines: 0
        )

        let indicatorY = padY + floor((singleTitleH - indicatorSize) / 2)
        indicatorView.frame = NSRect(x: padX, y: indicatorY, width: indicatorSize, height: indicatorSize)
        indicatorView.layer?.cornerRadius = isMultiSelect ? ceil(4.5 * typography.chromeScale) : indicatorSize / 2

        let dotSize = max(6, floor(indicatorSize * 0.42))
        indicatorInnerView.frame = NSRect(
            x: floor((indicatorSize - dotSize) / 2),
            y: floor((indicatorSize - dotSize) / 2),
            width: dotSize,
            height: dotSize
        )
        indicatorInnerView.layer?.cornerRadius = dotSize / 2

        let checkInset: CGFloat = 2
        checkIconView.frame = indicatorView.bounds.insetBy(dx: checkInset, dy: checkInset)

        titleLabel.frame = NSRect(x: textX, y: padY, width: textW, height: titleH)

        if let desc = descriptionText {
            let descFont = typography.bodyFont(ofSize: typography.approvalSubtitleFontSize, weight: .regular)
            let descH = AgentQuestionLabelMetrics.measureHeight(
                text: desc,
                font: descFont,
                width: textW,
                maximumNumberOfLines: 0
            )
            descriptionLabel.frame = NSRect(x: textX, y: padY + titleH + 3, width: textW, height: descH)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        updateAppearance()
        if inside {
            onClick?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func updateAppearance() {
        titleLabel.font = typography.bodyFont(ofSize: typography.approvalOptionFontSize, weight: .medium)
        titleLabel.textColor = SanttyColors.textPrimary
        descriptionLabel.font = typography.bodyFont(ofSize: typography.approvalSubtitleFontSize, weight: .regular)
        descriptionLabel.textColor = SanttyColors.textSecondary

        indicatorInnerView.isHidden = isMultiSelect || !isSelectedOption
        checkIconView.isHidden = !isMultiSelect || !isSelectedOption

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = AppAppearanceSettings.accentColor
            if isPressed {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
            } else if isSelectedOption || isKeyboardFocused {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            } else if isHovered {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }

            if isSelectedOption {
                indicatorView.layer?.backgroundColor = accent.cgColor
                indicatorView.layer?.borderWidth = 0
                indicatorView.layer?.borderColor = nil
                indicatorInnerView.layer?.backgroundColor = NSColor.white.cgColor
            } else {
                indicatorView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
                indicatorView.layer?.borderWidth = 1
                indicatorView.layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.28 : 0.16).cgColor
            }
        }
    }

    static func requiredHeight(
        title: String,
        description: String?,
        width: CGFloat,
        typography: AgentPaneTypography
    ) -> CGFloat {
        let padX: CGFloat = 10
        let padY: CGFloat = 8
        let indicatorSize = ceil(16 * typography.chromeScale)
        let textW = max(40, width - padX * 2 - indicatorSize - 12)

        let titleFont = typography.bodyFont(ofSize: typography.approvalOptionFontSize, weight: .medium)
        let titleH = AgentQuestionLabelMetrics.measureHeight(
            text: title,
            font: titleFont,
            width: textW,
            maximumNumberOfLines: 0
        )

        var totalH = padY + titleH + padY
        if let desc = description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            let descFont = typography.bodyFont(ofSize: typography.approvalSubtitleFontSize, weight: .regular)
            let descH = AgentQuestionLabelMetrics.measureHeight(
                text: desc,
                font: descFont,
                width: textW,
                maximumNumberOfLines: 0
            )
            totalH += 3 + descH
        }
        return max(ceil(34 * typography.chromeScale), totalH)
    }
}

// MARK: - Stepper Progress Indicator (Active Pill + Dots + 1/N Counter)

@MainActor
private final class AgentQuestionProgressView: NSView {
    private var dotViews: [NSView] = []
    private let counterLabel = NSTextField(labelWithString: "")
    private var currentIndex: Int = 0
    private var totalCount: Int = 0
    private var answeredIndices: Set<Int> = []
    private var typography: AgentPaneTypography = .default

    var onSelectIndex: ((Int) -> Void)?
    var counterText: String { counterLabel.stringValue }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        counterLabel.textColor = SanttyColors.textTertiary
        counterLabel.lineBreakMode = .byClipping
        counterLabel.maximumNumberOfLines = 1
        addSubview(counterLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(
        currentIndex: Int,
        totalCount: Int,
        answeredIndices: Set<Int>,
        typography: AgentPaneTypography
    ) {
        self.currentIndex = currentIndex
        self.totalCount = totalCount
        self.answeredIndices = answeredIndices
        self.typography = typography

        while dotViews.count > totalCount {
            dotViews.removeLast().removeFromSuperview()
        }
        while dotViews.count < totalCount {
            let dot = NSView()
            dot.wantsLayer = true
            addSubview(dot)
            dotViews.append(dot)
        }

        counterLabel.font = typography.monospacedDigitFont(ofSize: typography.approvalBadgeFontSize, weight: .medium)
        counterLabel.stringValue = "\(currentIndex + 1)/\(totalCount)"
        updateAppearance()
        needsLayout = true
    }

    func applyTypography(_ typography: AgentPaneTypography) {
        self.typography = typography
        counterLabel.font = typography.monospacedDigitFont(ofSize: typography.approvalBadgeFontSize, weight: .medium)
        updateAppearance()
        needsLayout = true
    }

    func preferredSize(typography: AgentPaneTypography) -> NSSize {
        guard totalCount > 1 else { return .zero }
        let pillW = ceil(18 * typography.chromeScale)
        let dotD = ceil(5.5 * typography.chromeScale)
        let dotGap: CGFloat = 5
        let dotsW = pillW + CGFloat(max(0, totalCount - 1)) * (dotD + dotGap)
        let font = typography.monospacedDigitFont(ofSize: typography.approvalBadgeFontSize, weight: .medium)
        let labelW = ceil(NSAttributedString(string: "\(totalCount)/\(totalCount)", attributes: [.font: font]).size().width) + 4
        let h = max(24, ceil(typography.approvalBadgeFontSize + 10))
        return NSSize(width: dotsW + 10 + labelW, height: h)
    }

    override func layout() {
        super.layout()
        guard totalCount > 1 else { return }
        let pillW = ceil(18 * typography.chromeScale)
        let dotD = ceil(5.5 * typography.chromeScale)
        let dotGap: CGFloat = 5
        let dotY = floor((bounds.height - dotD) / 2)

        var x: CGFloat = 0
        for (idx, dot) in dotViews.enumerated() {
            let w = (idx == currentIndex) ? pillW : dotD
            dot.frame = NSRect(x: x, y: dotY, width: w, height: dotD)
            dot.layer?.cornerRadius = dotD / 2
            x += w + dotGap
        }

        let labelX = x + 5
        let textH = max(14, ceil(counterLabel.attributedStringValue.size().height + 2))
        counterLabel.frame = NSRect(
            x: labelX,
            y: floor((bounds.height - textH) / 2),
            width: max(20, bounds.width - labelX),
            height: textH
        )
    }

    override func mouseUp(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard bounds.contains(local), totalCount > 1 else { return }
        for (idx, dot) in dotViews.enumerated() {
            let expanded = dot.frame.insetBy(dx: -3, dy: -8)
            if expanded.contains(local) {
                onSelectIndex?(idx)
                return
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func updateAppearance() {
        counterLabel.textColor = SanttyColors.textTertiary
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for (idx, dot) in dotViews.enumerated() {
                if idx == currentIndex {
                    dot.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.72).cgColor
                } else if answeredIndices.contains(idx) {
                    dot.layer?.backgroundColor = AppAppearanceSettings.accentColor.withAlphaComponent(0.65).cgColor
                } else {
                    dot.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.20).cgColor
                }
            }
        }
    }
}

// MARK: - Footer Buttons (`Skip` & `Continue` / `Submit`)

@MainActor
private final class AgentQuestionSkipButton: NSControl {
    private let label = NSTextField(labelWithString: "Skip")
    private var typography: AgentPaneTypography = .default
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false
    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        return bounds.contains(localPoint) ? self : nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.maximumNumberOfLines = 1
        addSubview(label)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func applyTypography(_ typography: AgentPaneTypography) {
        self.typography = typography
        updateAppearance()
        needsLayout = true
    }

    func preferredSize(typography: AgentPaneTypography) -> NSSize {
        let font = typography.bodyFont(ofSize: typography.approvalButtonFontSize, weight: .medium)
        let textW = ceil(NSAttributedString(string: "Skip", attributes: [.font: font]).size().width)
        let h = max(30, ceil(30 * typography.chromeScale))
        return NSSize(width: max(50, textW + 20), height: h)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let textH = max(16, ceil(label.attributedStringValue.size().height))
        label.frame = NSRect(x: 0, y: floor((bounds.height - textH) / 2), width: bounds.width, height: textH)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        updateAppearance()
        if inside {
            onPress?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    var effectiveLabelAlignment: NSTextAlignment {
        let attr = label.attributedStringValue
        guard attr.length > 0,
              let style = attr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        else {
            return .natural
        }
        return style.alignment
    }

    func updateAppearance() {
        let font = typography.bodyFont(ofSize: typography.approvalButtonFontSize, weight: .medium)
        let color = isHovered ? SanttyColors.textPrimary : SanttyColors.textSecondary
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center
        label.attributedStringValue = NSAttributedString(string: "Skip", attributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraphStyle,
        ])
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isPressed {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
            } else if isHovered {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }
}

@MainActor
private final class AgentQuestionPrimaryButton: NSControl {
    private let titleLabel = NSTextField(labelWithString: "Continue")
    private var typography: AgentPaneTypography = .default
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false

    var titleText: String = "Continue" {
        didSet {
            guard oldValue != titleText else { return }
            updateAppearance()
            needsLayout = true
        }
    }

    var onPress: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override var isEnabled: Bool {
        didSet { updateAppearance() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        return bounds.contains(localPoint) ? self : nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byClipping
        titleLabel.maximumNumberOfLines = 1
        addSubview(titleLabel)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func applyTypography(_ typography: AgentPaneTypography) {
        self.typography = typography
        updateAppearance()
        needsLayout = true
    }

    func preferredSize(typography: AgentPaneTypography) -> NSSize {
        let font = typography.bodyFont(ofSize: typography.approvalButtonFontSize, weight: .semibold)
        let textW = ceil(NSAttributedString(string: titleText, attributes: [.font: font]).size().width) + 4
        let h = max(32, ceil(32 * typography.chromeScale))
        let w = max(92, textW + 32)
        return NSSize(width: w, height: h)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let textH = max(16, ceil(titleLabel.attributedStringValue.size().height))
        titleLabel.frame = NSRect(x: 0, y: floor((bounds.height - textH) / 2), width: bounds.width, height: textH)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        updateAppearance()
        if inside {
            onPress?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    var effectiveLabelAlignment: NSTextAlignment {
        let attr = titleLabel.attributedStringValue
        guard attr.length > 0,
              let style = attr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        else {
            return .natural
        }
        return style.alignment
    }

    func updateAppearance() {
        let font = typography.bodyFont(ofSize: typography.approvalButtonFontSize, weight: .semibold)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center
        titleLabel.attributedStringValue = NSAttributedString(string: titleText, attributes: [
            .font: font,
            .foregroundColor: NSColor.white.withAlphaComponent(isEnabled ? 1.0 : 0.60),
            .paragraphStyle: paragraphStyle,
        ])
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let base = AppAppearanceSettings.accentColor
            let srgbBase = base.usingColorSpace(.sRGB) ?? base
            let fill: NSColor
            if !isEnabled {
                fill = srgbBase.withAlphaComponent(0.35)
            } else if isPressed {
                fill = srgbBase.blended(withFraction: 0.14, of: .black) ?? srgbBase
            } else if isHovered {
                fill = srgbBase.blended(withFraction: 0.12, of: .white) ?? srgbBase
            } else {
                fill = srgbBase
            }
            layer?.backgroundColor = fill.cgColor
        }
    }
}
