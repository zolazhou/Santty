import AppKit

@MainActor
final class MarkdownPreviewPanel: PreviewPanel, NSTextViewDelegate {
    static let preferenceKey = "fileLinks.previewMarkdown"
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true
    }

    private var openNormally: (() -> Void)?

    init(
        title: String, source: String, in parent: NSWindow?,
        agentHost: AgentSessionHostView? = nil,
        onOpenFileLink: @escaping (MarkdownFileLink) -> Void,
        openNormally: @escaping () -> Void
    ) {
        self.openNormally = openNormally
        super.init(title: title, kind: .markdown)

        let button = NSButton(title: "Open Normally", target: self, action: #selector(openOriginal))
        button.image = NSImage(systemSymbolName: "arrow.up.forward.square", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.toolTip = "Open this file as if Markdown preview were off"

        let scroll = NSScrollView(frame: Self.defaultFrame)
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        setContent(scroll, actions: [button])
        let text = MarkdownPreviewTextView()
        text.frame = scroll.contentView.bounds
        text.autoresizingMask = [.width]
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainerInset = NSSize(width: 28, height: 10)
        text.textContainer?.widthTracksTextView = true
        text.onOpenFileLink = onOpenFileLink
        text.delegate = self
        scroll.documentView = text
        text.source = source
        text.applyTypography(agentHost?.typography ?? NativeAgentFontSettings.currentTypography())
        agentHost?.markdownPreviewTextView = text

        show(in: parent, firstResponder: text)
    }

    // File links use the originating workspace's handler, including for remote documents.
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let target = link as? URL, let url = NativeTerminalLink.url(target.absoluteString) {
            NSWorkspace.shared.open(url)
        }
        return true
    }

    @objc private func openOriginal() {
        let action = openNormally
        close()
        action?()
    }

    override func close() {
        super.close()
        contentView = nil
        openNormally = nil
    }
}

final class MarkdownPreviewTextView: SelectableDisplayTextView {
    var source = ""

    func applyTypography(_ typography: AgentPaneTypography) {
        setAttributedContent(MarkdownAttributedRenderer.shared.renderProse(
            source, baseFontSize: (typography.resetBaseFontSize + 2) * typography.zoomScale,
            bodyFontFamily: typography.bodyFontFamily,
            codeFontFamily: typography.codeFontFamily,
            cacheable: false
        ))
    }

    override func draw(_ dirtyRect: NSRect) {
        // TextKit can skip entire table rows for narrow scroll updates. AppKit still clips to the dirty region.
        super.draw(dirtyRect.union(visibleRect))
    }
}
