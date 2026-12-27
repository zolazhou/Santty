import CoreText
import Foundation
import Observation
import SanttyAgentClient
import SwiftUI
import UIKit

// MARK: - Navigation Destination Value

struct MobileTurnDiffDestination: Identifiable, Hashable {
    let id = UUID()
    let summary: AgentTurnChangesSummary
    let initialFilePath: String?
}

// MARK: - Prepared Diff Models

struct MobileDiffChunk: Identifiable {
    let id: String
    let filePath: String
    let startIndex: Int
    let lines: [AgentDiffLine]
    let language: String?
}

struct MobilePreparedDiffFile: Identifiable {
    let id: String
    let file: AgentTurnFileChange
    let lines: [AgentDiffLine]
    let chunks: [MobileDiffChunk]
    let language: String?
    let maxLineNumber: Int
    let gutterWidth: CGFloat
    let maxCodeWidth: CGFloat

    var hasRenderableDiff: Bool { !lines.isEmpty }
    var lineCount: Int { lines.count }

    static let chunkSize = 48
    static let codeFontSize: CGFloat = 12.5
    static let gutterFontSize: CGFloat = 11.0
    static let unwrappedRowHeight: CGFloat = 21.0
    static let hunkRowHeight: CGFloat = 26.0
    static let accentBarWidth: CGFloat = 3.0
    static let codeLeadingPadding: CGFloat = 10.0
    static let codeTrailingPadding: CGFloat = 20.0

    @MainActor
    static func build(from file: AgentTurnFileChange) -> MobilePreparedDiffFile {
        let lang = AgentDiffEngine.language(forPath: file.path)
        let lines: [AgentDiffLine]
        if file.isBinary {
            lines = []
        } else {
            let doc = AgentDiffEngine.buildReviewDocument(from: [file.toAgentFileDiff()])
            lines = Self.normalizeLeadingHunkHeader(in: doc.lines, unifiedPatch: file.unifiedPatch)
        }

        let maxLineNum = lines.reduce(0) { best, line in
            max(best, max(line.oldLineNumber ?? 0, line.newLineNumber ?? 0))
        }
        let digitCount = max(2, String(max(1, maxLineNum)).count)
        let gutterFont = UIFont.monospacedDigitSystemFont(ofSize: gutterFontSize, weight: .regular)
        let digitWidth = ("8" as NSString).size(withAttributes: [.font: gutterFont]).width
        let gutterWidth = ceil(accentBarWidth + 8 + CGFloat(digitCount) * digitWidth + 10)

        let codeFont = NativeAgentSharedFontResolver.codeFont(family: nil, size: codeFontSize, weight: .regular)
        let asciiCharWidth = ("M" as NSString).size(withAttributes: [.font: codeFont]).width
        let maxCodeWidth = Self.measureMaxCodeWidth(
            lines: lines,
            codeFont: codeFont,
            asciiCharWidth: asciiCharWidth
        )

        var chunks: [MobileDiffChunk] = []
        if !lines.isEmpty {
            chunks.reserveCapacity((lines.count + chunkSize - 1) / chunkSize)
            var idx = 0
            while idx < lines.count {
                let end = min(lines.count, idx + chunkSize)
                chunks.append(
                    MobileDiffChunk(
                        id: "\(file.path)#\(idx)",
                        filePath: file.path,
                        startIndex: idx,
                        lines: Array(lines[idx..<end]),
                        language: lang
                    )
                )
                idx = end
            }
        }

        return MobilePreparedDiffFile(
            id: file.path,
            file: file,
            lines: lines,
            chunks: chunks,
            language: lang,
            maxLineNumber: maxLineNum,
            gutterWidth: gutterWidth,
            maxCodeWidth: maxCodeWidth
        )
    }

    /// Preserves the leading `@@ -old +new @@` range bar right below each file header
    /// (matching Git-client diff views) when `AgentDiffEngine` omits an empty-context first hunk.
    private static func normalizeLeadingHunkHeader(
        in lines: [AgentDiffLine],
        unifiedPatch: String?
    ) -> [AgentDiffLine] {
        guard !lines.isEmpty,
              let patch = unifiedPatch,
              let firstHunk = firstHunkHeaderLine(in: patch) else {
            return lines
        }

        if let first = lines.first, first.kind == .hunkSeparator {
            if first.text.hasPrefix("@@") {
                return lines
            }
            var updated = lines
            updated[0] = AgentDiffLine(kind: .hunkSeparator, text: firstHunk)
            return updated
        }

        var updated: [AgentDiffLine] = [AgentDiffLine(kind: .hunkSeparator, text: firstHunk)]
        updated.append(contentsOf: lines)
        return updated
    }

