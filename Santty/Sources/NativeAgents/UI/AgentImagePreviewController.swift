import AppKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Inline Image Path Extraction

enum AgentUserImageExtractor {
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "tiff", "tif", "bmp", "avif",
    ]

    /// Extracts `@"/path/to/image.png"` or `@path/to/image.png` tokens from user text
    /// when they resolve to an existing image file on disk.
    static func extract(
        from text: String,
        workingDirectory: String? = nil,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> (cleanedText: String, imagePaths: [String]) {
        guard text.contains("@") else { return (text, []) }

        // Matches either @"quoted path" or @non-whitespace-path (not preceded by an identifier character like email)
        let pattern = #"(?:(?<=^)|(?<=[\s(\[]))@(?:"([^"\r\n]+)"|([^\s,\)\]]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return (text, [])
        }

        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = regex.matches(in: text, range: fullRange)
        guard !matches.isEmpty else { return (text, []) }

        var extractedPaths: [String] = []
        var seenPaths = Set<String>()
        var rangesToRemove: [NSRange] = []

        for match in matches {
            let quotedRange = match.range(at: 1)
            let bareRange = match.range(at: 2)
            let rawPath: String
            if quotedRange.location != NSNotFound {
                rawPath = nsText.substring(with: quotedRange)
            } else if bareRange.location != NSNotFound {
                rawPath = nsText.substring(with: bareRange)
            } else {
                continue
            }

            guard let resolvedPath = resolveImagePath(rawPath, workingDirectory: workingDirectory, fileExists: fileExists) else {
                continue
            }
            rangesToRemove.append(match.range)
            if seenPaths.insert(resolvedPath).inserted {
                extractedPaths.append(resolvedPath)
            }
        }

        guard !rangesToRemove.isEmpty else { return (text, []) }

        let mutable = NSMutableString(string: text)
        for range in rangesToRemove.reversed() {
            mutable.replaceCharacters(in: range, with: "")
        }

        // Clean up empty lines / redundant spaces left behind by stripped @mentions
        let lines = (mutable as String)
            .components(separatedBy: .newlines)
            .map { line -> String in
                line.replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }
        let cleaned = lines
            .drop(while: \.isEmpty)
            .reversed()
            .drop(while: \.isEmpty)
            .reversed()
            .joined(separator: "\n")

        return (cleaned, extractedPaths)
    }

    static func isImageFilePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        if imageExtensions.contains(ext) {
            return true
        }
        if !ext.isEmpty, let type = UTType(filenameExtension: ext), type.conforms(to: .image) {
            return true
        }
        return false
    }

    private static func resolveImagePath(
        _ rawPath: String,
        workingDirectory: String?,
        fileExists: (String) -> Bool
    ) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isImageFilePath(trimmed) else { return nil }

        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
            return fileExists(standardized) ? standardized : nil
        }

        if let workingDirectory, !workingDirectory.isEmpty {
            let candidate = URL(fileURLWithPath: workingDirectory)
                .appendingPathComponent(expanded)
                .standardizedFileURL
                .path
            if fileExists(candidate) {
                return candidate
            }
        }

        return nil
    }
}

// MARK: - Thumbnail Image Cache

@MainActor
final class AgentImageThumbnailCache {
    static let shared = AgentImageThumbnailCache()

    private final class Box {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private let cache = NSCache<NSString, Box>()

    private init() {
        cache.countLimit = 128
    }

    func thumbnail(for path: String, maxPixelSize: Int = 320) -> CGImage? {
        let key = "\(path)#\(maxPixelSize)" as NSString
        if let hit = cache.object(forKey: key) {
            return hit.image
        }
        let url = URL(fileURLWithPath: path)
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                cache.setObject(Box(cgImage), forKey: key)
                return cgImage
            }
        }
        if let nsImage = NSImage(contentsOf: url),
           let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            cache.setObject(Box(cgImage), forKey: key)
            return cgImage
        }
        return nil
    }
}

// MARK: - Full-Size Image Lightbox Previewer (Esc / Click Backdrop to Close)

@MainActor
private final class AgentImageLightboxPanel: NSPanel {
    var onDismissRequested: (() -> Void)?
    var onStepImage: ((Int) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onDismissRequested?()
    }

