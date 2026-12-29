import SanttyAgentClient
import SwiftUI
import UIKit

/// Renders the bundled vector brand icon for a Native Agent provider (from `Assets.xcassets`),
/// falling back cleanly to a semantic SF Symbol for unknown/custom providers.
struct MobileAgentProviderIconView: View {
    let providerID: NativeAgentProviderID
    var size: CGFloat = 20

    var body: some View {
        if let assetName = Self.brandAssetName(for: providerID),
           UIImage(named: assetName) != nil {
            Image(assetName)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            Image(systemName: Self.fallbackSymbol(for: providerID))
                .font(.system(size: size * 0.78, weight: .semibold))
                .frame(width: size, height: size)
        }
    }

    static func brandAssetName(for providerID: NativeAgentProviderID) -> String? {
        switch providerID {
        case .codex: "BrandCodex"
        case .claudeCode: "BrandClaudeCode"
        case .antigravity: "BrandAntigravity"
        case .pi: "BrandPi"
        case .opencode: "BrandOpenCode"
        case .hermes: "BrandHermes"
        case .copilot: "BrandGitHubCopilot"
        default: nil
        }
    }

    static func fallbackSymbol(for providerID: NativeAgentProviderID) -> String {
        switch providerID {
        case .codex: "cpu"
        case .claudeCode: "sparkles"
        case .antigravity: "atom"
        case .gemini: "sparkle"
        case .pi: "pi"
        case .opencode: "chevron.left.forwardslash.chevron.right"
        case .copilot: "airplane"
        default: "sparkles"
        }
    }
}

/// Bottom-sheet Agent & Model Switcher matching the two-column mobile layout:
/// - Left vertical icon rail (Favorites ★ + Provider brand icons)
/// - Right flat model list with checkmarks, Default badge, star toggle, and "Show more"
/// - Grouped `Options` card (`Reasoning`, `Permission`)
/// - Thumb-reachable bottom `"Find a model"` capsule search field
struct MobileAgentModelPickerSheet: View {
    struct Entry: Equatable, Identifiable {
        let provider: NativeAgentProviderDescriptor
        let model: NativeAgentModelInfo

        var id: String { "\(provider.id.rawValue)::\(model.id)" }
    }

    private enum RailSelection: Equatable {
        case favorites
        case provider(NativeAgentProviderID)
    }

    private struct ModelKey: Hashable {
        let providerID: NativeAgentProviderID
        let modelID: String
    }

    private static let collapsedModelLimit = 5

    let hostName: String
    let providers: [NativeAgentProviderDescriptor]
    let activeProviderID: NativeAgentProviderID
    let activeModelID: String?
    let activeReasoningEffort: String?
    let permissionMode: NativeAgentPermissionMode
    let availablePermissionModes: [NativeAgentPermissionMode]
    let modelsByProvider: [NativeAgentProviderID: [NativeAgentModelInfo]]
    let favoriteKeys: Set<String>
    let probingProviders: Set<NativeAgentProviderID>
    let probeErrorsByProvider: [NativeAgentProviderID: String]
    let rememberedSelectionByProvider: [NativeAgentProviderID: (modelID: String, reasoningEffort: String?)]
    let unavailableReasonByProvider: [NativeAgentProviderID: String]
    let isBusy: Bool
    let isConnecting: Bool
    let onRequestProbeProvider: (NativeAgentProviderID) -> Void
    let onToggleFavorite: (NativeAgentProviderID, String, Bool) -> Void
    let onCommit: (NativeAgentProviderID, String?, String?) -> Void
    let onSetPermissionMode: (NativeAgentPermissionMode) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var railSelection: RailSelection
    @State private var searchQuery = ""
    @State private var showAllModels = false
    @State private var selectedPermissionMode: NativeAgentPermissionMode
    @State private var reasoningByKey: [ModelKey: String]
    @State private var requestedProbeProviders: Set<NativeAgentProviderID> = []