    private static func firstHunkHeaderLine(in patch: String) -> String? {
        for raw in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("@@"), trimmed.contains(" @@") || trimmed.hasSuffix("@@") {
                return trimmed
            }
            if raw.hasPrefix("+") || raw.hasPrefix("-") {
                if !raw.hasPrefix("+++") && !raw.hasPrefix("---") {
                    break
                }
            }
        }
        return nil
    }

    private static func measureMaxCodeWidth(
        lines: [AgentDiffLine],
        codeFont: UIFont,
        asciiCharWidth: CGFloat
    ) -> CGFloat {
        var maxWidth: CGFloat = 0
        for line in lines {
            guard line.kind != .hunkSeparator && line.kind != .truncated else { continue }
            let text = line.text
            guard !text.isEmpty else { continue }
            let width: CGFloat
            if text.utf8.allSatisfy({ $0 < 128 }) {
                var cols = 0
                for byte in text.utf8 {
                    if byte == 9 { // tab -> up to 4 cols
                        cols += 4 - (cols % 4)
                    } else {
                        cols += 1
                    }
                }
                width = CGFloat(cols) * asciiCharWidth
            } else {
                let expanded = text.replacingOccurrences(of: "\t", with: "    ")
                width = (expanded as NSString).size(withAttributes: [.font: codeFont]).width
            }
            if width > maxWidth {
                maxWidth = width
            }
        }
        return ceil(maxWidth + codeLeadingPadding + codeTrailingPadding)
    }
}

// MARK: - Synchronized Horizontal Scroll Per File

@MainActor
final class DiffFileHorizontalScrollGroup {
    private var entries: [WeakScrollEntry] = []
    private(set) var currentOffsetX: CGFloat = 0
    private var isBroadcasting = false

    private final class WeakScrollEntry {
        weak var scrollView: UIScrollView?
        init(_ scrollView: UIScrollView) { self.scrollView = scrollView }
    }

    func register(_ scrollView: UIScrollView) {
        entries.removeAll { $0.scrollView == nil || $0.scrollView === scrollView }
        entries.append(WeakScrollEntry(scrollView))
        let maxX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
        let targetX = min(currentOffsetX, maxX)
        if abs(scrollView.contentOffset.x - targetX) > 0.5 {
            isBroadcasting = true
            scrollView.contentOffset.x = targetX
            isBroadcasting = false
        }
    }

    func unregister(_ scrollView: UIScrollView) {
        entries.removeAll { $0.scrollView == nil || $0.scrollView === scrollView }
    }

    func didScroll(_ source: UIScrollView) {
        guard !isBroadcasting else { return }
        let x = source.contentOffset.x
        currentOffsetX = max(0, x)
        isBroadcasting = true
        defer { isBroadcasting = false }
        var needsPrune = false
        for entry in entries {
            guard let sv = entry.scrollView else {
                needsPrune = true
                continue
            }
            guard sv !== source else { continue }
            let clampedX = min(max(0, x), max(0, sv.contentSize.width - sv.bounds.width))
            if abs(sv.contentOffset.x - clampedX) > 0.5 {
                sv.contentOffset.x = clampedX
            }
        }
        if needsPrune {
            entries.removeAll { $0.scrollView == nil }
        }
    }

    func reset() {
        currentOffsetX = 0
        isBroadcasting = true
        defer { isBroadcasting = false }
        for entry in entries {
            entry.scrollView?.setContentOffset(.zero, animated: false)
        }
    }
}

// MARK: - View Model

@MainActor
@Observable
final class MobileTurnDiffViewModel {
    let summary: AgentTurnChangesSummary
    let preparedFiles: [MobilePreparedDiffFile]
    var collapsedPaths: Set<String> = []
    var viewedPaths: Set<String> = []
    var isLineWrapEnabled: Bool = false

    @ObservationIgnored private var scrollGroups: [String: DiffFileHorizontalScrollGroup] = [:]

    init(summary: AgentTurnChangesSummary) {
        self.summary = summary
        self.preparedFiles = summary.files.map { MobilePreparedDiffFile.build(from: $0) }
    }

    var allCollapsed: Bool {
        !preparedFiles.isEmpty && collapsedPaths.count >= preparedFiles.count
    }

    var viewedCount: Int {
        viewedPaths.count
    }

    var formattedStatsSubtitle: String {
        Self.formatStatsSubtitle(
            added: summary.totalAddedLines,
            removed: summary.totalRemovedLines,
            fileCount: summary.fileCount
        )
    }

    static func formatStatsSubtitle(added: Int, removed: Int, fileCount: Int) -> String {
        let addedStr = added.formatted(.number)
        let removedStr = removed.formatted(.number)
        if added > 0 && removed > 0 {
            return "+\(addedStr) · −\(removedStr)"
        }
        if added > 0 {
            return "+\(addedStr)"
        }
        if removed > 0 {
            return "−\(removedStr)"
        }
        return fileCount == 1 ? "1 file" : "\(fileCount) files"
    }

    func isCollapsed(_ path: String) -> Bool {
        collapsedPaths.contains(path)
    }

    func isViewed(_ path: String) -> Bool {
        viewedPaths.contains(path)
    }

    func toggleCollapsed(_ path: String) {
        if collapsedPaths.contains(path) {
            collapsedPaths.remove(path)
        } else {
            collapsedPaths.insert(path)
        }
    }

    func toggleViewed(_ path: String) {
        if viewedPaths.contains(path) {
            viewedPaths.remove(path)
            collapsedPaths.remove(path)
        } else {
            viewedPaths.insert(path)
            collapsedPaths.insert(path)
        }
    }

    func expand(_ path: String) {
        collapsedPaths.remove(path)
    }

