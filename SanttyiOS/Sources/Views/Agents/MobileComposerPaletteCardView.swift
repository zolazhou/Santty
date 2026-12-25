import SanttyAgentClient
import SwiftUI
import UIKit

/// Floating frosted-glass Composer Command Palette card anchored `8pt` above
/// `floatingComposerCard` in `MobileAgentPaneView`, mirroring macOS's embedded
/// `CommandPaletteView` (multi-level subpage stack, async search, scope filters,
/// empty-backspace dismissal, and hardware keyboard navigation).
struct MobileComposerPaletteCardView: View {
    private struct StackedPageEntry {
        let page: MobileComposerPalettePage
        var savedQuery: String = ""
        var savedScopeIndex: Int = 0
    }

    let rootPage: MobileComposerPalettePage
    let initialQuery: String
    let isRegularLayout: Bool
    let onSelectItem: (MobileComposerPaletteItem) -> Void
    let onEmptyRootBackspace: () -> Void
    let onDismiss: (_ restoreFocus: Bool) -> Void

    @State private var pageStack: [StackedPageEntry]
    @State private var query: String
    @State private var scopeIndex: Int
    @State private var items: [MobileComposerPaletteItem] = []
    @State private var selectedIndex: Int = 0
    @State private var isLoading: Bool = false
    @State private var loadGeneration: UInt64 = 0
    @State private var loadTask: Task<Void, Never>?
    @State private var focusNonce: Int = 0

    init(
        rootPage: MobileComposerPalettePage,
        initialQuery: String = "",
        isRegularLayout: Bool,
        onSelectItem: @escaping (MobileComposerPaletteItem) -> Void,
        onEmptyRootBackspace: @escaping () -> Void,
        onDismiss: @escaping (_ restoreFocus: Bool) -> Void
    ) {
        self.rootPage = rootPage
        self.initialQuery = initialQuery
        self.isRegularLayout = isRegularLayout
        self.onSelectItem = onSelectItem
        self.onEmptyRootBackspace = onEmptyRootBackspace
        self.onDismiss = onDismiss
        self._pageStack = State(initialValue: [StackedPageEntry(page: rootPage)])
        self._query = State(initialValue: initialQuery)
        self._scopeIndex = State(initialValue: rootPage.initialScopeIndex)
    }

    private var currentPage: MobileComposerPalettePage {
        pageStack.last?.page ?? rootPage
    }

    private var maxListHeight: CGFloat {
        isRegularLayout ? 300 : 210
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 8)

