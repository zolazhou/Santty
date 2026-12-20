import Markdown
import SanttyAgentClient
import SwiftUI
import UIKit

// MARK: - Shared UIKit TextKit 1 View (1:1 Parity with macOS MarkdownAttributedRenderer)

/// Read-only, selectable, self-sizing TextKit 1 `UITextView` that renders `NSAttributedString`
/// produced by the shared `MarkdownAttributedRenderer`: preserves `NSTextAttachment` file-link
/// chip icons, `NSTextTab` hanging list indents, warm inline code styling, `.santtyThematicBreak`
/// hairline rules, and tappable `.santtyFileLink` chips.
final class MobileMarkdownDisplayTextView: UITextView, UIGestureRecognizerDelegate {
    var onOpenFileLink: ((MarkdownFileLink) -> Void)?

    private var activeFileLinkRange: NSRange?
    private lazy var fileLinkTapRecognizer: UITapGestureRecognizer = {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleFileLinkTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        return tap
    }()

    init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: .zero)
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        super.init(frame: .zero, textContainer: container)

        isEditable = false
        isScrollEnabled = false
        isSelectable = true
        backgroundColor = .clear
        textContainerInset = .zero
        dataDetectorTypes = []
        adjustsFontForContentSizeCategory = false
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)

        let scheme = MarkdownColorScheme.current
        linkTextAttributes = [
            .foregroundColor: scheme.link,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]

        addGestureRecognizer(fileLinkTapRecognizer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ rect: CGRect) {
        drawActiveFileLinkChip(in: rect)
        super.draw(rect)
        drawThematicBreaks(in: rect)
    }

    // MARK: - Touch & Tap Handling for File-Link Chips

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === fileLinkTapRecognizer {
            let point = gestureRecognizer.location(in: self)
            return fileLink(at: point) != nil
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let point = touches.first?.location(in: self), let hit = fileLink(at: point) {
            setActiveFileLinkRange(hit.1)
        } else {
            setActiveFileLinkRange(nil)
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        if activeFileLinkRange != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.setActiveFileLinkRange(nil)
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        setActiveFileLinkRange(nil)
        super.touchesCancelled(touches, with: event)
    }

    @objc private func handleFileLinkTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let point = recognizer.location(in: self)
        guard let hit = fileLink(at: point) else { return }
        selectedTextRange = nil
        onOpenFileLink?(hit.0)
    }

    private func setActiveFileLinkRange(_ newRange: NSRange?) {
        guard activeFileLinkRange != newRange else { return }
        activeFileLinkRange = newRange
        setNeedsDisplay()
    }

    func fileLink(at viewPoint: CGPoint) -> (MarkdownFileLink, NSRange)? {
        let storage = textStorage
        guard storage.length > 0 else { return nil }
        layoutManager.ensureLayout(for: textContainer)
        let containerPoint = CGPoint(
            x: viewPoint.x - textContainerInset.left,
            y: viewPoint.y - textContainerInset.top
        )
        var fraction: CGFloat = 0
        let charIndex = layoutManager.characterIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceBetweenInsertionPoints: &fraction
        )
        guard charIndex < storage.length else { return nil }
        var effectiveRange = NSRange(location: 0, length: 0)
        let fullRange = NSRange(location: 0, length: storage.length)
        guard let link = storage.attribute(
            .santtyFileLink,
            at: charIndex,
            longestEffectiveRange: &effectiveRange,
            in: fullRange
        ) as? MarkdownFileLink else {
            return nil
        }
        let chipRects = chipHighlightRects(for: effectiveRange)
        guard chipRects.contains(where: { $0.insetBy(dx: -4, dy: -4).contains(viewPoint) }) else {
            return nil
        }
        return (link, effectiveRange)
    }

    // MARK: - Custom Drawing (File-Link Chip Pill & Thematic Break Hairline)

    private func drawActiveFileLinkChip(in rect: CGRect) {
        guard let activeRange = activeFileLinkRange,
              NSMaxRange(activeRange) <= textStorage.length else {
            return
        }
        let chipRects = chipHighlightRects(for: activeRange)
        guard !chipRects.isEmpty, let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.saveGState()
        let fillColor = UIColor.white.withAlphaComponent(0.11)
        let strokeColor = UIColor.white.withAlphaComponent(0.14)
        for chipRect in chipRects where chipRect.intersects(rect) {
            let path = UIBezierPath(roundedRect: chipRect, cornerRadius: 5.5)
            fillColor.setFill()
            path.fill()
            path.lineWidth = 0.75
            strokeColor.setStroke()
            path.stroke()
        }
        ctx.restoreGState()
    }

    private func drawThematicBreaks(in rect: CGRect) {
        let storage = textStorage
        guard storage.length > 0 else { return }
        layoutManager.ensureLayout(for: textContainer)
        let origin = CGPoint(x: textContainerInset.left, y: textContainerInset.top)
        let containerWidth = max(0, textContainer.size.width > 0 ? textContainer.size.width : bounds.width - origin.x)
        guard containerWidth > 0, let ctx = UIGraphicsGetCurrentContext() else { return }

        let full = NSRange(location: 0, length: storage.length)
        var saved = false
        storage.enumerateAttribute(.santtyThematicBreak, in: full, options: []) { value, range, _ in
            guard let color = value as? UIColor, range.length > 0 else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard glyphRange.length > 0 else { return }
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
            let style = storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let leadingIndent = max(0, style?.firstLineHeadIndent ?? 0)
            let ruleWidth = max(0, containerWidth - leadingIndent)
            guard ruleWidth > 0 else { return }
            let ruleRect = CGRect(
                x: origin.x + leadingIndent,
                y: floor(origin.y + lineRect.midY),
                width: ruleWidth,
                height: 1.0 / UIScreen.main.scale
            )
            guard ruleRect.intersects(rect) else { return }
            if !saved {
                ctx.saveGState()
                saved = true
            }
            color.setFill()
            ctx.fill(ruleRect)
        }
        if saved {
            ctx.restoreGState()
        }
    }

    private func chipHighlightRects(for characterRange: NSRange) -> [CGRect] {
        let storage = textStorage
        guard characterRange.location != NSNotFound,
              characterRange.length > 0,
              NSMaxRange(characterRange) <= storage.length else {
            return []
        }
        layoutManager.ensureLayout(for: textContainer)
        let fullGlyphRange = layoutManager.glyphRange(forCharacterRange: characterRange, actualCharacterRange: nil)
        guard fullGlyphRange.length > 0 else { return [] }

        let chipFont = (storage.attribute(.font, at: characterRange.location, effectiveRange: nil) as? UIFont)
            ?? UIFont.systemFont(ofSize: 15, weight: .medium)
        let origin = CGPoint(x: textContainerInset.left, y: textContainerInset.top)
        var rects: [CGRect] = []

        layoutManager.enumerateLineFragments(forGlyphRange: fullGlyphRange) { lineRect, _, _, lineGlyphRange, _ in
            let intersection = NSIntersectionRange(lineGlyphRange, fullGlyphRange)
            guard intersection.length > 0 else { return }
            let glyphRect = self.layoutManager.boundingRect(forGlyphRange: intersection, in: self.textContainer)
            guard glyphRect.width > 0 else { return }

            let baselineOffsetInLine: CGFloat
            if let textGlyphIdx = (intersection.location..<NSMaxRange(intersection)).first(where: { glyphIdx in
                let charIdx = self.layoutManager.characterIndexForGlyph(at: glyphIdx)
                return charIdx < storage.length && storage.attribute(.attachment, at: charIdx, effectiveRange: nil) == nil
            }) {
                baselineOffsetInLine = self.layoutManager.location(forGlyphAt: textGlyphIdx).y
            } else {
                baselineOffsetInLine = max(chipFont.ascender, lineRect.height + chipFont.descender)
            }
            let baselineY = origin.y + lineRect.minY + baselineOffsetInLine
            let topAbove = MarkdownFileLinkChipMetrics.topAboveBaseline(for: chipFont)
            let bottomBelow = MarkdownFileLinkChipMetrics.bottomBelowBaseline(for: chipFont)
            let topY = max(0.5, baselineY - topAbove)
            let maxBottom = self.bounds.height > 0 ? self.bounds.height - 0.5 : .greatestFiniteMagnitude
            let bottomY = min(maxBottom, baselineY + bottomBelow)

            let startsAtChipStart = intersection.location == fullGlyphRange.location
            let endsAtChipEnd = NSMaxRange(intersection) == NSMaxRange(fullGlyphRange)
            let leftAdjust: CGFloat = startsAtChipStart ? MarkdownFileLinkChipMetrics.borderClearance : -3.0
            let rightAdjust: CGFloat = endsAtChipEnd ? -MarkdownFileLinkChipMetrics.borderClearance : 3.0

            let leftX = max(0.5, origin.x + glyphRect.minX + leftAdjust)
            let maxRight = self.bounds.width > 0 ? self.bounds.width - 0.5 : .greatestFiniteMagnitude
            let rightX = min(maxRight, origin.x + glyphRect.maxX + rightAdjust)
            let width = max(0, rightX - leftX)
            let height = max(0, bottomY - topY)
            if width > 0, height > 0 {
                rects.append(CGRect(x: leftX, y: topY, width: width, height: height))
            }
        }
        return rects
    }
}