    func toggleCollapseAll() {
        if allCollapsed {
            collapsedPaths.removeAll()
        } else {
            collapsedPaths = Set(preparedFiles.map(\.id))
        }
    }

    func resetViewed() {
        viewedPaths.removeAll()
        collapsedPaths.removeAll()
    }

    func scrollGroup(for path: String) -> DiffFileHorizontalScrollGroup {
        if let existing = scrollGroups[path] {
            return existing
        }
        let group = DiffFileHorizontalScrollGroup()
        scrollGroups[path] = group
        return group
    }
}

// MARK: - Main Full-Screen Diff Viewer (Pushed onto NavigationStack)

struct MobileTurnDiffView: View {
    let summary: AgentTurnChangesSummary
    let initialFilePath: String?

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var model: MobileTurnDiffViewModel
    @State private var showFileNavigator = false
    @State private var scrollTargetPath: String?
    @State private var didPerformInitialScroll = false
    @State private var copiedFeedback = false

    init(summary: AgentTurnChangesSummary, initialFilePath: String? = nil) {
        self.summary = summary
        self.initialFilePath = initialFilePath
        self._model = State(initialValue: MobileTurnDiffViewModel(summary: summary))
    }

    private var isRegularLayout: Bool {
        MobileLayoutMode.resolve(horizontalSizeClass: horizontalSizeClass) == .regular
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                if model.preparedFiles.isEmpty {
                    ContentUnavailableView(
                        "No Changes",
                        systemImage: "doc.text",
                        description: Text("This turn has no recorded file changes.")
                    )
                    .padding(.top, 64)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(model.preparedFiles) { prepared in
                            Section {
                                if !model.isCollapsed(prepared.id) {
                                    fileBodyView(for: prepared)
                                }
                            } header: {
                                MobileDiffFileHeaderView(
                                    file: prepared.file,
                                    isCollapsed: model.isCollapsed(prepared.id),
                                    isViewed: model.isViewed(prepared.id),
                                    onToggleCollapse: {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            model.toggleCollapsed(prepared.id)
                                        }
                                    },
                                    onToggleViewed: {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            model.toggleViewed(prepared.id)
                                        }
                                    },
                                    onCopyPath: {
                                        UIPasteboard.general.string = prepared.file.path
                                    },
                                    onCopyPatch: {
                                        if let patch = prepared.file.unifiedPatch, !patch.isEmpty {
                                            UIPasteboard.general.string = patch
                                        }
                                    }
                                )
                            }
                            .id(prepared.id)
                        }
                    }
                    .padding(.bottom, 28)
                }
            }
            .mobileUnifiedCanvasBackground()
            .mobileSoftScrollEdge(.top)
            .hidesBottomTabBar(true)
            .onAppear {
                guard !didPerformInitialScroll, let target = initialFilePath else { return }
                didPerformInitialScroll = true
                model.expand(target)
                Task { @MainActor in
                    await Task.yield()
                    proxy.scrollTo(target, anchor: .top)
                }
            }
            .onChange(of: scrollTargetPath) { _, target in
                guard let target else { return }
                model.expand(target)
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(target, anchor: .top)
                }
                scrollTargetPath = nil
            }
        }
        .modifier(
            MobileDiffNavigationHeaderModifier(
                title: "Turn Changes",
                subtitle: model.formattedStatsSubtitle,
                isRegularLayout: isRegularLayout
            )
        )
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            model.toggleCollapseAll()
                        }
                    } label: {
                        Label(
                            model.allCollapsed ? "Expand All Files" : "Collapse All Files",
                            systemImage: model.allCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical"
                        )
                    }

                    Button {
                        model.isLineWrapEnabled.toggle()
                    } label: {
                        Label(
                            model.isLineWrapEnabled ? "Disable Line Wrap" : "Wrap Long Lines",
                            systemImage: model.isLineWrapEnabled ? "arrow.left.and.right.text.vertical" : "text.word.spacing"
                        )
                    }

                    if model.viewedCount > 0 {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                model.resetViewed()
                            }
                        } label: {
                            Label("Reset Viewed (\(model.viewedCount))", systemImage: "checkmark.square")
                        }
                    }

                    if !summary.copyablePatch.isEmpty {
                        Divider()
                        Button {
                            UIPasteboard.general.string = summary.copyablePatch
                            copiedFeedback = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.4))
                                copiedFeedback = false
                            }
                        } label: {
                            Label(
                                copiedFeedback ? "Patch Copied" : "Copy Full Patch",
                                systemImage: copiedFeedback ? "checkmark" : "doc.on.doc"
                            )
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Diff Options")

                Button {
                    showFileNavigator = true
                } label: {
                    Image(systemName: "list.bullet.indent")
                }
                .accessibilityLabel("Changed Files")
            }
        }
        .sheet(isPresented: $showFileNavigator) {
            MobileDiffFilesNavigatorSheet(
                model: model,
                onSelectFile: { path in
                    showFileNavigator = false
                    scrollTargetPath = path
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private func fileBodyView(for prepared: MobilePreparedDiffFile) -> some View {
        if prepared.hasRenderableDiff {
            ForEach(prepared.chunks) { chunk in
                MobileDiffChunkRepresentable(
                    chunk: chunk,
                    gutterWidth: prepared.gutterWidth,
                    fileMaxCodeWidth: prepared.maxCodeWidth,
                    isWrapped: model.isLineWrapEnabled,
                    scrollGroup: model.scrollGroup(for: prepared.id)
                )
            }
        } else {
            HStack(spacing: 8) {
                Image(systemName: prepared.file.isBinary ? "doc.zipper" : "doc.text")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text(
                    prepared.file.isBinary
                        ? "Binary file changed"
                        : "No textual diff available"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(MobileSurfaceStyle.canvasBackground)
        }
    }
}

// MARK: - Navigation Header (Title + Compact Stats Subtitle)

private struct MobileDiffNavigationHeaderModifier: ViewModifier {
    let title: String
    let subtitle: String
    let isRegularLayout: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .navigationTitle(title)
                .navigationSubtitle(subtitle)
                .navigationBarTitleDisplayMode(.inline)
        } else {
            content
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 1) {
                            Text(title)
                                .font(.headline)
                                .lineLimit(1)
                            Text(subtitle)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
        }
    }
}

// MARK: - Sticky Edge-to-Edge File Header Bar

private struct MobileDiffFileHeaderView: View {
    let file: AgentTurnFileChange
    let isCollapsed: Bool
    let isViewed: Bool
    let onToggleCollapse: () -> Void
    let onToggleViewed: () -> Void
    let onCopyPath: () -> Void
    let onCopyPatch: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color(.separator).opacity(0.45))
                .frame(height: 1.0 / UIScreen.main.scale)

            HStack(spacing: 8) {
                Button(action: onToggleCollapse) {
                    HStack(spacing: 8) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)

                        MobileDiffFileStatusGlyph(kind: file.kind)

                        Text(file.path)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isViewed ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if file.isBinary {
                            Text("Binary")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .fixedSize()
                        } else {
                            HStack(spacing: 4) {
                                if file.addedLines > 0 {
                                    Text("+\(file.addedLines.formatted(.number))")
                                        .foregroundStyle(Color(uiColor: .systemGreen))
                                }
                                if file.removedLines > 0 {
                                    Text("−\(file.removedLines.formatted(.number))")
                                        .foregroundStyle(Color(uiColor: .systemRed))
                                }
                            }
                            .font(.caption.monospaced().weight(.semibold))
                            .fixedSize()
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button(action: onToggleViewed) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isViewed ? Color.accentColor : Color.clear)
                            .frame(width: 21, height: 21)
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(
                                isViewed ? Color.accentColor : Color(.tertiaryLabel),
                                lineWidth: 1.5
                            )
                            .frame(width: 21, height: 21)
                        if isViewed {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isViewed ? "Mark \(file.path) unviewed" : "Mark \(file.path) viewed")
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .padding(.vertical, 7)
            .background(Color(.secondarySystemBackground))
            .contextMenu {
                Button(action: onToggleViewed) {
                    Label(isViewed ? "Mark Unviewed" : "Mark Viewed", systemImage: isViewed ? "square" : "checkmark.square")
                }
                Button(action: onCopyPath) {
                    Label("Copy File Path", systemImage: "doc.on.doc")
                }
                if let patch = file.unifiedPatch, !patch.isEmpty {
                    Button(action: onCopyPatch) {
                        Label("Copy File Patch", systemImage: "square.on.square")
                    }
                }
            }

            Rectangle()
                .fill(Color(.separator).opacity(0.45))
                .frame(height: 1.0 / UIScreen.main.scale)
        }
    }
}