            if !currentPage.scopeLabels.isEmpty {
                Picker("Scope", selection: $scopeIndex) {
                    ForEach(Array(currentPage.scopeLabels.enumerated()), id: \.offset) { idx, label in
                        Text(label).tag(idx)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            Divider()
                .overlay(Color.white.opacity(0.08))

            contentArea
        }
        .background {
            let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
            ZStack {
                shape.fill(.regularMaterial)
                shape.fill(Color(.secondarySystemGroupedBackground).opacity(0.68))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.38), radius: 16, y: 4)
        .onAppear {
            triggerLoad(debounced: false)
            focusNonce &+= 1
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
        }
        .onChange(of: query) { _, _ in
            triggerLoad(debounced: currentPage.isAsync)
        }
        .onChange(of: scopeIndex) { _, _ in
            triggerLoad(debounced: false)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            if pageStack.count > 1 {
                Button {
                    popPage()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)

                MobilePaletteSearchField(
                    text: $query,
                    placeholder: currentPage.placeholder,
                    focusNonce: focusNonce,
                    onSubmit: {
                        activateSelected()
                    },
                    onEmptyBackspace: {
                        if pageStack.count > 1 {
                            popPage()
                        } else {
                            onEmptyRootBackspace()
                        }
                    },
                    onMoveSelection: { delta in
                        moveSelection(by: delta)
                    },
                    onEscape: {
                        if pageStack.count > 1 {
                            popPage()
                        } else {
                            onDismiss(true)
                        }
                    }
                )
                .frame(height: 28)

                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                } else if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Color.primary.opacity(0.08), in: Capsule())

            Button {
                onDismiss(true)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 30, height: 30)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Composer Palette")
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        if items.isEmpty {
            VStack(spacing: 6) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(currentPage.emptyMessage(query, scopeIndex))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.vertical, 22)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            MobileComposerPaletteRowView(
                                item: item,
                                isHighlighted: index == selectedIndex,
                                onActivate: {
                                    activate(item)
                                },
                                onRunContextAction: { action in
                                    Task {
                                        let shouldReload = await action.perform()
                                        if shouldReload {
                                            triggerLoad(debounced: false)
                                        }
                                    }
                                }
                            )
                            .id(item.id)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                }
                .scrollDismissesKeyboard(.never)
                .frame(maxHeight: maxListHeight)
                .onChange(of: selectedIndex) { _, newIndex in
                    guard items.indices.contains(newIndex) else { return }
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(items[newIndex].id, anchor: .center)
                    }
                }
            }
        }
    }

    private func triggerLoad(debounced: Bool) {
        loadTask?.cancel()
        loadGeneration &+= 1
        let generation = loadGeneration
        let page = currentPage
        let currentQuery = query
        let currentScope = scopeIndex

        if page.isAsync {
            isLoading = true
        }

        loadTask = Task { @MainActor in
            if debounced {
                try? await Task.sleep(for: .milliseconds(120))
            }
            guard !Task.isCancelled, generation == loadGeneration else { return }
            let loaded = await page.loadItems(currentQuery, currentScope)
            guard !Task.isCancelled, generation == loadGeneration else { return }
            items = loaded
            selectedIndex = 0
            isLoading = false
        }
    }

    private func moveSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + items.count) % items.count
    }

    private func activateSelected() {
        guard items.indices.contains(selectedIndex) else { return }
        activate(items[selectedIndex])
    }

    private func activate(_ item: MobileComposerPaletteItem) {
        switch item.kind {
        case let .subpage(builder):
            if !pageStack.isEmpty {
                pageStack[pageStack.count - 1].savedQuery = query
                pageStack[pageStack.count - 1].savedScopeIndex = scopeIndex
            }
            let nextPage = builder()
            withAnimation(.easeInOut(duration: 0.15)) {
                pageStack.append(StackedPageEntry(page: nextPage))
                query = ""
                scopeIndex = nextPage.initialScopeIndex
            }
            triggerLoad(debounced: false)
            focusNonce &+= 1
        case .action, .insertText:
            onSelectItem(item)
        }
    }

    private func popPage() {
        guard pageStack.count > 1 else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            pageStack.removeLast()
            if let restored = pageStack.last {
                query = restored.savedQuery
                scopeIndex = restored.savedScopeIndex
            }
        }
        triggerLoad(debounced: false)
        focusNonce &+= 1
    }
}

private struct MobileComposerPaletteRowView: View {
    let item: MobileComposerPaletteItem
    let isHighlighted: Bool
    let onActivate: () -> Void
    let onRunContextAction: (MobileComposerPaletteItem.ContextAction) -> Void

    private var isSkill: Bool {
        item.badge == .skill
    }