    init(
        hostName: String,
        providers: [NativeAgentProviderDescriptor],
        activeProviderID: NativeAgentProviderID,
        activeModelID: String?,
        activeReasoningEffort: String?,
        permissionMode: NativeAgentPermissionMode = .ask,
        availablePermissionModes: [NativeAgentPermissionMode] = [],
        modelsByProvider: [NativeAgentProviderID: [NativeAgentModelInfo]],
        favoriteKeys: Set<String> = [],
        probingProviders: Set<NativeAgentProviderID> = [],
        probeErrorsByProvider: [NativeAgentProviderID: String] = [:],
        rememberedSelectionByProvider: [NativeAgentProviderID: (modelID: String, reasoningEffort: String?)] = [:],
        unavailableReasonByProvider: [NativeAgentProviderID: String] = [:],
        isBusy: Bool = false,
        isConnecting: Bool = false,
        onRequestProbeProvider: @escaping (NativeAgentProviderID) -> Void = { _ in },
        onToggleFavorite: @escaping (NativeAgentProviderID, String, Bool) -> Void = { _, _, _ in },
        onCommit: @escaping (NativeAgentProviderID, String?, String?) -> Void,
        onSetPermissionMode: @escaping (NativeAgentPermissionMode) -> Void = { _ in }
    ) {
        self.hostName = hostName
        self.providers = providers
        self.activeProviderID = activeProviderID
        self.activeModelID = activeModelID
        self.activeReasoningEffort = activeReasoningEffort
        self.permissionMode = permissionMode
        self.availablePermissionModes = availablePermissionModes
        self.modelsByProvider = modelsByProvider
        self.favoriteKeys = favoriteKeys
        self.probingProviders = probingProviders
        self.probeErrorsByProvider = probeErrorsByProvider
        self.rememberedSelectionByProvider = rememberedSelectionByProvider
        self.unavailableReasonByProvider = unavailableReasonByProvider
        self.isBusy = isBusy
        self.isConnecting = isConnecting
        self.onRequestProbeProvider = onRequestProbeProvider
        self.onToggleFavorite = onToggleFavorite
        self.onCommit = onCommit
        self.onSetPermissionMode = onSetPermissionMode

        self._railSelection = State(initialValue: .provider(activeProviderID))
        self._selectedPermissionMode = State(initialValue: permissionMode)

        var seededReasoning: [ModelKey: String] = [:]
        for (pid, models) in modelsByProvider {
            let remembered = pid == .hermes ? nil : rememberedSelectionByProvider[pid]
            for model in models {
                let key = ModelKey(providerID: pid, modelID: model.id)
                if pid == activeProviderID,
                   model.id == activeModelID,
                   let activeReasoningEffort, !activeReasoningEffort.isEmpty,
                   let matched = model.reasoningOptions.first(where: {
                       $0.id.lowercased() == activeReasoningEffort.lowercased()
                   }) {
                    seededReasoning[key] = matched.id
                } else if remembered?.modelID == model.id,
                          let remEffort = remembered?.reasoningEffort, !remEffort.isEmpty,
                          let matched = model.reasoningOptions.first(where: {
                              $0.id.lowercased() == remEffort.lowercased()
                          }) {
                    seededReasoning[key] = matched.id
                } else if let def = model.defaultReasoningID {
                    seededReasoning[key] = def
                } else if let first = model.reasoningOptions.first?.id {
                    seededReasoning[key] = first
                }
            }
        }
        self._reasoningByKey = State(initialValue: seededReasoning)
    }

    private var isSearching: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var selectedProviderID: NativeAgentProviderID? {
        if case let .provider(id) = railSelection { return id }
        return nil
    }

    private var allVisibleEntries: [Entry] {
        if isSearching {
            return Self.filteredEntries(
                providers: providers,
                selectedProviderID: selectedProviderID ?? activeProviderID,
                activeProviderID: activeProviderID,
                modelsByProvider: modelsByProvider,
                unavailableReasonByProvider: unavailableReasonByProvider,
                isBusy: isBusy,
                query: searchQuery
            )
        }
        switch railSelection {
        case .favorites:
            var result: [Entry] = []
            for provider in providers {
                if isBusy && provider.id != activeProviderID { continue }
                if unavailableReasonByProvider[provider.id] != nil { continue }
                for model in modelsByProvider[provider.id] ?? [] {
                    let entry = Entry(provider: provider, model: model)
                    if favoriteKeys.contains(entry.id) {
                        result.append(entry)
                    }
                }
            }
            return result
        case let .provider(pid):
            return Self.filteredEntries(
                providers: providers,
                selectedProviderID: pid,
                activeProviderID: activeProviderID,
                modelsByProvider: modelsByProvider,
                unavailableReasonByProvider: unavailableReasonByProvider,
                isBusy: isBusy,
                query: ""
            )
        }
    }

