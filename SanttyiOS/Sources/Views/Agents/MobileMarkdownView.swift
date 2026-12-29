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

// MARK: - Native Mermaid Diagram Card (Powered by Shared MermaidDiagramRenderer)

struct MobileMarkdownMermaidCardView: View {
    let language: String?
    let code: String
    let isFinal: Bool
    var onExpand: ((String) -> Void)?

    @State private var outcome: MermaidRenderOutcome?
    @State private var showCode = false
    @State private var copied = false

    private var renderScale: CGFloat {
        max(2.0, UIScreen.main.scale)
    }

    private var effectiveOutcome: MermaidRenderOutcome? {
        guard isFinal else { return nil }
        if let outcome { return outcome }
        return MermaidDiagramRenderer.shared.cachedOutcome(
            for: code,
            scheme: .current,
            scale: renderScale,
            transparentBackground: true
        )
    }

    private var renderedDiagram: RenderedMermaidDiagram? {
        effectiveOutcome?.renderedDiagram
    }

    private var fallbackReason: String? {
        effectiveOutcome?.fallbackReason
    }

    private var renderTaskID: String {
        "\(isFinal)|\(MarkdownColorScheme.currentID.rawValue)|\(code)"
    }

    var body: some View {
        let scheme = MarkdownColorScheme.current
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text((language?.isEmpty == false ? language! : "mermaid").lowercased())
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)