struct MobileAttributedMarkdownTextView: UIViewRepresentable {
    let attributedText: NSAttributedString
    var onOpenFileLink: ((MarkdownFileLink) -> Void)?

    func makeUIView(context: Context) -> MobileMarkdownDisplayTextView {
        let view = MobileMarkdownDisplayTextView()
        view.attributedText = attributedText
        view.onOpenFileLink = onOpenFileLink
        return view
    }

    func updateUIView(_ uiView: MobileMarkdownDisplayTextView, context: Context) {
        uiView.onOpenFileLink = onOpenFileLink
        if !uiView.attributedText.isEqual(to: attributedText) {
            uiView.attributedText = attributedText
            uiView.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: MobileMarkdownDisplayTextView,
        context: Context
    ) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else {
            return nil
        }
        let measured = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: max(1, ceil(measured.height)))
    }
}

// MARK: - Prose View (Powered by Shared MarkdownAttributedRenderer)

struct MobileMarkdownProseView: View {
    let source: String
    var isFinal: Bool = true
    var baseFontSize: CGFloat = 15
    var onOpenFileLink: ((MarkdownFileLink) -> Void)?

    var body: some View {
        let attributed = MarkdownAttributedRenderer.shared.renderProse(
            source,
            baseFontSize: baseFontSize,
            scheme: .current,
            cacheable: isFinal
        )
        MobileAttributedMarkdownTextView(
            attributedText: attributed,
            onOpenFileLink: onOpenFileLink
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Syntax-Highlighted Code Block Card (Powered by Shared LightweightCodeHighlighter)

struct MobileMarkdownCodeBlockCardView: View {
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        let scheme = MarkdownColorScheme.current
        let highlighted = LightweightCodeHighlighter.highlight(
            code,
            language: language,
            fontSize: 13,
            scheme: scheme
        )
        let swiftAttributed = (try? AttributedString(highlighted, including: \.uiKit)) ?? AttributedString(code)

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text((language?.isEmpty == false ? language! : "code").lowercased())
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.2))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(copied ? .green : .secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(uiColor: scheme.codeCardHeaderBackground))

            Divider()

            ScrollView(.horizontal, showsIndicators: false) {
                Text(swiftAttributed)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(
            Color(uiColor: scheme.codeCardBackground),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(uiColor: scheme.codeCardBorder), lineWidth: 0.75)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - GFM Table Card (Powered by Shared MarkdownAttributedRenderer.renderTableCells)

struct MobileMarkdownTableCardView: View {
    let source: String
    var onOpenFileLink: ((MarkdownFileLink) -> Void)?
    @State private var copied = false

    var body: some View {
        if let matrix = MarkdownAttributedRenderer.shared.renderTableCells(
            source,
            baseFontSize: 14,
            scheme: .current
        ) {
            let scheme = MarkdownColorScheme.current
            VStack(alignment: .leading, spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        // Header row
                        HStack(alignment: .top, spacing: 16) {
                            ForEach(0..<matrix.columnCount, id: \.self) { col in
                                let cell = col < matrix.headers.count ? matrix.headers[col] : NSAttributedString()
                                let colW = columnWidth(for: col, in: matrix)
                                MobileAttributedMarkdownTextView(
                                    attributedText: cell,
                                    onOpenFileLink: onOpenFileLink
                                )
                                .frame(width: colW, alignment: .topLeading)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color(uiColor: scheme.tableHeaderBackground))

                        Rectangle()
                            .fill(Color(uiColor: scheme.tableHeaderDivider))
                            .frame(height: 0.75)

                        // Body rows
                        ForEach(Array(matrix.rows.enumerated()), id: \.offset) { rowIdx, row in
                            HStack(alignment: .top, spacing: 16) {
                                ForEach(0..<matrix.columnCount, id: \.self) { col in
                                    let cell = col < row.count ? row[col] : NSAttributedString()
                                    let colW = columnWidth(for: col, in: matrix)
                                    MobileAttributedMarkdownTextView(
                                        attributedText: cell,
                                        onOpenFileLink: onOpenFileLink
                                    )
                                    .frame(width: colW, alignment: .topLeading)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(rowIdx.isMultiple(of: 2) ? Color.clear : Color(uiColor: scheme.tableZebraBackground))

                            if rowIdx < matrix.rows.count - 1 {
                                Rectangle()
                                    .fill(Color(uiColor: scheme.tableGridBorder))
                                    .frame(height: 0.5)
                            }
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .background(
                Color(uiColor: scheme.tableCardBackground),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(uiColor: scheme.tableCardBorder), lineWidth: 0.75)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(alignment: .topTrailing) {
                Button {
                    UIPasteboard.general.string = source
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.2))
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(copied ? .green : .secondary)
                        .padding(6)
                        .background(
                            Color(uiColor: scheme.tableCopyButtonBackground),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color(uiColor: scheme.tableCopyButtonBorder), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .padding(6)
                .accessibilityLabel("Copy table")
            }
        } else {
            MobileMarkdownProseView(
                source: source,
                isFinal: false,
                onOpenFileLink: onOpenFileLink
            )
        }
    }

    private func columnWidth(for col: Int, in matrix: RenderedMarkdownTableCells) -> CGFloat {
        var naturalWidth: CGFloat = col < matrix.headers.count ? ceil(matrix.headers[col].size().width) : 0
        for row in matrix.rows where col < row.count {
            naturalWidth = max(naturalWidth, ceil(row[col].size().width))
        }
        let padded = naturalWidth + 8
        if matrix.columnCount <= 2 {
            return min(max(padded, 88), 158)
        }
        return min(max(padded, 84), 184)
    }
}

// MARK: - Remote File Preview Sheet (Tap File-Link Chip -> Read via santtyd)

struct MobileRemoteFilePreviewSheet: View {
    let hostController: HostConnectionController
    let workingDirectory: String
    let link: MarkdownFileLink

    @Environment(\.dismiss) private var dismiss
    @State private var fileContent: AgentWorkspaceFileContent?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var copied = false

    private var filename: String {
        let base = (link.filePath as NSString).lastPathComponent
        return base.isEmpty ? link.filePath : base
    }

    private var targetLineRange: ClosedRange<Int>? {
        guard let frag = link.fragment?.trimmingCharacters(in: .whitespacesAndNewlines),
              !frag.isEmpty else {
            return nil
        }
        let cleaned = frag.hasPrefix("L") || frag.hasPrefix("l") ? String(frag.dropFirst()) : frag
        let parts = cleaned.split(separator: "-", maxSplits: 1).map { token -> String in
            let s = String(token)
            return (s.hasPrefix("L") || s.hasPrefix("l")) ? String(s.dropFirst()) : s
        }
        guard let start = Int(parts[0]), start > 0 else { return nil }
        if parts.count == 2, let end = Int(parts[1]), end >= start {
            return start...end
        }
        return start...start
    }

    private var languageHint: String? {
        let ext = (link.filePath as NSString).pathExtension.lowercased()
        return ext.isEmpty ? nil : ext
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Loading \(filename)…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    ContentUnavailableView(
                        "Unable to Open File",
                        systemImage: "doc.questionmark",
                        description: Text(errorMessage)
                    )
                } else if let fileContent {
                    if fileContent.isBinary {
                        ContentUnavailableView(
                            "Binary File",
                            systemImage: "doc.zipper",
                            description: Text("\(fileContent.resolvedPath) (\(fileContent.byteCount) bytes)")
                        )
                    } else {
                        fileBodyView(fileContent)
                    }
                } else {
                    ContentUnavailableView(
                        "File Not Found",
                        systemImage: "doc.questionmark",
                        description: Text(link.filePath)
                    )
                }
            }
            .background(Color(.systemBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 6) {
                        Image(uiImage: PlatformFileIconBridge.iconImage(for: link.iconKind, pointSize: 16))
                            .resizable()
                            .frame(width: 16, height: 16)
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 4) {
                                Text(filename)
                                    .font(.headline)
                                    .lineLimit(1)
                                if let frag = link.fragment {
                                    Text("#\(frag)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(fileContent?.resolvedPath ?? link.filePath)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if let content = fileContent?.content, !content.isEmpty {
                        Button {
                            UIPasteboard.general.string = content
                            copied = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.2))
                                copied = false
                            }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        }
                        .accessibilityLabel("Copy file contents")
                    }
                }
            }
            .task {
                await loadFile()
            }
        }
    }

    @ViewBuilder
    private func fileBodyView(_ file: AgentWorkspaceFileContent) -> some View {
        let lines = file.content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let scheme = MarkdownColorScheme.current
        let highlightRange = targetLineRange

        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if file.truncated {
                        Text("Showing first \(file.byteCount) bytes (file truncated)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    ForEach(Array(lines.enumerated()), id: \.offset) { idx, lineText in
                        let lineNumber = idx + 1
                        let isHighlighted = highlightRange?.contains(lineNumber) == true
                        let highlighted = LightweightCodeHighlighter.highlight(
                            lineText.isEmpty ? " " : lineText,
                            language: languageHint,
                            fontSize: 12.5,
                            scheme: scheme
                        )
                        let attr = (try? AttributedString(highlighted, including: \.uiKit)) ?? AttributedString(lineText)
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(lineNumber)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(isHighlighted ? Color.accentColor : Color.secondary.opacity(0.65))
                                .frame(minWidth: 34, alignment: .trailing)
                            Text(attr)
                                .textSelection(.enabled)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 1.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(isHighlighted ? Color.accentColor.opacity(0.16) : Color.clear)
                        .id(lineNumber)
                    }
                }
                .padding(.vertical, 8)
            }
            .onAppear {
                if let start = highlightRange?.lowerBound {
                    DispatchQueue.main.async {
                        proxy.scrollTo(start, anchor: .center)
                    }
                }
            }
        }
    }

    private func loadFile() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        guard let client = hostController.client else {
            errorMessage = "Host is disconnected. Reconnect to preview \(link.filePath)."
            return
        }
        do {
            fileContent = try await client.readWorkspaceFile(
                workingDirectory: workingDirectory,
                path: link.filePath,
                maxBytes: 256 * 1024
            )
            if fileContent == nil {
                errorMessage = "File not found on host: \(link.filePath)"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
