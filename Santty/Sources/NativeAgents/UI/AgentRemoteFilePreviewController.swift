import AppKit
import Foundation

@MainActor
private final class AgentRemoteFilePreviewPanel: NSPanel {
    var onKeyDown: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentView: NSView, initialSize: NSSize) {
        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.contentView = contentView
        minSize = NSSize(width: 560, height: 360)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .ignoresCycle]
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        toolbarStyle = .unified
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKeyDown?(event) == true {
            return
        }
        super.sendEvent(event)
    }
}

@MainActor
private final class AgentRemoteFilePreviewHeaderView: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
}

/// Floating read-only code preview panel used when clicking a file link on a remote
/// workspace and no running Neovim instance is available on the remote host.
@MainActor
final class AgentRemoteFilePreviewController: NSObject, NSWindowDelegate {
    private let remoteName: String
    private let requestedPath: String
    private let targetLine: Int?
    private let typography: AgentPaneTypography
    private weak var previousFirstResponder: NSResponder?
    private let onClose: () -> Void

    private var panel: AgentRemoteFilePreviewPanel?
    private let rootView = AgentRemoteFilePreviewRootView()
    private let headerView = AgentRemoteFilePreviewHeaderView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let statusBannerLabel = NSTextField(labelWithString: "")
    private let copyPathButton = NSButton(title: "Copy Path", target: nil, action: nil)
    private let closeButton = NSButton(title: "Close", target: nil, action: nil)
    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private var resolvedPath: String
    private var didFinishClose = false

    init(
        remoteName: String,
        path: String,
        targetLine: Int?,
        typography: AgentPaneTypography,
        previousFirstResponder: NSResponder?,
        onClose: @escaping () -> Void
    ) {
        self.remoteName = remoteName
        self.requestedPath = path
        self.resolvedPath = path
        self.targetLine = targetLine
        self.typography = typography
        self.previousFirstResponder = previousFirstResponder
        self.onClose = onClose
        super.init()
        configureViews()
    }

    func show(in parentWindow: NSWindow?) {
        let initialSize = NSSize(width: 820, height: 600)
        let panel = AgentRemoteFilePreviewPanel(contentView: rootView, initialSize: initialSize)
        panel.delegate = self
        panel.onKeyDown = { [weak self] event in
            if event.keyCode == 53 { // Esc
                self?.close()
                return true
            }
            return false
        }
        self.panel = panel

        if let parentWindow {
            let parentFrame = parentWindow.frame
            let origin = NSPoint(
                x: floor(parentFrame.midX - initialSize.width / 2),
                y: floor(parentFrame.midY - initialSize.height / 2)
            )
            panel.setFrameOrigin(origin)
        } else {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(textView)
    }

    func display(file: AgentWorkspaceFileContent) {
        resolvedPath = file.resolvedPath
        let fileName = (file.resolvedPath as NSString).lastPathComponent
        titleLabel.stringValue = targetLine.map { "\(fileName):\($0)" } ?? fileName
        subtitleLabel.stringValue = "\(remoteName) · \(file.resolvedPath)"
        iconView.image = AgentFileIconRenderer.image(
            for: AgentFileIconKind.resolve(for: file.resolvedPath),
            pointSize: 16
        )

        if file.isBinary {
            statusBannerLabel.stringValue = "Binary file (\(ByteCountFormatter.string(fromByteCount: Int64(file.byteCount), countStyle: .file))) — preview unavailable."
            statusBannerLabel.isHidden = false
            textView.string = ""
            rootView.needsLayout = true
            return
        }

        if file.truncated {
            let total = ByteCountFormatter.string(fromByteCount: Int64(file.byteCount), countStyle: .file)
            statusBannerLabel.stringValue = "Read-only preview truncated to first 256 KB (total \(total))."
            statusBannerLabel.isHidden = false
        } else {
            statusBannerLabel.stringValue = ""
            statusBannerLabel.isHidden = true
        }

        let language = Self.languageHint(for: file.resolvedPath)
        let attributed = Self.buildNumberedHighlightedText(
            content: file.content,
            language: language,
            targetLine: targetLine,
            typography: typography
        )
        textView.textStorage?.setAttributedString(attributed.text)
        rootView.needsLayout = true

        if let highlightRange = attributed.targetLineRange {
            textView.scrollRangeToVisible(highlightRange)
        }
    }

    func displayError(_ message: String) {
        statusBannerLabel.stringValue = message
        statusBannerLabel.isHidden = false
        textView.string = ""
        rootView.needsLayout = true
    }

    func close() {
        guard !didFinishClose else { return }
        didFinishClose = true
        let targetResponder = previousFirstResponder
        let closingPanel = panel
        panel = nil
        closingPanel?.delegate = nil
        closingPanel?.orderOut(nil)
        closingPanel?.close()
        if let view = targetResponder as? NSView, let win = view.window {
            win.makeFirstResponder(view)
        }
        onClose()
    }

    func windowWillClose(_ notification: Notification) {
        close()
    }

    // MARK: - Setup

    private func configureViews() {
        rootView.onLayout = { [weak self] in self?.layoutSubviews() }

        let fileName = (requestedPath as NSString).lastPathComponent
        iconView.image = AgentFileIconRenderer.image(
            for: AgentFileIconKind.resolve(for: requestedPath),
            pointSize: 16
        )
        iconView.imageScaling = .scaleProportionallyDown

        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = ListPaneStyle.primaryTextColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.stringValue = targetLine.map { "\(fileName):\($0)" } ?? fileName

        subtitleLabel.font = NSFont.systemFont(ofSize: 11)
        subtitleLabel.textColor = ListPaneStyle.secondaryTextColor
        subtitleLabel.lineBreakMode = .byTruncatingHead
        subtitleLabel.stringValue = "\(remoteName) · \(requestedPath)"

        statusBannerLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        statusBannerLabel.textColor = .systemOrange
        statusBannerLabel.lineBreakMode = .byTruncatingTail
        statusBannerLabel.stringValue = "Loading from \(remoteName)…"
        statusBannerLabel.isHidden = false

        copyPathButton.bezelStyle = .rounded
        copyPathButton.controlSize = .small
        copyPathButton.target = self
        copyPathButton.action = #selector(copyPathPressed)

        closeButton.bezelStyle = .rounded
        closeButton.controlSize = .small
        closeButton.target = self
        closeButton.action = #selector(closePressed)

        headerView.addSubview(iconView)
        headerView.addSubview(titleLabel)
        headerView.addSubview(subtitleLabel)
        headerView.addSubview(copyPathButton)
        headerView.addSubview(closeButton)

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = true
        textView.textContainerInset = NSSize(width: 12, height: 10)
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scrollView.documentView = textView

        rootView.addSubview(headerView)
        rootView.addSubview(statusBannerLabel)
        rootView.addSubview(scrollView)
    }

    private func layoutSubviews() {
        let bounds = rootView.bounds
        let headerHeight: CGFloat = 52
        headerView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: headerHeight)

        let closeSize = closeButton.fittingSize
        let copySize = copyPathButton.fittingSize
        let buttonY = floor((headerHeight - closeSize.height) / 2)
        closeButton.frame = NSRect(x: bounds.width - closeSize.width - 14, y: buttonY, width: closeSize.width, height: closeSize.height)
        copyPathButton.frame = NSRect(x: closeButton.frame.minX - copySize.width - 8, y: buttonY, width: copySize.width, height: copySize.height)

        iconView.frame = NSRect(x: 16, y: 18, width: 16, height: 16)
        let textX: CGFloat = 40
        let textW = max(80, copyPathButton.frame.minX - textX - 12)
        titleLabel.frame = NSRect(x: textX, y: 10, width: textW, height: 17)
        subtitleLabel.frame = NSRect(x: textX, y: 28, width: textW, height: 15)

        var contentY = headerHeight + 1
        if !statusBannerLabel.isHidden {
            statusBannerLabel.frame = NSRect(x: 16, y: contentY + 6, width: max(0, bounds.width - 32), height: 16)
            contentY += 28
        }
        scrollView.frame = NSRect(x: 0, y: contentY, width: bounds.width, height: max(0, bounds.height - contentY))
    }