private struct MobileDiffFileStatusGlyph: View {
    let kind: AgentTurnFileChangeKind

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: 1.4)
                .frame(width: 19, height: 19)

            switch kind {
            case .modified:
                Circle()
                    .fill(strokeColor)
                    .frame(width: 5.5, height: 5.5)
            case .added:
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(strokeColor)
            case .deleted:
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(strokeColor)
            case .renamed:
                Image(systemName: "arrow.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(strokeColor)
            }
        }
        .accessibilityLabel(kind.displayLabel)
    }

    private var strokeColor: Color {
        switch kind {
        case .added: Color(uiColor: .systemGreen)
        case .modified: Color(.secondaryLabel)
        case .deleted: Color(uiColor: .systemRed)
        case .renamed: Color(uiColor: .systemBlue)
        }
    }
}

// MARK: - Quick File Jump Navigator Sheet

private struct MobileDiffFilesNavigatorSheet: View {
    let model: MobileTurnDiffViewModel
    let onSelectFile: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.preparedFiles) { prepared in
                    let file = prepared.file
                    let nsPath = file.path as NSString
                    let fileName = nsPath.lastPathComponent
                    let parentDir = nsPath.deletingLastPathComponent
                    let isViewed = model.isViewed(prepared.id)

                    Button {
                        onSelectFile(prepared.id)
                    } label: {
                        HStack(spacing: 10) {
                            MobileDiffFileStatusGlyph(kind: file.kind)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(fileName.isEmpty ? file.path : fileName)
                                    .font(.subheadline.monospaced().weight(.medium))
                                    .foregroundStyle(isViewed ? .secondary : .primary)
                                    .lineLimit(1)
                                if !parentDir.isEmpty {
                                    Text(parentDir)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                }
                            }

                            Spacer(minLength: 6)

                            if file.isBinary {
                                Text("Binary")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                            } else {
                                HStack(spacing: 4) {
                                    if file.addedLines > 0 {
                                        Text("+\(file.addedLines.formatted(.number))")
                                            .foregroundStyle(Color(uiColor: .systemGreen))
                                    }
                                    if file.removedLines > 0 {
                                        Text("−\(file.removedLines.formatted(.number))")
                                            .foregroundStyle(Color(uiColor: .systemRed))
                                    }
                                }
                                .font(.caption2.monospaced().weight(.semibold))
                            }

                            if isViewed {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Changed Files (\(model.preparedFiles.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Edge-to-Edge High-Performance UIKit Chunk Renderer

private struct MobileDiffChunkRepresentable: UIViewRepresentable {
    let chunk: MobileDiffChunk
    let gutterWidth: CGFloat
    let fileMaxCodeWidth: CGFloat
    let isWrapped: Bool
    let scrollGroup: DiffFileHorizontalScrollGroup

    func makeUIView(context: Context) -> MobileDiffChunkContainerView {
        let view = MobileDiffChunkContainerView()
        view.configure(
            chunk: chunk,
            gutterWidth: gutterWidth,
            fileMaxCodeWidth: fileMaxCodeWidth,
            isWrapped: isWrapped,
            scrollGroup: scrollGroup
        )
        return view
    }

    func updateUIView(_ uiView: MobileDiffChunkContainerView, context: Context) {
        uiView.configure(
            chunk: chunk,
            gutterWidth: gutterWidth,
            fileMaxCodeWidth: fileMaxCodeWidth,
            isWrapped: isWrapped,
            scrollGroup: scrollGroup
        )
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: MobileDiffChunkContainerView,
        context: Context
    ) -> CGSize? {
        let width = proposal.width ?? UIScreen.main.bounds.width
        guard width > 0, width.isFinite else { return nil }
        let height = uiView.preferredHeight(forTotalWidth: width)
        return CGSize(width: width, height: max(1, ceil(height)))
    }
}

/// Hosts a fixed left gutter (3pt change stripe + line numbers) beside a horizontally scrollable
/// code canvas, synchronized across all visible chunks of the same file.
@MainActor
private final class MobileDiffChunkContainerView: UIView, UIScrollViewDelegate {
    private let gutterView = DiffGutterCanvasView()
    private let codeScrollView = UIScrollView()
    private let codeCanvasView = DiffCodeCanvasView()
    private let hunkOverlayView = DiffHunkOverlayView()

    private var chunkID: String = ""
    private var chunk: MobileDiffChunk?
    private var gutterWidth: CGFloat = 44
    private var fileMaxCodeWidth: CGFloat = 0
    private var isWrapped: Bool = false
    private weak var scrollGroup: DiffFileHorizontalScrollGroup?
    private var renderedLines: [RenderedDiffLine] = []
    private var cachedWrapWidth: CGFloat = -1
    private var cachedRowMetrics: [RowMetric] = []
    private var cachedTotalHeight: CGFloat = 0

    struct RowMetric {
        let minY: CGFloat
        let height: CGFloat
    }

    struct RenderedDiffLine {
        let line: AgentDiffLine
        let attributedCode: NSAttributedString
        let displayLineNumber: String?
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemBackground
        clipsToBounds = true

        gutterView.backgroundColor = .systemBackground
        addSubview(gutterView)

        codeScrollView.backgroundColor = .clear
        codeScrollView.showsHorizontalScrollIndicator = false
        codeScrollView.showsVerticalScrollIndicator = false
        codeScrollView.alwaysBounceVertical = false
        codeScrollView.alwaysBounceHorizontal = false
        codeScrollView.isDirectionalLockEnabled = true
        codeScrollView.contentInsetAdjustmentBehavior = .never
        codeScrollView.delegate = self
        addSubview(codeScrollView)

        codeCanvasView.backgroundColor = .clear
        codeScrollView.addSubview(codeCanvasView)

        hunkOverlayView.backgroundColor = .clear
        hunkOverlayView.isUserInteractionEnabled = false
        addSubview(hunkOverlayView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        // Group holds weak refs, no explicit cleanup needed.
    }

    func configure(
        chunk: MobileDiffChunk,
        gutterWidth: CGFloat,
        fileMaxCodeWidth: CGFloat,
        isWrapped: Bool,
        scrollGroup: DiffFileHorizontalScrollGroup
    ) {
        let needsRebuildLines = self.chunkID != chunk.id
        let needsMetricReset = needsRebuildLines || self.isWrapped != isWrapped || abs(self.gutterWidth - gutterWidth) > 0.5
        let groupChanged = self.scrollGroup !== scrollGroup

        if groupChanged {
            self.scrollGroup?.unregister(codeScrollView)
            self.scrollGroup = scrollGroup
        }

        self.chunkID = chunk.id
        self.chunk = chunk
        self.gutterWidth = gutterWidth
        self.fileMaxCodeWidth = fileMaxCodeWidth
        self.isWrapped = isWrapped

        if needsRebuildLines {
            let scheme = MarkdownColorScheme.current
            let codeFont = NativeAgentSharedFontResolver.codeFont(
                family: nil,
                size: MobilePreparedDiffFile.codeFontSize,
                weight: .regular
            )
            let tabInterval = ("M" as NSString).size(withAttributes: [.font: codeFont]).width * 4
            let paragraph = NSMutableParagraphStyle()
            paragraph.defaultTabInterval = tabInterval
            paragraph.tabStops = []
            paragraph.lineSpacing = 3
            paragraph.lineBreakMode = .byWordWrapping

            self.renderedLines = chunk.lines.map { line in
                let displayNum: String? = switch line.kind {
                case .added:
                    line.newLineNumber.map(String.init)
                case .removed:
                    line.oldLineNumber.map(String.init)
                case .context:
                    (line.newLineNumber ?? line.oldLineNumber).map(String.init)
                case .hunkSeparator, .fileHeader, .truncated:
                    nil
                }

                let attributed: NSAttributedString
                if line.kind == .hunkSeparator || line.kind == .truncated || line.text.isEmpty {
                    attributed = NSAttributedString(
                        string: line.text,
                        attributes: [
                            .font: codeFont,
                            .foregroundColor: scheme.codeBase,
                            .paragraphStyle: paragraph,
                        ]
                    )
                } else {
                    let highlighted = LightweightCodeHighlighter.highlight(
                        line.text,
                        language: line.language ?? chunk.language,
                        fontSize: MobilePreparedDiffFile.codeFontSize,
                        scheme: scheme
                    )
                    let mutable = NSMutableAttributedString(attributedString: highlighted)
                    mutable.addAttribute(
                        .paragraphStyle,
                        value: paragraph,
                        range: NSRange(location: 0, length: mutable.length)
                    )
                    attributed = mutable
                }
                return RenderedDiffLine(
                    line: line,
                    attributedCode: attributed,
                    displayLineNumber: displayNum
                )
            }
        }

        if needsMetricReset {
            cachedWrapWidth = -1
        }

        codeScrollView.isScrollEnabled = !isWrapped
        setNeedsLayout()
        if bounds.width > 0 {
            layoutSubviews()
        }
        scrollGroup.register(codeScrollView)
    }

    func preferredHeight(forTotalWidth totalWidth: CGFloat) -> CGFloat {
        ensureMetrics(forTotalWidth: totalWidth)
        return cachedTotalHeight
    }

    private func ensureMetrics(forTotalWidth totalWidth: CGFloat) {
        let codeViewportWidth = max(80, totalWidth - gutterWidth)
        let targetKey: CGFloat = isWrapped ? codeViewportWidth : 0
        guard abs(cachedWrapWidth - targetKey) > 0.5 || cachedRowMetrics.count != renderedLines.count else {
            return
        }
        cachedWrapWidth = targetKey
        var metrics: [RowMetric] = []
        metrics.reserveCapacity(renderedLines.count)
        var y: CGFloat = 0

        let wrapContentWidth = max(
            40,
            codeViewportWidth - MobilePreparedDiffFile.codeLeadingPadding - 12
        )

        for item in renderedLines {
            let h: CGFloat
            switch item.line.kind {
            case .hunkSeparator, .truncated:
                h = MobilePreparedDiffFile.hunkRowHeight
            case .added, .removed, .context, .fileHeader:
                if isWrapped, item.attributedCode.length > 0 {
                    let measured = item.attributedCode.boundingRect(
                        with: CGSize(width: wrapContentWidth, height: .greatestFiniteMagnitude),
                        options: [.usesLineFragmentOrigin, .usesFontLeading],
                        context: nil
                    )
                    h = max(MobilePreparedDiffFile.unwrappedRowHeight, ceil(measured.height) + 6)
                } else {
                    h = MobilePreparedDiffFile.unwrappedRowHeight
                }
            }
            metrics.append(RowMetric(minY: y, height: h))
            y += h
        }

        cachedRowMetrics = metrics
        cachedTotalHeight = y
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let totalWidth = bounds.width
        let totalHeight = bounds.height
        guard totalWidth > 0, totalHeight > 0 else { return }

        ensureMetrics(forTotalWidth: totalWidth)

        let effectiveGutterW = min(gutterWidth, totalWidth * 0.4)
        let codeViewportW = max(1, totalWidth - effectiveGutterW)
        let contentWidth = isWrapped ? codeViewportW : max(codeViewportW, fileMaxCodeWidth)

        gutterView.frame = CGRect(x: 0, y: 0, width: effectiveGutterW, height: totalHeight)
        codeScrollView.frame = CGRect(x: effectiveGutterW, y: 0, width: codeViewportW, height: totalHeight)
        codeScrollView.contentSize = CGSize(width: contentWidth, height: totalHeight)
        codeCanvasView.frame = CGRect(x: 0, y: 0, width: contentWidth, height: totalHeight)
        hunkOverlayView.frame = bounds

        gutterView.update(lines: renderedLines, metrics: cachedRowMetrics)
        codeCanvasView.update(lines: renderedLines, metrics: cachedRowMetrics, isWrapped: isWrapped)
        hunkOverlayView.update(lines: renderedLines, metrics: cachedRowMetrics, gutterWidth: effectiveGutterW)

        scrollGroup?.register(codeScrollView)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isWrapped else { return }
        scrollGroup?.didScroll(scrollView)
    }
}

// MARK: - Palette Helpers

private enum MobileDiffPalette {
    static let addedBar = UIColor(red: 0.22, green: 0.78, blue: 0.45, alpha: 0.95)
    static let removedBar = UIColor(red: 0.94, green: 0.36, blue: 0.38, alpha: 0.95)

    static let addedRowBg = UIColor(red: 0.14, green: 0.44, blue: 0.24, alpha: 0.22)
    static let addedGutterBg = UIColor(red: 0.14, green: 0.44, blue: 0.24, alpha: 0.28)
    static let addedWordBg = UIColor(red: 0.20, green: 0.66, blue: 0.34, alpha: 0.38)
    static let addedLineNumber = UIColor(red: 0.46, green: 0.84, blue: 0.56, alpha: 0.85)

    static let removedRowBg = UIColor(red: 0.56, green: 0.16, blue: 0.18, alpha: 0.24)
    static let removedGutterBg = UIColor(red: 0.56, green: 0.16, blue: 0.18, alpha: 0.30)
    static let removedWordBg = UIColor(red: 0.82, green: 0.24, blue: 0.26, alpha: 0.40)
    static let removedLineNumber = UIColor(red: 0.94, green: 0.52, blue: 0.54, alpha: 0.85)

    static let contextLineNumber = UIColor.tertiaryLabel

    static let hunkBg = UIColor(red: 0.24, green: 0.34, blue: 0.50, alpha: 0.18)
    static let hunkDivider = UIColor.separator.withAlphaComponent(0.32)
    static let hunkText = UIColor(red: 0.62, green: 0.76, blue: 0.94, alpha: 0.88)
}

// MARK: - Pinned Left Gutter View (3pt Stripe + Single Line Number Column)

@MainActor
private final class DiffGutterCanvasView: UIView {
    private var lines: [MobileDiffChunkContainerView.RenderedDiffLine] = []
    private var metrics: [MobileDiffChunkContainerView.RowMetric] = []
    private let numberFont = UIFont.monospacedDigitSystemFont(
        ofSize: MobilePreparedDiffFile.gutterFontSize,
        weight: .regular
    )

    func update(
        lines: [MobileDiffChunkContainerView.RenderedDiffLine],
        metrics: [MobileDiffChunkContainerView.RowMetric]
    ) {
        self.lines = lines
        self.metrics = metrics
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let width = bounds.width
        let barW = MobilePreparedDiffFile.accentBarWidth
        let rightPad: CGFloat = 10
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right

        for idx in 0..<min(lines.count, metrics.count) {
            let metric = metrics[idx]
            let rowRect = CGRect(x: 0, y: metric.minY, width: width, height: metric.height)
            guard rowRect.intersects(rect) else { continue }
            let item = lines[idx]

            switch item.line.kind {
            case .added:
                ctx.setFillColor(MobileDiffPalette.addedGutterBg.cgColor)
                ctx.fill(rowRect)
                ctx.setFillColor(MobileDiffPalette.addedBar.cgColor)
                ctx.fill(CGRect(x: 0, y: metric.minY, width: barW, height: metric.height))

            case .removed:
                ctx.setFillColor(MobileDiffPalette.removedGutterBg.cgColor)
                ctx.fill(rowRect)
                ctx.setFillColor(MobileDiffPalette.removedBar.cgColor)
                ctx.fill(CGRect(x: 0, y: metric.minY, width: barW, height: metric.height))

            case .hunkSeparator, .truncated:
                continue

            case .context, .fileHeader:
                break
            }

            if let numStr = item.displayLineNumber {
                let textColor: UIColor = switch item.line.kind {
                case .added: MobileDiffPalette.addedLineNumber
                case .removed: MobileDiffPalette.removedLineNumber
                default: MobileDiffPalette.contextLineNumber
                }
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: numberFont,
                    .foregroundColor: textColor,
                    .paragraphStyle: paragraph,
                ]
                let textHeight = numberFont.lineHeight
                let textY = metric.minY + (MobilePreparedDiffFile.unwrappedRowHeight - textHeight) / 2
                let numRect = CGRect(
                    x: barW + 2,
                    y: textY,
                    width: max(0, width - barW - 2 - rightPad),
                    height: textHeight
                )
                (numStr as NSString).draw(in: numRect, withAttributes: attrs)
            }
        }
    }
}

// MARK: - Horizontally Scrollable Code Canvas View

@MainActor
private final class DiffCodeCanvasView: UIView {
    private var lines: [MobileDiffChunkContainerView.RenderedDiffLine] = []
    private var metrics: [MobileDiffChunkContainerView.RowMetric] = []
    private var isWrapped: Bool = false

    func update(
        lines: [MobileDiffChunkContainerView.RenderedDiffLine],
        metrics: [MobileDiffChunkContainerView.RowMetric],
        isWrapped: Bool
    ) {
        self.lines = lines
        self.metrics = metrics
        self.isWrapped = isWrapped
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let width = bounds.width
        let leadX = MobilePreparedDiffFile.codeLeadingPadding

        for idx in 0..<min(lines.count, metrics.count) {
            let metric = metrics[idx]
            let rowRect = CGRect(x: 0, y: metric.minY, width: width, height: metric.height)
            guard rowRect.intersects(rect) else { continue }
            let item = lines[idx]

            switch item.line.kind {
            case .added:
                ctx.setFillColor(MobileDiffPalette.addedRowBg.cgColor)
                ctx.fill(rowRect)
            case .removed:
                ctx.setFillColor(MobileDiffPalette.removedRowBg.cgColor)
                ctx.fill(rowRect)
            case .hunkSeparator, .truncated:
                continue
            case .context, .fileHeader:
                break
            }

            guard item.attributedCode.length > 0 else { continue }

            if isWrapped {
                let drawRect = CGRect(
                    x: leadX,
                    y: metric.minY + 3,
                    width: max(20, width - leadX - 12),
                    height: metric.height - 6
                )
                item.attributedCode.draw(
                    with: drawRect,
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    context: nil
                )
            } else {
                let ctLine = CTLineCreateWithAttributedString(item.attributedCode)

                // Draw intra-line word diff highlights behind the syntax-highlighted glyphs.
                if !item.line.wordHighlights.isEmpty {
                    let highlightColor: UIColor = item.line.kind == .added
                        ? MobileDiffPalette.addedWordBg
                        : MobileDiffPalette.removedWordBg
                    ctx.setFillColor(highlightColor.cgColor)
                    let maxLen = item.attributedCode.length
                    for range in item.line.wordHighlights {
                        guard range.location >= 0, NSMaxRange(range) <= maxLen else { continue }
                        let startX = CTLineGetOffsetForStringIndex(ctLine, range.location, nil)
                        let endX = CTLineGetOffsetForStringIndex(ctLine, NSMaxRange(range), nil)
                        let spanW = max(2, endX - startX)
                        let pillRect = CGRect(
                            x: leadX + startX,
                            y: metric.minY + 2,
                            width: spanW,
                            height: metric.height - 4
                        )
                        let path = UIBezierPath(roundedRect: pillRect, cornerRadius: 3)
                        ctx.addPath(path.cgPath)
                        ctx.fillPath()
                    }
                }

                // Draw syntax-highlighted text using CoreText (flip local Y for UIKit coords).
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                var leading: CGFloat = 0
                CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading)
                let textHeight = ascent + descent
                let baselineY = metric.minY + (metric.height - textHeight) / 2 + ascent

                ctx.saveGState()
                ctx.textMatrix = .identity
                ctx.translateBy(x: leadX, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                CTLineDraw(ctLine, ctx)
                ctx.restoreGState()
            }
        }
    }
}

// MARK: - Full-Bleed Pinned Hunk Separator Overlay

@MainActor
private final class DiffHunkOverlayView: UIView {
    private var lines: [MobileDiffChunkContainerView.RenderedDiffLine] = []
    private var metrics: [MobileDiffChunkContainerView.RowMetric] = []
    private var gutterWidth: CGFloat = 44
    private let hunkFont = NativeAgentSharedFontResolver.codeFont(family: nil, size: 11.5, weight: .regular)

    func update(
        lines: [MobileDiffChunkContainerView.RenderedDiffLine],
        metrics: [MobileDiffChunkContainerView.RowMetric],
        gutterWidth: CGFloat
    ) {
        self.lines = lines
        self.metrics = metrics
        self.gutterWidth = gutterWidth
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let width = bounds.width
        let hairline = 1.0 / UIScreen.main.scale

        for idx in 0..<min(lines.count, metrics.count) {
            let item = lines[idx]
            guard item.line.kind == .hunkSeparator || item.line.kind == .truncated else { continue }
            let metric = metrics[idx]
            let rowRect = CGRect(x: 0, y: metric.minY, width: width, height: metric.height)
            guard rowRect.intersects(rect) else { continue }

            ctx.setFillColor(UIColor.systemBackground.cgColor)
            ctx.fill(rowRect)
            ctx.setFillColor(MobileDiffPalette.hunkBg.cgColor)
            ctx.fill(rowRect)

            ctx.setFillColor(MobileDiffPalette.hunkDivider.cgColor)
            ctx.fill(CGRect(x: 0, y: metric.minY, width: width, height: hairline))
            ctx.fill(CGRect(x: 0, y: metric.minY + metric.height - hairline, width: width, height: hairline))

            let textColor = item.line.kind == .truncated ? UIColor.secondaryLabel : MobileDiffPalette.hunkText
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: hunkFont,
                .foregroundColor: textColor,
                .paragraphStyle: paragraph,
            ]
            let textX = item.line.kind == .truncated ? 14 : (gutterWidth + MobilePreparedDiffFile.codeLeadingPadding)
            let textH = hunkFont.lineHeight
            let textRect = CGRect(
                x: textX,
                y: metric.minY + (metric.height - textH) / 2,
                width: max(0, width - textX - 12),
                height: textH
            )
            (item.line.text as NSString).draw(in: textRect, withAttributes: attrs)
        }
    }
}