                    if !isFinal {
                        Text("streaming…")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else if fallbackReason != nil {
                        Text("source")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else if renderedDiagram == nil {
                        Text("rendering…")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer()

                if renderedDiagram != nil {
                    Button {
                        showCode.toggle()
                    } label: {
                        Text(showCode ? "Diagram" : "Code")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)

                    if let onExpand {
                        Button {
                            onExpand(code)
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Expand Mermaid diagram")
                    }
                }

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

            if isFinal, !showCode, let diagram = renderedDiagram {
                diagramBody(diagram)
            } else {
                sourceCodeBody(scheme: scheme)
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
        .task(id: renderTaskID) {
            guard isFinal else {
                outcome = nil
                return
            }
            if let cached = MermaidDiagramRenderer.shared.cachedOutcome(
                for: code,
                scheme: .current,
                scale: renderScale,
                transparentBackground: true
            ) {
                outcome = cached
                return
            }
            outcome = await MermaidDiagramRenderer.shared.render(
                source: code,
                scheme: .current,
                scale: renderScale,
                transparentBackground: true
            )
        }
    }

    @ViewBuilder
    private func diagramBody(_ diagram: RenderedMermaidDiagram) -> some View {
        let aspect = max(0.2, diagram.intrinsicSize.width / max(1, diagram.intrinsicSize.height))
        Image(uiImage: diagram.image)
            .resizable()
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: 420)
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
            .onTapGesture {
                onExpand?(code)
            }
            .contextMenu {
                if let onExpand {
                    Button {
                        onExpand(code)
                    } label: {
                        Label("Open Interactive Preview", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                }
                Button {
                    showCode = true
                } label: {
                    Label("View Source Code", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                Button {
                    copyRenderedPNG()
                } label: {
                    Label("Copy Image", systemImage: "photo")
                }
                Button {
                    if let svg = MermaidDiagramRenderer.shared.renderSVG(
                        source: code,
                        scheme: .current,
                        transparentBackground: false
                    ) {
                        UIPasteboard.general.string = svg
                    }
                } label: {
                    Label("Copy SVG", systemImage: "doc.text")
                }
                Button {
                    UIPasteboard.general.string = code
                } label: {
                    Label("Copy Mermaid Code", systemImage: "doc.on.doc")
                }
            }
    }

    @ViewBuilder
    private func sourceCodeBody(scheme: MarkdownColorScheme) -> some View {
        let highlighted = LightweightCodeHighlighter.highlight(
            code,
            language: language,
            fontSize: 13,
            scheme: scheme
        )
        let swiftAttributed = (try? AttributedString(highlighted, including: \.uiKit)) ?? AttributedString(code)
        ScrollView(.horizontal, showsIndicators: false) {
            Text(swiftAttributed)
                .lineSpacing(3)
                .textSelection(.enabled)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func copyRenderedPNG() {
        let rendered = MermaidDiagramRenderer.shared.renderSynchronously(
            source: code,
            scheme: .current,
            scale: 3.0,
            transparentBackground: false,
            cacheable: false
        )
        if case let .rendered(diagram) = rendered {
            UIPasteboard.general.image = diagram.image
        }
    }
}

// MARK: - Interactive Zoomable Media Previews (Pinch Zoom + Pan + Centered Fit)

struct MobileImagePreviewSheet: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss

    @State private var zoomScale: CGFloat = 1.0
    @State private var resetNonce = 0
    @State private var feedbackMessage: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            ZoomableImageCanvasView(
                image: image,
                zoomScale: $zoomScale,
                resetNonce: resetNonce
            )
            .ignoresSafeArea()

            VStack {
                HStack(spacing: 8) {
                    Button {
                        resetNonce += 1
                    } label: {
                        Text("\(Int((zoomScale * 100).rounded()))%")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        UIPasteboard.general.image = image
                        showFeedback("Image Copied")
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy image")

                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close image preview")
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                if let feedbackMessage {
                    Text(feedbackMessage)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 20)
                        .transition(.opacity)
                }
            }
        }
    }

    private func showFeedback(_ message: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            feedbackMessage = message
        }
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            withAnimation(.easeInOut(duration: 0.2)) {
                feedbackMessage = nil
            }
        }
    }
}

struct MobileMermaidPreviewSheet: View {
    let source: String
    @Environment(\.dismiss) private var dismiss

    @State private var renderedDiagram: RenderedMermaidDiagram?
    @State private var zoomScale: CGFloat = 1.0
    @State private var resetNonce = 0
    @State private var feedbackMessage: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let diagram = renderedDiagram {
                ZoomableImageCanvasView(
                    image: diagram.image,
                    zoomScale: $zoomScale,
                    resetNonce: resetNonce
                )
                .ignoresSafeArea()
            } else {
                ProgressView()
                    .tint(.white)
            }

            VStack {
                HStack(spacing: 8) {
                    Button {
                        resetNonce += 1
                    } label: {
                        Text("\(Int((zoomScale * 100).rounded()))%")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Menu {
                        Button {
                            if let image = renderedDiagram?.image {
                                UIPasteboard.general.image = image
                                showFeedback("Image Copied")
                            }
                        } label: {
                            Label("Copy Image", systemImage: "photo")
                        }
                        Button {
                            if let svg = MermaidDiagramRenderer.shared.renderSVG(
                                source: source,
                                scheme: .current,
                                transparentBackground: false
                            ) {
                                UIPasteboard.general.string = svg
                                showFeedback("SVG Copied")
                            }
                        } label: {
                            Label("Copy SVG", systemImage: "doc.text")
                        }
                        Button {
                            UIPasteboard.general.string = source
                            showFeedback("Code Copied")
                        } label: {
                            Label("Copy Mermaid Code", systemImage: "doc.on.doc")
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close diagram preview")
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                if let feedbackMessage {
                    Text(feedbackMessage)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 20)
                        .transition(.opacity)
                }
            }
        }
        .task(id: source) {
            let outcome = await MermaidDiagramRenderer.shared.render(
                source: source,
                scheme: .current,
                scale: max(3.0, UIScreen.main.scale),
                transparentBackground: false
            )
            if case let .rendered(diagram) = outcome {
                renderedDiagram = diagram
            }
        }
    }

    private func showFeedback(_ message: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            feedbackMessage = message
        }
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            withAnimation(.easeInOut(duration: 0.2)) {
                feedbackMessage = nil
            }
        }
    }
}

/// Layout-aware `UIScrollView` that fits and centers its image whenever bounds or safe area change,
/// keeping the image centered on initial presentation (before any SwiftUI `updateUIView` retry),
/// across orientation changes, and during pinch/double-tap zoom.
@MainActor
final class ZoomableImageScrollView: UIScrollView, UIScrollViewDelegate {
    let imageView: UIImageView
    var onZoomScaleChange: ((CGFloat) -> Void)?

    private var lastLaidOutBoundsSize: CGSize = .zero
    private var lastLaidOutSafeAreaInsets: UIEdgeInsets = .zero
    private var hasCompletedInitialLayout = false

    init(image: UIImage) {
        self.imageView = UIImageView(image: image)
        super.init(frame: .zero)

        backgroundColor = .clear
        delegate = self
        minimumZoomScale = 0.5
        maximumZoomScale = 6.0
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        bouncesZoom = true
        alwaysBounceVertical = true
        alwaysBounceHorizontal = true
        contentInsetAdjustmentBehavior = .never

        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var effectiveSafeAreaInsets: UIEdgeInsets {
        let local = safeAreaInsets
        if local != .zero {
            return local
        }
        return window?.safeAreaInsets ?? .zero
    }

    func setImage(_ newImage: UIImage) {
        guard imageView.image !== newImage else { return }
        imageView.image = newImage
        hasCompletedInitialLayout = false
        if bounds.width > 1, bounds.height > 1 {
            layoutImageToFit(resetZoom: true)
        } else {
            setNeedsLayout()
        }
    }

    func resetZoom(animated: Bool) {
        guard bounds.width > 1, bounds.height > 1 else { return }
        if !hasCompletedInitialLayout {
            layoutImageToFit(resetZoom: true)
            return
        }
        if abs(zoomScale - 1.0) > 0.001 {
            setZoomScale(1.0, animated: animated)
            if !animated {
                updateCenteringInsets(resetOffset: true)
                onZoomScaleChange?(1.0)
            }
        } else {
            let insets = centeringInsets(for: imageView.frame.size)
            if contentInset != insets {
                contentInset = insets
            }
            setContentOffset(CGPoint(x: -insets.left, y: -insets.top), animated: animated)
            onZoomScaleChange?(1.0)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            setNeedsLayout()
        }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 1, bounds.height > 1 else { return }

        let currentSafeArea = effectiveSafeAreaInsets
        let boundsChanged = lastLaidOutBoundsSize != bounds.size
        let safeAreaChanged = lastLaidOutSafeAreaInsets != currentSafeArea
        if !hasCompletedInitialLayout || boundsChanged || safeAreaChanged {
            let shouldResetZoom = !hasCompletedInitialLayout || abs(zoomScale - 1.0) < 0.01
            layoutImageToFit(resetZoom: shouldResetZoom)
        }
    }

    func layoutImageToFit(resetZoom: Bool) {
        guard let image = imageView.image, bounds.width > 1, bounds.height > 1 else { return }
        let currentSafeArea = effectiveSafeAreaInsets
        lastLaidOutBoundsSize = bounds.size
        lastLaidOutSafeAreaInsets = currentSafeArea
        hasCompletedInitialLayout = true

        let targetScale = resetZoom ? 1.0 : zoomScale
        // Reset zoomScale to 1.0 before updating imageView.frame so imageView.transform is identity.
        if zoomScale != 1.0 {
            zoomScale = 1.0
        }

        let horizontalClearance = max(currentSafeArea.left, currentSafeArea.right) + 16
        let verticalClearance = max(currentSafeArea.top + 56, currentSafeArea.bottom + 24, 60)
        let insetW = max(40, bounds.width - horizontalClearance * 2)
        let insetH = max(40, bounds.height - verticalClearance * 2)
        let imgSize = image.size
        let fitScale = min(insetW / max(1, imgSize.width), insetH / max(1, imgSize.height))
        let baseSize = CGSize(
            width: max(40, floor(imgSize.width * fitScale)),
            height: max(40, floor(imgSize.height * fitScale))
        )

        imageView.frame = CGRect(origin: .zero, size: baseSize)
        contentSize = baseSize

        let clampedTarget = min(maximumZoomScale, max(minimumZoomScale, targetScale))
        if abs(clampedTarget - 1.0) > 0.001 {
            zoomScale = clampedTarget
        }
        updateCenteringInsets(resetOffset: abs(clampedTarget - 1.0) < 0.01)
        onZoomScaleChange?(zoomScale)
    }

    /// Visible frame of `imageView` in this scroll view's viewport coordinate space (0...bounds.size).
    var visibleImageFrameInViewport: CGRect {
        CGRect(
            x: imageView.frame.origin.x - contentOffset.x,
            y: imageView.frame.origin.y - contentOffset.y,
            width: imageView.frame.width,
            height: imageView.frame.height
        )
    }

    private func centeringInsets(for contentFrameSize: CGSize) -> UIEdgeInsets {
        let boundsSize = bounds.size
        let horizontalInset = max(0, (boundsSize.width - contentFrameSize.width) * 0.5)
        let verticalInset = max(0, (boundsSize.height - contentFrameSize.height) * 0.5)
        return UIEdgeInsets(
            top: verticalInset,
            left: horizontalInset,
            bottom: verticalInset,
            right: horizontalInset
        )
    }

    private func updateCenteringInsets(resetOffset: Bool) {
        let targetInsets = centeringInsets(for: imageView.frame.size)
        if contentInset != targetInsets {
            contentInset = targetInsets
        }
        if resetOffset {
            let centeredOffset = CGPoint(x: -targetInsets.left, y: -targetInsets.top)
            if contentOffset != centeredOffset {
                contentOffset = centeredOffset
            }
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateCenteringInsets(resetOffset: false)
        onZoomScaleChange?(scrollView.zoomScale)
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        updateCenteringInsets(resetOffset: false)
        onZoomScaleChange?(scale)
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        if abs(zoomScale - 1.0) > 0.05 {
            resetZoom(animated: true)
        } else {
            let point = recognizer.location(in: imageView)
            let targetScale: CGFloat = 2.5
            let width = bounds.width / targetScale
            let height = bounds.height / targetScale
            let zoomRect = CGRect(
                x: point.x - width * 0.5,
                y: point.y - height * 0.5,
                width: width,
                height: height
            )
            zoom(to: zoomRect, animated: true)
        }
    }
}

private struct ZoomableImageCanvasView: UIViewRepresentable {
    let image: UIImage
    @Binding var zoomScale: CGFloat
    let resetNonce: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(zoomScale: $zoomScale, initialResetNonce: resetNonce)
    }

    func makeUIView(context: Context) -> ZoomableImageScrollView {
        let scrollView = ZoomableImageScrollView(image: image)
        scrollView.onZoomScaleChange = { [weak coordinator = context.coordinator] nextScale in
            coordinator?.publishZoomScale(nextScale)
        }
        return scrollView
    }

    func updateUIView(_ scrollView: ZoomableImageScrollView, context: Context) {
        scrollView.setImage(image)
        if context.coordinator.lastResetNonce != resetNonce {
            context.coordinator.lastResetNonce = resetNonce
            scrollView.resetZoom(animated: true)
        }
    }

    @MainActor
    final class Coordinator {
        @Binding var zoomScale: CGFloat
        var lastResetNonce: Int
        private var lastReportedZoomScale: CGFloat = 1.0

        init(zoomScale: Binding<CGFloat>, initialResetNonce: Int) {
            _zoomScale = zoomScale
            self.lastResetNonce = initialResetNonce
        }

        func publishZoomScale(_ scale: CGFloat) {
            let rounded = (scale * 1000).rounded() / 1000
            guard abs(lastReportedZoomScale - rounded) > 0.001 else { return }
            lastReportedZoomScale = rounded
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if abs(self.zoomScale - rounded) > 0.001 {
                    self.zoomScale = rounded
                }
            }
        }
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
                workingDirectory: link.sandboxRoot ?? workingDirectory,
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