    private var displayedEntries: [Entry] {
        let all = allVisibleEntries
        guard !isSearching, !showAllModels, all.count > Self.collapsedModelLimit else {
            return all
        }
        var prefix = Array(all.prefix(Self.collapsedModelLimit))
        if let activeEntry = all.first(where: { $0.provider.id == activeProviderID && $0.model.id == activeModelID }),
           !prefix.contains(where: { $0.id == activeEntry.id }) {
            prefix[prefix.count - 1] = activeEntry
        }
        return prefix
    }

    private var hasMoreModels: Bool {
        !isSearching && !showAllModels && allVisibleEntries.count > Self.collapsedModelLimit
    }

    /// Model whose `Reasoning` option is shown in the `Options` card.
    private var optionsTargetEntry: Entry? {
        let all = allVisibleEntries
        if let active = all.first(where: { $0.provider.id == activeProviderID && $0.model.id == activeModelID }) {
            return active
        }
        if let pid = selectedProviderID,
           let rememberedID = rememberedSelectionByProvider[pid]?.modelID,
           let remembered = all.first(where: { $0.provider.id == pid && $0.model.id == rememberedID }) {
            return remembered
        }
        if let firstWithReasoning = all.first(where: { !$0.model.reasoningOptions.isEmpty }) {
            return firstWithReasoning
        }
        return all.first
    }

    private var showsReasoningOption: Bool {
        guard let target = optionsTargetEntry else { return false }
        return !target.model.reasoningOptions.isEmpty
    }

    private var showsPermissionOption: Bool {
        (selectedProviderID == activeProviderID || selectedProviderID == nil) && !availablePermissionModes.isEmpty
    }