    var body: some View {
        let button = Button(action: onActivate) {
            HStack(spacing: 10) {
                leadingIcon
                    .frame(width: 18, height: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(item.isDestructive ? .red : .primary)
                        .lineLimit(1)

                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                if let badge = item.badge {
                    badgeView(badge)
                }

                if let trailing = item.trailingText, !trailing.isEmpty {
                    Text(trailing)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if item.isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tint)
                }

                if item.opensSubpage {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isHighlighted ? Color.white.opacity(0.10) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if item.contextActions.isEmpty {
            button
        } else {
            button.contextMenu {
                ForEach(item.contextActions) { action in
                    Button(role: action.isDestructive ? .destructive : nil) {
                        onRunContextAction(action)
                    } label: {
                        Label(action.title, systemImage: action.systemImage)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if let providerID = item.providerIconID {
            MobileAgentProviderIconView(providerID: providerID, size: 15)
                .foregroundStyle(.secondary)
        } else if let symbol = item.symbolName {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(
                    item.isDestructive
                        ? AnyShapeStyle(.red)
                        : (isSkill
                            ? AnyShapeStyle(Color(red: 0.84, green: 0.72, blue: 1.0))
                            : AnyShapeStyle(.secondary))
                )
        } else {
            EmptyView()
        }
    }

    private func badgeView(_ badge: MobileComposerPaletteBadge) -> some View {
        let isPurple = badge == .skill
        return Text(badge.text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(isPurple ? Color(red: 0.86, green: 0.75, blue: 1.0) : .secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                isPurple
                    ? Color(red: 0.54, green: 0.36, blue: 0.96).opacity(0.22)
                    : Color.primary.opacity(0.08),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isPurple
                            ? Color(red: 0.76, green: 0.60, blue: 1.0).opacity(0.38)
                            : Color.clear,
                        lineWidth: 0.75
                    )
            )
    }
}

/// `UITextField` subclass that detects Backspace when empty and supports hardware keyboard
/// navigation (`↑`, `↓`, `⌃P`, `⌃N`, `Esc`, `Return`) while keeping keyboard focus smooth.
private final class BackspaceAwarePaletteTextField: UITextField {
    var onEmptyBackspace: (() -> Void)?
    var onMoveSelection: ((Int) -> Void)?
    var onEscape: (() -> Void)?
    var wantsAutoFocus = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, wantsAutoFocus, !isFirstResponder {
            becomeFirstResponder()
        }
    }

    override func deleteBackward() {
        let wasEmpty = (text ?? "").isEmpty
        super.deleteBackward()
        if wasEmpty {
            onEmptyBackspace?()
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        let commands = [
            UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(moveUp)),
            UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(moveDown)),
            UIKeyCommand(input: "p", modifierFlags: [.control], action: #selector(moveUp)),
            UIKeyCommand(input: "n", modifierFlags: [.control], action: #selector(moveDown)),
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(handleEscape)),
        ]
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return commands
    }

    @objc private func moveUp() { onMoveSelection?(-1) }
    @objc private func moveDown() { onMoveSelection?(1) }
    @objc private func handleEscape() { onEscape?() }
}

private struct MobilePaletteSearchField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusNonce: Int
    let onSubmit: () -> Void
    let onEmptyBackspace: () -> Void
    let onMoveSelection: (Int) -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> BackspaceAwarePaletteTextField {
        let field = BackspaceAwarePaletteTextField()
        field.delegate = context.coordinator
        field.font = UIFont.preferredFont(forTextStyle: .subheadline)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = .label
        field.tintColor = .tintColor
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.returnKeyType = .go
        field.clearButtonMode = .never
        field.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: UIColor.secondaryLabel]
        )
        field.text = text
        field.wantsAutoFocus = true
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        wireCallbacks(on: field, coordinator: context.coordinator)
        context.coordinator.lastFocusNonce = focusNonce
        return field
    }

    func updateUIView(_ uiView: BackspaceAwarePaletteTextField, context: Context) {
        context.coordinator.parent = self
        wireCallbacks(on: uiView, coordinator: context.coordinator)

        if uiView.placeholder != placeholder {
            uiView.attributedPlaceholder = NSAttributedString(
                string: placeholder,
                attributes: [.foregroundColor: UIColor.secondaryLabel]
            )
        }
        if uiView.markedTextRange == nil, uiView.text != text {
            uiView.text = text
        }
        if context.coordinator.lastFocusNonce != focusNonce {
            context.coordinator.lastFocusNonce = focusNonce
            if uiView.window != nil, !uiView.isFirstResponder {
                uiView.becomeFirstResponder()
            }
        }
    }

    private func wireCallbacks(on field: BackspaceAwarePaletteTextField, coordinator: Coordinator) {
        field.onEmptyBackspace = { [weak coordinator] in
            coordinator?.parent.onEmptyBackspace()
        }
        field.onMoveSelection = { [weak coordinator] delta in
            coordinator?.parent.onMoveSelection(delta)
        }
        field.onEscape = { [weak coordinator] in
            coordinator?.parent.onEscape()
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: MobilePaletteSearchField
        var lastFocusNonce: Int = -1

        init(parent: MobilePaletteSearchField) {
            self.parent = parent
        }

        @objc func editingChanged(_ sender: UITextField) {
            let next = sender.text ?? ""
            if parent.text != next {
                parent.text = next
            }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onSubmit()
            return false
        }
    }
}