    override func keyDown(with event: NSEvent) {
        if handleLightboxKeyEvent(event) {
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleLightboxKeyEvent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func handleLightboxKeyEvent(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad])

        if event.keyCode == 53 { // Escape
            onDismissRequested?()
            return true
        }
        if mods.isEmpty, event.charactersIgnoringModifiers == " " {
            onDismissRequested?()
            return true
        }
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            onDismissRequested?()
            return true
        }
        if mods.isEmpty, event.keyCode == 123 { // Left arrow
            onStepImage?(-1)
            return true
        }
        if mods.isEmpty, event.keyCode == 124 { // Right arrow
            onStepImage?(1)
            return true
        }
        return false
    }
}

@MainActor
private final class AgentImageLightboxView: NSView {
    private let backdropView = NSView()
    private let sidebar = NSScrollView()
    private let strip = FlippedContainerView()
    private var thumbnails: [AgentImageThumbnailTile] = []
    private var pendingSelection: Int?
    private let imageFrameView = NSView()
    private let imageView = NSImageView()
    private let closeButton = NSButton(title: "", target: nil, action: nil)
    private let prevButton = NSButton(title: "", target: nil, action: nil)
    private let nextButton = NSButton(title: "", target: nil, action: nil)
    private let captionPill = NSView()
    private let captionLabel = NSTextField(labelWithString: "")

    private var currentImageSize: NSSize = .zero
    private var showNavigation = false