    @objc private func copyPathPressed() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(resolvedPath, forType: .string)
    }

    @objc private func closePressed() {
        close()
    }

    // MARK: - Highlighting

    private static func languageHint(for path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        return ext.isEmpty ? nil : ext
    }

    private static func buildNumberedHighlightedText(
        content: String,
        language: String?,
        targetLine: Int?,
        typography: AgentPaneTypography
    ) -> (text: NSAttributedString, targetLineRange: NSRange?) {
        let scheme = MarkdownColorScheme.current
        let fontSize = max(11, typography.toolDetailMonoFontSize)
        let monoFont = NativeAgentFontResolver.codeFont(family: typography.codeFontFamily, size: fontSize, weight: .regular)
        let gutterAttrs: [NSAttributedString.Key: Any] = [
            .font: monoFont,
            .foregroundColor: ListPaneStyle.tertiaryTextColor,
        ]
        let highlightBg = NSColor.systemBlue.withAlphaComponent(0.18)

        let lines = content.components(separatedBy: "\n")
        let digits = max(3, String(lines.count).count)
        let highlightedFull = LightweightCodeHighlighter.highlight(
            content,
            language: language,
            fontSize: fontSize,
            fontFamily: typography.codeFontFamily,
            scheme: scheme
        )
        let fullNS = highlightedFull.string as NSString

        let output = NSMutableAttributedString()
        var targetRange: NSRange?
        var scanLocation = 0

        for (index, lineText) in lines.enumerated() {
            let lineNum = index + 1
            let numStr = String(format: "%\(digits)d  ", lineNum)
            let lineStartOut = output.length
            output.append(NSAttributedString(string: numStr, attributes: gutterAttrs))

            let lineLenUTF16 = (lineText as NSString).length
            if scanLocation + lineLenUTF16 <= fullNS.length {
                output.append(highlightedFull.attributedSubstring(from: NSRange(location: scanLocation, length: lineLenUTF16)))
            } else {
                output.append(NSAttributedString(string: lineText, attributes: [
                    .font: monoFont,
                    .foregroundColor: scheme.codeBase,
                ]))
            }
            scanLocation += lineLenUTF16 + 1 // +1 for "\n"

            if index + 1 < lines.count {
                output.append(NSAttributedString(string: "\n", attributes: gutterAttrs))
            }
            if targetLine == lineNum {
                let range = NSRange(location: lineStartOut, length: output.length - lineStartOut)
                output.addAttribute(.backgroundColor, value: highlightBg, range: range)
                targetRange = range
            }
        }
        return (output, targetRange)
    }
}

@MainActor
private final class AgentRemoteFilePreviewRootView: NSView {
    var onLayout: (() -> Void)?
    private let dividerLayer = CALayer()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.addSublayer(dividerLayer)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        dividerLayer.frame = CGRect(x: 0, y: 52, width: bounds.width, height: 1)
        onLayout?()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
            dividerLayer.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }
    }
}