    private var showsOptionsSection: Bool {
        showsReasoningOption || showsPermissionOption
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                leftProviderRail
                Divider()
                rightContentPane
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            bottomSearchBar
        }
        .padding(.top, 16)
        .background(Color(.systemBackground))
        .presentationDetents([.fraction(0.68), .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(28)
    }

    // MARK: - Left Vertical Provider Rail

    private var leftProviderRail: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 10) {
                Button {
                    railSelection = .favorites
                    showAllModels = false
                } label: {
                    let selected = !isSearching && railSelection == .favorites
                    Image(systemName: "star.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .frame(width: 42, height: 42)
                        .background(
                            selected ? Color(.secondarySystemGroupedBackground) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Favorite models")

                ForEach(providers, id: \.id) { provider in
                    let isSelected = !isSearching && railSelection == .provider(provider.id)
                    let busyDisabled = isBusy && provider.id != activeProviderID
                    let unavailable = unavailableReasonByProvider[provider.id] != nil
                    let isDimmed = busyDisabled || unavailable

                    Button {
                        railSelection = .provider(provider.id)
                        showAllModels = false
                        maybeRequestProbe(for: provider.id)
                    } label: {
                        MobileAgentProviderIconView(providerID: provider.id, size: 22)
                            .foregroundStyle(.primary)
                            .opacity(isDimmed ? 0.35 : 1.0)
                            .frame(width: 42, height: 42)
                            .background(
                                isSelected ? Color(.secondarySystemGroupedBackground) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(busyDisabled)
                    .accessibilityLabel(provider.displayName)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .frame(width: 58)
    }

    // MARK: - Right Model List + Options

    private var rightContentPane: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 2) {
                if !displayedEntries.isEmpty {
                    ForEach(displayedEntries) { entry in
                        modelRow(entry)
                    }

                    if hasMoreModels {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showAllModels = true
                            }
                        } label: {
                            Text("Show more")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    emptyStateView
                }

                if showsOptionsSection {
                    optionsSection
                        .padding(.top, 18)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func modelRow(_ entry: Entry) -> some View {
        let isActive = entry.provider.id == activeProviderID && entry.model.id == activeModelID
        let isDefaultModel = entry.provider.id == selectedProviderID
            && modelsByProvider[entry.provider.id]?.first?.id == entry.model.id
            && !isActive
        let isStarred = favoriteKeys.contains(entry.id)

        return HStack(spacing: 8) {
            Button {
                commit(entry)
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(entry.model.displayName)
                                .font(.body.weight(isActive ? .semibold : .regular))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if isDefaultModel {
                                Text("Default")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                        }
                        if isSearching || railSelection == .favorites {
                            Text(entry.provider.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 6)

                    if isActive {
                        Image(systemName: "checkmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                onToggleFavorite(entry.provider.id, entry.model.id, !isStarred)
            } label: {
                Image(systemName: isStarred ? "star.fill" : "star")
                    .font(.subheadline)
                    .foregroundStyle(isStarred ? .yellow : .secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isStarred ? "Remove from favorites" : "Add to favorites")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 10)
        .background(
            isActive ? Color(.secondarySystemGroupedBackground) : Color.clear,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if isSearching {
            VStack(alignment: .leading, spacing: 6) {
                Text("No matching models")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Text("Try another model or agent name.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
        } else if railSelection == .favorites {
            VStack(alignment: .leading, spacing: 6) {
                Text("No favorite models")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Text("Tap ☆ next to any model to pin it here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
        } else if let pid = selectedProviderID, let reason = unavailableReasonByProvider[pid] {
            VStack(alignment: .leading, spacing: 8) {
                Label("Unavailable on \(hostName)", systemImage: "exclamationmark.triangle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
        } else if let pid = selectedProviderID,
                  probingProviders.contains(pid) || (pid == activeProviderID && isConnecting) {
            HStack(spacing: 10) {
                ProgressView()
                Text("Loading models from \(hostName)…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
        } else if let pid = selectedProviderID, let probeError = probeErrorsByProvider[pid] {
            let name = providers.first(where: { $0.id == pid })?.displayName ?? pid.rawValue.capitalized
            VStack(alignment: .leading, spacing: 10) {
                Text(probeError)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button("Retry") {
                        onRequestProbeProvider(pid)
                    }
                    .buttonStyle(.bordered)
                    if pid != activeProviderID {
                        Button("Switch to \(name)") {
                            let remembered = pid == .hermes ? nil : rememberedSelectionByProvider[pid]
                            onCommit(pid, remembered?.modelID, remembered?.reasoningEffort)
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isBusy)
                    }
                }
            }
            .padding(14)
        } else if let pid = selectedProviderID, pid != activeProviderID {
            let name = providers.first(where: { $0.id == pid })?.displayName ?? pid.rawValue.capitalized
            VStack(alignment: .leading, spacing: 12) {
                Text("Load available models for \(name) from \(hostName).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button("Load Models") {
                        onRequestProbeProvider(pid)
                    }
                    .buttonStyle(.bordered)
                    Button("Switch to \(name)") {
                        let remembered = rememberedSelectionByProvider[pid]
                        onCommit(pid, remembered?.modelID, remembered?.reasoningEffort)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isBusy)
                }
            }
            .padding(14)
        } else {
            Text("No models reported yet.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(14)
        }
    }

    // MARK: - Options Card

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Options")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                if let target = optionsTargetEntry, !target.model.reasoningOptions.isEmpty {
                    let key = ModelKey(providerID: target.provider.id, modelID: target.model.id)
                    let currentEffort = reasoningByKey[key]
                        ?? target.model.defaultReasoningID
                        ?? target.model.reasoningOptions.first?.id
                        ?? ""

                    HStack {
                        Text("Reasoning")
                            .font(.body)
                            .foregroundStyle(.primary)
                        Spacer()
                        Menu {
                            ForEach(target.model.reasoningOptions) { opt in
                                Button {
                                    reasoningByKey[key] = opt.id
                                    if target.provider.id == activeProviderID,
                                       target.model.id == activeModelID {
                                        onCommit(target.provider.id, target.model.id, opt.id)
                                    }
                                } label: {
                                    HStack {
                                        Text(NativeAgentReasoningOption.displayLabel(for: opt.id))
                                        if opt.id.lowercased() == currentEffort.lowercased() {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(NativeAgentReasoningOption.displayLabel(for: currentEffort))
                                    .font(.body)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(.secondary)
                        }
                        .tint(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }

                if showsReasoningOption && showsPermissionOption {
                    Divider()
                        .padding(.leading, 14)
                }

                if showsPermissionOption {
                    HStack {
                        Text("Permission")
                            .font(.body)
                            .foregroundStyle(.primary)
                        Spacer()
                        Menu {
                            ForEach(availablePermissionModes, id: \.self) { mode in
                                Button {
                                    selectedPermissionMode = mode
                                    onSetPermissionMode(mode)
                                } label: {
                                    HStack {
                                        Text(mode.displayName)
                                        if mode == selectedPermissionMode {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(selectedPermissionMode.displayName)
                                    .font(.body)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(.secondary)
                        }
                        .tint(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
            }
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
    }

    // MARK: - Bottom Search Bar

    private var bottomSearchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.body)
                .foregroundStyle(.secondary)
            TextField("Find a model", text: $searchQuery)
                .font(.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(Color(.separator).opacity(0.45), lineWidth: 0.75)
        )
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    // MARK: - Actions & Filtering

    private func maybeRequestProbe(for providerID: NativeAgentProviderID) {
        guard unavailableReasonByProvider[providerID] == nil else { return }
        guard (modelsByProvider[providerID] ?? []).isEmpty else { return }
        guard !probingProviders.contains(providerID), !requestedProbeProviders.contains(providerID) else { return }
        requestedProbeProviders.insert(providerID)
        onRequestProbeProvider(providerID)
    }

    private func commit(_ entry: Entry) {
        let key = ModelKey(providerID: entry.provider.id, modelID: entry.model.id)
        let effort: String? = entry.model.reasoningOptions.isEmpty
            ? nil
            : (reasoningByKey[key] ?? entry.model.defaultReasoningID ?? entry.model.reasoningOptions.first?.id)
        onCommit(entry.provider.id, entry.model.id, effort)
        dismiss()
    }

    static func filteredEntries(
        providers: [NativeAgentProviderDescriptor],
        selectedProviderID: NativeAgentProviderID,
        activeProviderID: NativeAgentProviderID,
        modelsByProvider: [NativeAgentProviderID: [NativeAgentModelInfo]],
        unavailableReasonByProvider: [NativeAgentProviderID: String],
        isBusy: Bool,
        query: String
    ) -> [Entry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)

        if tokens.isEmpty {
            guard unavailableReasonByProvider[selectedProviderID] == nil,
                  let provider = providers.first(where: { $0.id == selectedProviderID }) else { return [] }
            return (modelsByProvider[selectedProviderID] ?? []).map { Entry(provider: provider, model: $0) }
        }

        var result: [Entry] = []
        for provider in providers {
            if isBusy && provider.id != activeProviderID { continue }
            if unavailableReasonByProvider[provider.id] != nil { continue }
            for model in modelsByProvider[provider.id] ?? [] {
                let haystack = "\(provider.displayName) \(provider.id.rawValue) \(model.displayName) \(model.id) \(model.detail ?? "")".lowercased()
                if tokens.allSatisfy({ haystack.contains($0) }) {
                    result.append(Entry(provider: provider, model: model))
                }
            }
        }
        return result
    }
}

/// Compact circular context-window ring matching macOS `AgentContextRingView`.
struct MobileAgentContextRingView: View {
    let usage: AgentContextUsage

    private var fraction: Double {
        usage.fraction ?? 0
    }

    private var ringColor: Color {
        if fraction >= 0.85 { return .red }
        if fraction >= 0.65 { return .orange }
        return .secondary
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color(.tertiarySystemFill), lineWidth: 2)
            Circle()
                .trim(from: 0, to: min(1, max(0, fraction)))
                .stroke(ringColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 16, height: 16)
    }
}

/// Context-window details sheet matching macOS `AgentContextUsagePopoverView`.
struct MobileAgentContextUsageSheet: View {
    let usage: AgentContextUsage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let percent = usage.percent {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Context Window")
                                    .font(.headline)
                                Spacer()
                                Text("\(percent)%")
                                    .font(.headline.monospacedDigit())
                                    .foregroundStyle(percent >= 85 ? .red : (percent >= 65 ? .orange : .primary))
                            }
                            ProgressView(value: usage.fraction ?? 0)
                                .tint(percent >= 85 ? .red : (percent >= 65 ? .orange : .accentColor))
                        }
                        .padding(.vertical, 4)
                    }
                    LabeledContent("Used Tokens", value: formattedCount(usage.usedTokens))
                    if usage.contextWindow > 0 {
                        LabeledContent("Context Limit", value: formattedCount(usage.contextWindow))
                    }
                    if let cost = usage.costUSD, cost > 0 {
                        LabeledContent("Session Cost", value: cost < 0.01 ? String(format: "$%.4f", cost) : String(format: "$%.2f", cost))
                    }
                }
            }
            .navigationTitle("Context Usage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .presentationDetents([.height(280)])
            .presentationDragIndicator(.visible)
        }
    }

    private func formattedCount(_ value: Int) -> String {
        let fmt = NumberFormatter()
        fmt.numberStyle = .decimal
        return fmt.string(from: NSNumber(value: max(0, value))) ?? "\(value)"
    }
}