    var onDismiss: (() -> Void)?
    var onStep: ((Int) -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        backdropView.wantsLayer = true
        addSubview(backdropView)

        imageFrameView.wantsLayer = true
        imageFrameView.layer?.cornerRadius = 10
        imageFrameView.layer?.masksToBounds = true
        addSubview(imageFrameView)

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.unregisterDraggedTypes()
        imageFrameView.addSubview(imageView)

        configureCircularButton(closeButton, symbolName: "xmark", accessibility: "Close preview", action: #selector(closeTapped))
        addSubview(closeButton)

        configureCircularButton(prevButton, symbolName: "chevron.left", accessibility: "Previous image", action: #selector(prevTapped))
        addSubview(prevButton)

        configureCircularButton(nextButton, symbolName: "chevron.right", accessibility: "Next image", action: #selector(nextTapped))
        addSubview(nextButton)

        captionPill.wantsLayer = true
        captionPill.layer?.cornerRadius = 12
        addSubview(captionPill)

        captionLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        captionLabel.alignment = .center
        captionLabel.lineBreakMode = .byTruncatingMiddle
        captionPill.addSubview(captionLabel)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureCircularButton(
        _ button: NSButton,
        symbolName: String,
        accessibility: String,
        action: Selector
    ) {
        button.isBordered = false
        button.refusesFirstResponder = true
        button.wantsLayer = true
        button.layer?.cornerRadius = 16
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibility)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = NSColor.white.withAlphaComponent(0.9)
        button.target = self
        button.action = action
    }

    func configureSidebar(paths: [String], captions: [String: String], onSelect: @escaping (Int) -> Void) {
        sidebar.hasVerticalScroller = true
        sidebar.scrollerStyle = .overlay
        sidebar.drawsBackground = false
        sidebar.documentView = strip
        addSubview(sidebar)
        for (index, path) in paths.enumerated() {
            let tile = AgentImageThumbnailTile()
            tile.configure(imagePath: path, caption: captions[path])
            tile.onTap = { onSelect(index) }
            strip.addSubview(tile)
            thumbnails.append(tile)
        }
    }

    func display(imagePath: String, index: Int, totalCount: Int) {
        for (i, tile) in thumbnails.enumerated() {
            tile.isSelected = i == index
            tile.setAccessibilitySelected(tile.isSelected)
        }
        pendingSelection = index
        let url = URL(fileURLWithPath: imagePath)
        let loaded = NSImage(contentsOf: url)
        imageView.image = loaded
        currentImageSize = Self.pixelPreferredSize(for: loaded, url: url)

        let filename = url.lastPathComponent
        if totalCount > 1 {
            captionLabel.stringValue = "\(filename)  ·  \(index + 1) / \(totalCount)  ·  Esc"
        } else {
            captionLabel.stringValue = "\(filename)  ·  Esc"
        }

        showNavigation = totalCount > 1
        prevButton.isHidden = !showNavigation
        nextButton.isHidden = !showNavigation
        needsLayout = true
    }

    private static func pixelPreferredSize(for image: NSImage?, url: URL) -> NSSize {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
           let height = props[kCGImagePropertyPixelHeight] as? CGFloat,
           width > 0, height > 0 {
            let scale = NSScreen.main?.backingScaleFactor ?? 2.0
            return NSSize(width: width / scale, height: height / scale)
        }
        if let size = image?.size, size.width > 0, size.height > 0 {
            return size
        }
        return NSSize(width: 480, height: 360)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if !imageFrameView.frame.contains(pt)
            && !sidebar.frame.contains(pt)
            && !closeButton.frame.contains(pt)
            && (!showNavigation || (!prevButton.frame.contains(pt) && !nextButton.frame.contains(pt))) {
            onDismiss?()
            return
        }
        super.mouseDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }

    override func keyDown(with event: NSEvent) {
        if let panel = window as? AgentImageLightboxPanel, panel.handleLightboxKeyEvent(event) {
            return
        }
        super.keyDown(with: event)
    }

    @objc private func closeTapped() { onDismiss?() }
    @objc private func prevTapped() { onStep?(-1) }
    @objc private func nextTapped() { onStep?(1) }

    override func layout() {
        super.layout()
        backdropView.frame = bounds
        let sidebarWidth = thumbnails.isEmpty ? 0 : min(168, floor(bounds.width * 0.24))
        if !thumbnails.isEmpty {
            sidebar.frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: bounds.height)
            let width = max(1, sidebarWidth - 24)
            let height = AgentImageThumbnailTile.heightWithCaption(width: width)
            let stride = height + 10
            strip.frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: CGFloat(thumbnails.count) * stride + 18)
            for (index, tile) in thumbnails.enumerated() {
                tile.frame = NSRect(x: 12, y: 14 + CGFloat(index) * stride, width: width, height: height)
            }
            if let index = pendingSelection {
                strip.scrollToVisible(thumbnails[index].frame.insetBy(dx: 0, dy: -6))
                pendingSelection = nil
            }
        }
        let previewWidth = bounds.width - sidebarWidth

        let closeSize: CGFloat = 32
        closeButton.frame = NSRect(x: bounds.width - closeSize - 18, y: 18, width: closeSize, height: closeSize)

        let navSize: CGFloat = 34
        prevButton.layer?.cornerRadius = navSize / 2
        nextButton.layer?.cornerRadius = navSize / 2
        prevButton.frame = NSRect(x: sidebarWidth + 18, y: floor((bounds.height - navSize) / 2), width: navSize, height: navSize)
        nextButton.frame = NSRect(x: bounds.width - navSize - 18, y: floor((bounds.height - navSize) / 2), width: navSize, height: navSize)

        let captionH: CGFloat = 26
        let textW = ceil(captionLabel.attributedStringValue.size().width)
        let pillW = min(max(120, textW + 36), max(120, previewWidth - 80))
        captionPill.layer?.cornerRadius = captionH / 2
        captionPill.frame = NSRect(
            x: sidebarWidth + floor((previewWidth - pillW) / 2),
            y: bounds.height - captionH - 18,
            width: pillW,
            height: captionH
        )
        let labelH = max(16, ceil(captionLabel.attributedStringValue.size().height) + 2)
        captionLabel.frame = NSRect(
            x: 12,
            y: floor((captionH - labelH) / 2),
            width: max(40, pillW - 24),
            height: labelH
        )

        let horizontalInset: CGFloat = showNavigation ? 68 : 48
        let topInset: CGFloat = 56
        let bottomInset: CGFloat = 60
        let maxW = max(64, previewWidth - horizontalInset * 2)
        let maxH = max(120, bounds.height - topInset - bottomInset)

        let naturalW = max(1, currentImageSize.width)
        let naturalH = max(1, currentImageSize.height)
        // Fit comfortably inside the lightbox without upscaling small images excessively
        let fitScale = min(maxW / naturalW, maxH / naturalH, 2.0)
        let drawW = max(64, floor(naturalW * fitScale))
        let drawH = max(64, floor(naturalH * fitScale))

        let availH = bounds.height - topInset - bottomInset
        imageFrameView.frame = NSRect(
            x: sidebarWidth + floor((previewWidth - drawW) / 2),
            y: topInset + floor((availH - drawH) / 2),
            width: drawW,
            height: drawH
        )
        imageView.frame = imageFrameView.bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            backdropView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.97).cgColor
            imageFrameView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
            imageFrameView.layer?.borderWidth = 1
            imageFrameView.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

            let btnBg = NSColor.white.withAlphaComponent(0.12).cgColor
            let btnBorder = NSColor.white.withAlphaComponent(0.18).cgColor
            for btn in [closeButton, prevButton, nextButton] {
                btn.layer?.backgroundColor = btnBg
                btn.layer?.borderWidth = 1
                btn.layer?.borderColor = btnBorder
            }

            captionPill.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
            captionPill.layer?.borderWidth = 1
            captionPill.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
            captionLabel.textColor = NSColor.white.withAlphaComponent(0.84)
        }
    }
}

