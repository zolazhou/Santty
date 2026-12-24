import SanttyAgentClient
import SwiftUI

/// Renders a tab's real recursive split-pane layout as an interactive thumbnail.
/// Falls back cleanly to a synthesized layout when older daemons omit `tab.layout`.
struct TabLayoutThumbnailView: View {
    let tab: MobileWorkspaceTab
    let hostController: HostConnectionController
    var selectedPaneID: UUID? = nil
    let onSelectPane: (MobileWorkspacePane) -> Void

    private let spacing: CGFloat = 8
    private let minimumTileWidth: CGFloat = 72
    private let minimumTileHeight: CGFloat = 46

    var body: some View {
        let panesByID = Dictionary(uniqueKeysWithValues: tab.panes.map { ($0.id, $0) })
        if let rootNode = Self.effectiveLayout(for: tab) {
            let preferredHeight = Self.recommendedHeight(for: rootNode)
            let placedIDs = Set(rootNode.paneIDsInOrder)
            let detachedPanes = tab.panes.filter { !placedIDs.contains($0.id) }

            VStack(alignment: .leading, spacing: spacing) {
                GeometryReader { proxy in
                    renderNode(
                        rootNode,
                        in: proxy.size,
                        panesByID: panesByID
                    )
                }
                .frame(height: preferredHeight)

                if !detachedPanes.isEmpty {
                    detachedPanesRow(detachedPanes)
                }
            }
        } else {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
                .overlay {
                    Text("Empty Tab")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(height: 112)
        }
    }

    private func detachedPanesRow(_ panes: [MobileWorkspacePane]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: spacing) {
                ForEach(panes) { pane in
                    let isSelected = selectedPaneID == pane.id
                    Button {
                        onSelectPane(pane)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: MobileSystemPresentation.paneSymbol(for: pane))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(MobileSystemPresentation.paneIconColor(for: pane, isFocused: isSelected))
                            Text(pane.displayTitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("Detached")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background {
                            ZStack {
                                Color(.secondarySystemGroupedBackground)
                                if isSelected {
                                    Color.accentColor.opacity(0.14)
                                }
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(
                                    isSelected ? Color.accentColor : Color(.separator).opacity(0.45),
                                    lineWidth: isSelected ? 2 : 0.75
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    static func effectiveLayout(for tab: MobileWorkspaceTab) -> MobileWorkspaceLayoutNode? {
        if let layout = tab.layout {
            let validIDs = Set(tab.panes.map(\.id))
            if let pruned = prune(layout, validIDs: validIDs) {
                return pruned
            }
        }
        return fallbackLayout(for: tab.panes)
    }

    private static func prune(
        _ node: MobileWorkspaceLayoutNode,
        validIDs: Set<UUID>
    ) -> MobileWorkspaceLayoutNode? {
        switch node {
        case let .panel(id):
            return validIDs.contains(id) ? .panel(id) : nil
        case let .split(axis, children, fractions):
            var kept: [MobileWorkspaceLayoutNode] = []
            var keptFractions: [Double] = []
            for (idx, child) in children.enumerated() {
                guard let next = prune(child, validIDs: validIDs) else { continue }
                kept.append(next)
                let f = idx < fractions.count && fractions[idx].isFinite && fractions[idx] > 0 ? fractions[idx] : 1.0
                keptFractions.append(f)
            }
            guard !kept.isEmpty else { return nil }
            if kept.count == 1 { return kept[0] }
            let sum = keptFractions.reduce(0, +)
            let normalized = sum > 0
                ? keptFractions.map { $0 / sum }
                : Array(repeating: 1.0 / Double(kept.count), count: kept.count)
            return .split(axis: axis, children: kept, fractions: normalized)
        }
    }

    static func fallbackLayout(for panes: [MobileWorkspacePane]) -> MobileWorkspaceLayoutNode? {
        switch panes.count {
        case 0:
            return nil
        case 1:
            return .panel(panes[0].id)
        case 2:
            return .split(
                axis: .horizontal,
                children: [.panel(panes[0].id), .panel(panes[1].id)],
                fractions: [0.5, 0.5]
            )
        case 3:
            return .split(
                axis: .horizontal,
                children: [
                    .panel(panes[0].id),
                    .split(
                        axis: .vertical,
                        children: [.panel(panes[1].id), .panel(panes[2].id)],
                        fractions: [0.5, 0.5]
                    ),
                ],
                fractions: [0.52, 0.48]
            )
        default:
            let mid = (panes.count + 1) / 2
            let leftPanes = Array(panes[..<mid])
            let rightPanes = Array(panes[mid...])
            let leftNode: MobileWorkspaceLayoutNode = leftPanes.count == 1
                ? .panel(leftPanes[0].id)
                : .split(
                    axis: .vertical,
                    children: leftPanes.map { .panel($0.id) },
                    fractions: Array(repeating: 1.0 / Double(leftPanes.count), count: leftPanes.count)
                )
            let rightNode: MobileWorkspaceLayoutNode = rightPanes.count == 1
                ? .panel(rightPanes[0].id)
                : .split(
                    axis: .vertical,
                    children: rightPanes.map { .panel($0.id) },
                    fractions: Array(repeating: 1.0 / Double(rightPanes.count), count: rightPanes.count)
                )
            return .split(axis: .horizontal, children: [leftNode, rightNode], fractions: [0.5, 0.5])
        }
    }

    private static func recommendedHeight(for node: MobileWorkspaceLayoutNode) -> CGFloat {
        let verticalTracks = maxVerticalSlots(in: node)
        switch verticalTracks {
        case 0, 1:
            if case .panel = node { return 148 }
            return 176
        case 2:
            return 204
        case 3:
            return 252
        default:
            return min(300, CGFloat(verticalTracks) * 76)
        }
    }

    private static func maxVerticalSlots(in node: MobileWorkspaceLayoutNode) -> Int {
        switch node {
        case .panel:
            return 1
        case let .split(axis, children, _):
            let counts = children.map(maxVerticalSlots)
            switch axis {
            case .horizontal:
                return counts.max() ?? 1
            case .vertical:
                return counts.reduce(0, +)
            }
        }
    }

    /// Distributes `usable` length according to `fractions`, preserving relative
    /// layout proportions while clamping slivers only when they would drop below
    /// `minimumLength` for readability/tap targets.
    static func resolvedLengths(
        usable: CGFloat,
        fractions: [Double],
        minimumLength: CGFloat
    ) -> [CGFloat] {
        guard !fractions.isEmpty, usable > 0 else { return [] }
        let count = fractions.count
        let floorLen = min(minimumLength, usable / CGFloat(count))
        var locked = Array(repeating: false, count: count)
        var lengths = Array(repeating: CGFloat(0), count: count)

        for _ in 0..<count {
            let lockedSum = lengths.enumerated().reduce(CGFloat(0)) { acc, pair in
                locked[pair.offset] ? acc + pair.element : acc
            }
            let remainingBudget = max(0, usable - lockedSum)
            let freeWeight = fractions.enumerated().reduce(0.0) { acc, pair in
                locked[pair.offset] ? acc : acc + max(0.0001, pair.element)
            }
            var newlyLocked = false
            for idx in 0..<count where !locked[idx] {
                let share = freeWeight > 0
                    ? remainingBudget * CGFloat(max(0.0001, fractions[idx]) / freeWeight)
                    : remainingBudget / CGFloat(count)
                if share < floorLen - 0.5 {
                    lengths[idx] = floorLen
                    locked[idx] = true
                    newlyLocked = true
                } else {
                    lengths[idx] = share
                }
            }
            if !newlyLocked { break }
        }
        return lengths
    }

    private func renderNode(
        _ node: MobileWorkspaceLayoutNode,
        in size: CGSize,
        panesByID: [UUID: MobileWorkspacePane]
    ) -> AnyView {
        switch node {
        case let .panel(paneID):
            if let pane = panesByID[paneID] {
                return AnyView(
                    PaneThumbnailTile(
                        pane: pane,
                        isSelected: selectedPaneID == pane.id,
                        liveStatusBadge: liveStatusBadge(for: pane),
                        availableSize: size,
                        action: { onSelectPane(pane) }
                    )
                    .frame(width: max(0, size.width), height: max(0, size.height))
                )
            }
            return AnyView(Color.clear.frame(width: max(0, size.width), height: max(0, size.height)))

        case let .split(axis, children, rawFractions):
            let fractions = node.normalizedFractions(for: children.count, raw: rawFractions)
            let gapTotal = spacing * CGFloat(max(0, children.count - 1))

            switch axis {
            case .horizontal:
                let usableWidth = max(0, size.width - gapTotal)
                let widths = Self.resolvedLengths(
                    usable: usableWidth,
                    fractions: fractions,
                    minimumLength: minimumTileWidth
                )
                return AnyView(
                    HStack(spacing: spacing) {
                        ForEach(Array(children.enumerated()), id: \.offset) { idx, child in
                            let w = idx < widths.count ? widths[idx] : 0
                            renderNode(child, in: CGSize(width: w, height: size.height), panesByID: panesByID)
                        }
                    }
                    .frame(width: max(0, size.width), height: max(0, size.height))
                )

            case .vertical:
                let usableHeight = max(0, size.height - gapTotal)
                let heights = Self.resolvedLengths(
                    usable: usableHeight,
                    fractions: fractions,
                    minimumLength: minimumTileHeight
                )
                return AnyView(
                    VStack(spacing: spacing) {
                        ForEach(Array(children.enumerated()), id: \.offset) { idx, child in
                            let h = idx < heights.count ? heights[idx] : 0
                            renderNode(child, in: CGSize(width: size.width, height: h), panesByID: panesByID)
                        }
                    }
                    .frame(width: max(0, size.width), height: max(0, size.height))
                )
            }
        }
    }

    private func liveStatusBadge(for pane: MobileWorkspacePane) -> (label: String, color: Color)? {
        switch pane.kind {
        case .agentSession:
            guard let threadID = pane.agentSession?.threadID,
                  let summary = hostController.runtimeSessions.first(where: { $0.threadID == threadID }) else {
                return nil
            }
            if summary.hasPendingApproval { return ("Approval", .orange) }
            if summary.hasPendingQuestion { return ("Question", .orange) }
            if summary.isBusy { return ("Running", .blue) }
            return nil

        case .herdrTerminal:
            guard let binding = pane.herdr,
                  let term = hostController.terminal(for: binding) else { return nil }
            if let st = term.status {
                let lower = st.state.lowercased()
                if ["waiting", "blocked", "approval", "input"].contains(lower) {
                    return (st.state.capitalized, .orange)
                }
                if ["working", "running", "thinking"].contains(lower) {
                    return ("Active", .green)
                }
            }
            if !term.isLive { return ("Ended", .secondary) }
            return nil

        case .localTerminal:
            return ("Mac only", .secondary)

        default:
            return nil
        }
    }
}

private struct PaneThumbnailTile: View {
    let pane: MobileWorkspacePane
    let isSelected: Bool
    let liveStatusBadge: (label: String, color: Color)?
    let availableSize: CGSize
    let action: () -> Void

    var body: some View {
        let isCompact = availableSize.width < 110 || availableSize.height < 64
        let pad: CGFloat = isCompact ? 7 : 10
        let cornerRadius: CGFloat = isCompact ? 10 : 14
        let showPreviewBars = availableSize.height >= 58 && availableSize.width >= 60
        let barHeightBudget = availableSize.height - (pad * 2) - (isCompact ? 22 : 26)
        let lineCount = max(1, min(9, Int(barHeightBudget / 10)))

        Button(action: action) {
            VStack(alignment: .leading, spacing: isCompact ? 5 : 8) {
                HStack(spacing: isCompact ? 4 : 6) {
                    Image(systemName: MobileSystemPresentation.paneSymbol(for: pane))
                        .font((isCompact ? Font.caption2 : Font.caption).weight(.semibold))
                        .foregroundStyle(MobileSystemPresentation.paneIconColor(for: pane, isFocused: isSelected))
                    Text(pane.displayTitle)
                        .font((isCompact ? Font.caption : Font.subheadline).weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if let badge = liveStatusBadge {
                        Circle()
                            .fill(badge.color)
                            .frame(width: 6, height: 6)
                            .accessibilityLabel(badge.label)
                    }
                }

                if showPreviewBars {
                    PanePreviewBars(
                        pane: pane,
                        isSelected: isSelected,
                        lineCount: lineCount
                    )
                }
                Spacer(minLength: 0)
            }
            .padding(pad)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                ZStack {
                    Color(.secondarySystemGroupedBackground)
                    if isSelected {
                        Color.accentColor.opacity(0.14)
                    }
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color(.separator).opacity(0.45),
                        lineWidth: isSelected ? 2 : 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(pane.displayTitle), \(pane.kind.rawValue)\(isSelected ? ", selected" : "")")
    }
}

/// Abstract, system-colored wireframe lines giving each pane tile a readable
/// visual signature (terminal prompt/output vs agent response vs git diff)
/// without inventing fake text.
private struct PanePreviewBars: View {
    let pane: MobileWorkspacePane
    let isSelected: Bool
    let lineCount: Int

    var body: some View {
        let seed = stableSeed(for: pane.id)
        VStack(alignment: .leading, spacing: 5) {
            ForEach(0..<lineCount, id: \.self) { row in
                barRow(row: row, seed: seed)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func barRow(row: Int, seed: UInt64) -> some View {
        let mix = (seed &>> UInt64((row % 7) * 5)) & 0xFF
        let primaryFrac = 0.28 + Double(mix % 55) / 100.0
        let accentColor = accentFor(row: row, pane: pane)

        GeometryReader { geo in
            let w = max(0, geo.size.width)
            let accentW: CGFloat = accentColor == nil ? 0 : min(w * 0.28, 22)
            let gap: CGFloat = accentColor == nil ? 0 : 4
            let remaining = max(0, w - accentW - gap)
            let mainW = max(min(remaining, 10), remaining * CGFloat(primaryFrac))
            HStack(spacing: gap) {
                if let accentColor, accentW >= 4 {
                    Capsule()
                        .fill(accentColor)
                        .frame(width: accentW, height: 3.5)
                }
                if mainW >= 4 {
                    Capsule()
                        .fill(Color(.tertiaryLabel).opacity(isSelected ? 0.55 : 0.42))
                        .frame(width: mainW, height: 3.5)
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: 4)
    }

    private func accentFor(row: Int, pane: MobileWorkspacePane) -> Color? {
        switch pane.kind {
        case .agentSession:
            if row == 0 || row == lineCount - 1 { return Color.purple.opacity(0.75) }
            if row == 1 { return Color.blue.opacity(0.6) }
            return nil
        case .herdrTerminal:
            let lower = pane.displayTitle.lowercased()
            if lower.contains("git") {
                if row % 4 == 1 { return Color.red.opacity(0.65) }
                if row % 4 == 2 { return Color.green.opacity(0.65) }
                return row == 0 ? Color.purple.opacity(0.65) : nil
            }
            if row == 0 { return Color.blue.opacity(0.75) }
            if row == lineCount - 1 { return Color.purple.opacity(0.7) }
            if row % 2 == 1 { return Color.green.opacity(0.65) }
            return nil
        case .localTerminal:
            return row == 0 ? Color(.tertiaryLabel) : nil
        case .browser:
            return row == 0 ? Color.blue.opacity(0.65) : nil
        case .agents, .workspaces:
            return row % 2 == 0 ? Color.orange.opacity(0.65) : nil
        }
    }

    private func stableSeed(for id: UUID) -> UInt64 {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        var h: UInt64 = 14_695_981_039_346_656_037
        for b in bytes {
            h ^= UInt64(b)
            h = h &* 1_099_511_628_211
        }
        return h
    }
}