@MainActor
final class AgentImagePreviewController {
    static let shared = AgentImagePreviewController()

    private var panel: AgentImageLightboxPanel?
    private var contentView: AgentImageLightboxView?
    private weak var parentWindow: NSWindow?
    private var imagePaths: [String] = []
    private var currentIndex: Int = 0
    private var onDismiss: (() -> Void)?
    private var keyMonitor: Any?
    private var windowObservers: [NSObjectProtocol] = []

    var isPresented: Bool { panel != nil }

    private init() {}

    func present(
        imagePaths: [String],
        initialIndex: Int = 0,
        in window: NSWindow?,
        sidebarCaptions: [String: String]? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        guard !imagePaths.isEmpty else { return }
        dismiss(notify: false)

        guard let targetWindow = window ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
        self.parentWindow = targetWindow
        self.imagePaths = imagePaths
        self.currentIndex = min(max(0, initialIndex), imagePaths.count - 1)
        self.onDismiss = onDismiss

        let lightboxPanel = AgentImageLightboxPanel(
            contentRect: targetWindow.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        lightboxPanel.isOpaque = false
        lightboxPanel.backgroundColor = .clear
        lightboxPanel.hasShadow = false
        lightboxPanel.level = targetWindow.level
        lightboxPanel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        lightboxPanel.hidesOnDeactivate = false
        lightboxPanel.onDismissRequested = { [weak self] in self?.dismiss() }
        lightboxPanel.onStepImage = { [weak self] delta in self?.step(by: delta) }

        let view = AgentImageLightboxView(frame: NSRect(origin: .zero, size: targetWindow.frame.size))
        view.autoresizingMask = [.width, .height]
        view.onDismiss = { [weak self] in self?.dismiss() }
        view.onStep = { [weak self] delta in self?.step(by: delta) }
        if let sidebarCaptions {
            view.configureSidebar(paths: imagePaths, captions: sidebarCaptions) { [weak self] index in
                self?.select(index)
            }
        }
        view.display(imagePath: imagePaths[self.currentIndex], index: self.currentIndex, totalCount: imagePaths.count)
        lightboxPanel.contentView = view

        self.panel = lightboxPanel
        self.contentView = view

        targetWindow.addChildWindow(lightboxPanel, ordered: .above)
        lightboxPanel.setFrame(targetWindow.frame, display: true)
        lightboxPanel.alphaValue = 0
        lightboxPanel.makeKeyAndOrderFront(nil)
        lightboxPanel.makeFirstResponder(view)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            lightboxPanel.animator().alphaValue = 1
        }

        installMonitors(for: targetWindow)
    }

    func step(by delta: Int) {
        guard imagePaths.count > 1 else { return }
        select((currentIndex + delta + imagePaths.count) % imagePaths.count)
    }

    private func select(_ index: Int) {
        guard imagePaths.indices.contains(index) else { return }
        currentIndex = index
        contentView?.display(imagePath: imagePaths[currentIndex], index: currentIndex, totalCount: imagePaths.count)
    }

    func dismiss(notify: Bool = true) {
        removeMonitors()
        guard let activePanel = panel else { return }
        let parent = parentWindow
        let callback = notify ? onDismiss : nil

        panel = nil
        contentView = nil
        parentWindow = nil
        imagePaths = []
        currentIndex = 0
        onDismiss = nil

        parent?.removeChildWindow(activePanel)
        activePanel.orderOut(nil)
        activePanel.close()
        parent?.makeKeyAndOrderFront(nil)
        callback?()
    }

    private func installMonitors(for targetWindow: NSWindow) {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let activePanel = self.panel else { return event }
            if activePanel.handleLightboxKeyEvent(event) {
                return nil
            }
            return event
        }

        let nc = NotificationCenter.default
        let resizeObs = nc.addObserver(forName: NSWindow.didResizeNotification, object: targetWindow, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let target = self.parentWindow, let activePanel = self.panel else { return }
                activePanel.setFrame(target.frame, display: true)
            }
        }
        let moveObs = nc.addObserver(forName: NSWindow.didMoveNotification, object: targetWindow, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let target = self.parentWindow, let activePanel = self.panel else { return }
                activePanel.setFrame(target.frame, display: true)
            }
        }
        let closeObs = nc.addObserver(forName: NSWindow.willCloseNotification, object: targetWindow, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismiss(notify: false)
            }
        }
        windowObservers = [resizeObs, moveObs, closeObs]
    }

    private func removeMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        for obs in windowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        windowObservers.removeAll()
    }
}
