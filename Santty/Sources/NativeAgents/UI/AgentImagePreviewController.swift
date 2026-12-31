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
private final class AgentImageLightboxView: NSView {
    struct MermaidContext {
        let source: String
        let scheme: MarkdownColorScheme
        let bodyFontFamily: String?
        let renderedImage: NSImage
    }

    private let sidebar = NSScrollView()
    private let strip = FlippedContainerView()
    private var thumbnails: [AgentImageThumbnailTile] = []
    private var pendingSelection: Int?
    private let imageFrameView = NSView()
    private let imageView = NSImageView()
    private let prevButton = NSButton(title: "", target: nil, action: nil)
    private let nextButton = NSButton(title: "", target: nil, action: nil)
    private(set) var previewTitle = ""
    var previewActions: [NSButton] {
        [zoomOutButton, zoomResetButton, zoomInButton, copyImageButton, copySVGButton, copyCodeButton]
    }

    private let zoomOutButton = NSButton(title: "−", target: nil, action: nil)
    private let zoomResetButton = NSButton(title: "100%", target: nil, action: nil)
    private let zoomInButton = NSButton(title: "+", target: nil, action: nil)
    private let copyImageButton = NSButton(title: "Copy Image", target: nil, action: nil)
    private let copySVGButton = NSButton(title: "Copy SVG", target: nil, action: nil)
    private let copyCodeButton = NSButton(title: "Copy Code", target: nil, action: nil)

    private var currentImageSize: NSSize = .zero
    private var showNavigation = false
    private var mermaidContext: MermaidContext?
    private var feedbackResetWorkItem: DispatchWorkItem?

    private(set) var zoomScale: CGFloat = 1.0
    private(set) var panOffset: NSPoint = .zero
    private var isDraggingPan = false
    private var dragStartPoint: NSPoint = .zero
    private var dragStartPanOffset: NSPoint = .zero
    private var didMoveDuringDrag = false
    private var mouseDownOnDismissibleBackdrop = false

    private static let minZoomScale: CGFloat = 0.25
    private static let maxZoomScale: CGFloat = 8.0

    var onStep: ((Int) -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        imageFrameView.wantsLayer = true
        imageFrameView.layer?.cornerRadius = 10
        imageFrameView.layer?.masksToBounds = true
        addSubview(imageFrameView)

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.unregisterDraggedTypes()
        imageFrameView.addSubview(imageView)

        configureCircularButton(prevButton, symbolName: "chevron.left", accessibility: "Previous image", action: #selector(prevTapped))
        addSubview(prevButton)

        configureCircularButton(nextButton, symbolName: "chevron.right", accessibility: "Next image", action: #selector(nextTapped))
        addSubview(nextButton)

        configurePillButton(zoomOutButton, accessibility: "Zoom out", action: #selector(zoomOutTapped))
        configurePillButton(zoomResetButton, accessibility: "Reset zoom", action: #selector(zoomResetTapped))
        configurePillButton(zoomInButton, accessibility: "Zoom in", action: #selector(zoomInTapped))
        configurePillButton(copyImageButton, accessibility: "Copy diagram image", action: #selector(copyImageTapped))
        configurePillButton(copySVGButton, accessibility: "Copy diagram SVG", action: #selector(copySVGTapped))
        configurePillButton(copyCodeButton, accessibility: "Copy Mermaid source", action: #selector(copyCodeTapped))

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

    private func configurePillButton(_ button: NSButton, accessibility: String, action: Selector) {
        button.setAccessibilityLabel(accessibility)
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
        mermaidContext = nil
        resetTransform()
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
        previewTitle = totalCount > 1 ? "\(filename) · \(index + 1) / \(totalCount)" : filename
        window?.title = previewTitle
        showNavigation = totalCount > 1
        prevButton.isHidden = !showNavigation
        nextButton.isHidden = !showNavigation
        copyImageButton.isHidden = true
        copySVGButton.isHidden = true
        copyCodeButton.isHidden = true
        needsLayout = true
    }

    func displayMermaid(
        image: NSImage,
        intrinsicSize: CGSize,
        source: String,
        scheme: MarkdownColorScheme,
        bodyFontFamily: String?
    ) {
        mermaidContext = MermaidContext(
            source: source,
            scheme: scheme,
            bodyFontFamily: bodyFontFamily,
            renderedImage: image
        )
        resetTransform()
        imageView.image = image
        currentImageSize = NSSize(width: max(1, intrinsicSize.width), height: max(1, intrinsicSize.height))
        previewTitle = "Mermaid Diagram"
        imageView.toolTip = "Scroll to zoom · Drag to pan"
        showNavigation = false
        prevButton.isHidden = true
        nextButton.isHidden = true
        copyImageButton.isHidden = false
        copySVGButton.isHidden = false
        copyCodeButton.isHidden = false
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

    // MARK: - Zoom & Pan Transforms

    func resetTransform() {
        zoomScale = 1.0
        panOffset = .zero
        updateZoomLabel()
        updateImageFrameLayout()
    }

    func zoom(by factor: CGFloat, anchorInView anchor: NSPoint? = nil) {
        guard factor.isFinite, factor > 0 else { return }
        let baseRect = baseImageFitRect()
        let oldScale = zoomScale
        let newScale = min(Self.maxZoomScale, max(Self.minZoomScale, oldScale * factor))
        guard abs(newScale - oldScale) > 0.0001 else { return }

        let resolvedAnchor = anchor ?? NSPoint(x: baseRect.midX, y: baseRect.midY)
        let oldCenter = NSPoint(x: baseRect.midX + panOffset.x, y: baseRect.midY + panOffset.y)
        let ratio = newScale / oldScale
        let newCenter = NSPoint(
            x: resolvedAnchor.x - (resolvedAnchor.x - oldCenter.x) * ratio,
            y: resolvedAnchor.y - (resolvedAnchor.y - oldCenter.y) * ratio
        )
        zoomScale = newScale
        panOffset = clampedPanOffset(
            NSPoint(x: newCenter.x - baseRect.midX, y: newCenter.y - baseRect.midY),
            baseRect: baseRect,
            scale: newScale
        )
        updateZoomLabel()
        updateImageFrameLayout()
    }

    func pan(by delta: NSPoint) {
        guard delta.x.isFinite, delta.y.isFinite else { return }
        let baseRect = baseImageFitRect()
        panOffset = clampedPanOffset(
            NSPoint(x: panOffset.x + delta.x, y: panOffset.y + delta.y),
            baseRect: baseRect,
            scale: zoomScale
        )
        updateImageFrameLayout()
    }

    private func updateZoomLabel() {
        let percent = Int((zoomScale * 100).rounded())
        zoomResetButton.title = "\(percent)%"
    }

    private func clampedPanOffset(_ proposed: NSPoint, baseRect: NSRect, scale: CGFloat) -> NSPoint {
        let drawW = baseRect.width * scale
        let drawH = baseRect.height * scale
        let maxOffsetX = max(bounds.width * 0.45, (drawW + bounds.width) * 0.5 - 64)
        let maxOffsetY = max(bounds.height * 0.45, (drawH + bounds.height) * 0.5 - 64)
        return NSPoint(
            x: min(maxOffsetX, max(-maxOffsetX, proposed.x)),
            y: min(maxOffsetY, max(-maxOffsetY, proposed.y))
        )
    }

    private func isOverInteractiveChrome(_ pt: NSPoint) -> Bool {
        if !thumbnails.isEmpty, sidebar.frame.contains(pt) { return true }
        if showNavigation, (prevButton.frame.contains(pt) || nextButton.frame.contains(pt)) { return true }
        return false
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isDraggingPan {
            addCursorRect(bounds, cursor: .closedHand)
        } else if !imageFrameView.frame.isEmpty {
            addCursorRect(imageFrameView.frame, cursor: .openHand)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if !thumbnails.isEmpty, sidebar.frame.contains(pt) {
            sidebar.scrollWheel(with: event)
            return
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if !event.hasPreciseScrollingDeltas || mods.contains(.command) || mods.contains(.option) {
            let delta = event.scrollingDeltaY
            guard abs(delta) > 0.001 else { return }
            let sensitivity: CGFloat = event.hasPreciseScrollingDeltas ? 0.008 : 0.12
            let clamped = max(-6.0, min(6.0, delta))
            let factor = exp(clamped * sensitivity)
            zoom(by: factor, anchorInView: pt)
            return
        }

        // Trackpad precise two-finger scroll: pan smoothly when zoomed in, otherwise zoom vertically.
        if zoomScale > 1.01 {
            pan(by: NSPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY))
        } else {
            let delta = event.scrollingDeltaY
            guard abs(delta) > 0.01 else { return }
            let clamped = max(-80, min(80, delta))
            zoom(by: exp(clamped * 0.006), anchorInView: pt)
        }
    }

    override func magnify(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let factor = max(0.5, min(2.0, 1.0 + event.magnification))
        zoom(by: factor, anchorInView: pt)
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if isOverInteractiveChrome(pt) {
            super.mouseDown(with: event)
            return
        }

        let insideImage = imageFrameView.frame.contains(pt)
        if event.clickCount == 2, insideImage {
            if abs(zoomScale - 1.0) > 0.05 || abs(panOffset.x) > 1 || abs(panOffset.y) > 1 {
                resetTransform()
            } else {
                zoom(by: 2.0, anchorInView: pt)
            }
            return
        }

        isDraggingPan = insideImage || zoomScale > 1.01
        mouseDownOnDismissibleBackdrop = !insideImage
        dragStartPoint = pt
        dragStartPanOffset = panOffset
        didMoveDuringDrag = false
        if isDraggingPan {
            NSCursor.closedHand.set()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingPan else {
            super.mouseDragged(with: event)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        let dx = pt.x - dragStartPoint.x
        let dy = pt.y - dragStartPoint.y
        if !didMoveDuringDrag, hypot(dx, dy) >= 2.5 {
            didMoveDuringDrag = true
            NSCursor.closedHand.set()
        }
        guard didMoveDuringDrag else { return }
        let baseRect = baseImageFitRect()
        panOffset = clampedPanOffset(
            NSPoint(x: dragStartPanOffset.x + dx, y: dragStartPanOffset.y + dy),
            baseRect: baseRect,
            scale: zoomScale
        )
        updateImageFrameLayout()
    }

    override func mouseUp(with event: NSEvent) {
        let wasBackdropClick = mouseDownOnDismissibleBackdrop && !didMoveDuringDrag
        isDraggingPan = false
        mouseDownOnDismissibleBackdrop = false
        didMoveDuringDrag = false
        window?.invalidateCursorRects(for: self)

        if wasBackdropClick {
            window?.close()
            return
        }
        super.mouseUp(with: event)
    }

    func handleLightboxKeyEvent(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad])

        if mods.isEmpty, event.charactersIgnoringModifiers == " " {
            window?.close()
            return true
        }
        if mods.isEmpty, event.keyCode == 123 { // Left arrow
            onStep?(-1)
            return true
        }
        if mods.isEmpty, event.keyCode == 124 { // Right arrow
            onStep?(1)
            return true
        }
        if mods.isEmpty || mods == .command || mods == .shift || mods == [.command, .shift] {
            let ch = event.charactersIgnoringModifiers
            if ch == "+" || ch == "=" {
                zoom(by: 1.25)
                return true
            }
            if ch == "-" || ch == "_" {
                zoom(by: 1.0 / 1.25)
                return true
            }
            if ch == "0" {
                resetTransform()
                return true
            }
        }
        return false
    }

    @objc private func prevTapped() { onStep?(-1) }
    @objc private func nextTapped() { onStep?(1) }
    @objc private func zoomOutTapped() { zoom(by: 1.0 / 1.25) }
    @objc private func zoomInTapped() { zoom(by: 1.25) }
    @objc private func zoomResetTapped() { resetTransform() }

    @objc private func copyImageTapped() {
        guard let ctx = mermaidContext else { return }
        if let tiff = ctx.renderedImage.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiff),
           let png = bitmap.representation(using: .png, properties: [:]) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setData(png, forType: .png)
            flashButtonFeedback(copyImageButton, copiedTitle: "Copied", originalTitle: "Copy Image")
        }
    }

    @objc private func copySVGTapped() {
        guard let ctx = mermaidContext else { return }
        if let svg = MermaidDiagramRenderer.shared.renderSVG(
            source: ctx.source,
            scheme: ctx.scheme,
            bodyFontFamily: ctx.bodyFontFamily,
            transparentBackground: false
        ) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(svg, forType: .string)
            flashButtonFeedback(copySVGButton, copiedTitle: "Copied", originalTitle: "Copy SVG")
        }
    }

    @objc private func copyCodeTapped() {
        guard let ctx = mermaidContext else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ctx.source, forType: .string)
        flashButtonFeedback(copyCodeButton, copiedTitle: "Copied", originalTitle: "Copy Code")
    }

    private func flashButtonFeedback(_ button: NSButton, copiedTitle: String, originalTitle: String) {
        button.title = copiedTitle
        needsLayout = true
        feedbackResetWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.copyImageButton.title = "Copy Image"
            self.copySVGButton.title = "Copy SVG"
            self.copyCodeButton.title = "Copy Code"
            self.needsLayout = true
        }
        feedbackResetWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func baseImageFitRect() -> NSRect {
        let sidebarWidth = thumbnails.isEmpty ? 0 : min(168, floor(bounds.width * 0.24))
        let previewWidth = bounds.width - sidebarWidth
        let horizontalInset: CGFloat = showNavigation ? 68 : 48
        let verticalInset: CGFloat = 24
        let maxW = max(64, previewWidth - horizontalInset * 2)
        let maxH = max(120, bounds.height - 2 * verticalInset)

        let naturalW = max(1, currentImageSize.width)
        let naturalH = max(1, currentImageSize.height)
        let maxFitMultiplier: CGFloat = mermaidContext != nil ? 1.5 : 2.0
        let fitScale = min(maxW / naturalW, maxH / naturalH, maxFitMultiplier)
        let drawW = max(64, floor(naturalW * fitScale))
        let drawH = max(64, floor(naturalH * fitScale))
        let availH = bounds.height - 2 * verticalInset

        return NSRect(
            x: sidebarWidth + floor((previewWidth - drawW) / 2),
            y: verticalInset + floor((availH - drawH) / 2),
            width: drawW,
            height: drawH
        )
    }

    private func updateImageFrameLayout() {
        let baseRect = baseImageFitRect()
        let drawW = max(32, floor(baseRect.width * zoomScale))
        let drawH = max(32, floor(baseRect.height * zoomScale))
        let centerX = baseRect.midX + panOffset.x
        let centerY = baseRect.midY + panOffset.y
        imageFrameView.frame = NSRect(
            x: floor(centerX - drawW / 2),
            y: floor(centerY - drawH / 2),
            width: drawW,
            height: drawH
        )
        imageView.frame = imageFrameView.bounds
        window?.invalidateCursorRects(for: self)
    }

    override func layout() {
        super.layout()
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
        let navSize: CGFloat = 34
        prevButton.layer?.cornerRadius = navSize / 2
        nextButton.layer?.cornerRadius = navSize / 2
        prevButton.frame = NSRect(x: sidebarWidth + 18, y: floor((bounds.height - navSize) / 2), width: navSize, height: navSize)
        nextButton.frame = NSRect(x: bounds.width - navSize - 18, y: floor((bounds.height - navSize) / 2), width: navSize, height: navSize)

        (window as? PreviewPanel)?.layoutActions()
        updateImageFrameLayout()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            imageFrameView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
            imageFrameView.layer?.borderWidth = 1
            imageFrameView.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

            let btnBg = NSColor.white.withAlphaComponent(0.12).cgColor
            let btnBorder = NSColor.white.withAlphaComponent(0.18).cgColor
            for btn in [prevButton, nextButton] {
                btn.layer?.backgroundColor = btnBg
                btn.layer?.borderWidth = 1
                btn.layer?.borderColor = btnBorder
            }
        }
    }
}

@MainActor
final class AgentImagePreviewController {
    static let shared = AgentImagePreviewController()

    private(set) var panel: PreviewPanel?
    private var contentView: AgentImageLightboxView?
    private var imagePaths: [String] = []
    private var currentIndex: Int = 0
    private var onDismiss: (() -> Void)?

    var isPresented: Bool { panel != nil }
    var currentZoomScaleForTesting: CGFloat { contentView?.zoomScale ?? 1.0 }
    var currentPanOffsetForTesting: NSPoint { contentView?.panOffset ?? .zero }

    private init() {}

    func zoom(by factor: CGFloat, at point: NSPoint? = nil) {
        contentView?.zoom(by: factor, anchorInView: point)
    }

    func pan(by delta: NSPoint) {
        contentView?.pan(by: delta)
    }

    func resetZoom() {
        contentView?.resetTransform()
    }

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
        self.imagePaths = imagePaths
        self.currentIndex = min(max(0, initialIndex), imagePaths.count - 1)
        self.onDismiss = onDismiss

        let view = AgentImageLightboxView(frame: PreviewPanel.defaultFrame)
        view.onStep = { [weak self] delta in self?.step(by: delta) }
        if let sidebarCaptions {
            view.configureSidebar(paths: imagePaths, captions: sidebarCaptions) { [weak self] index in
                self?.select(index)
            }
        }
        view.display(imagePath: imagePaths[self.currentIndex], index: self.currentIndex, totalCount: imagePaths.count)
        presentPanel(view, in: targetWindow)
    }

    func presentMermaid(
        source: String,
        scheme: MarkdownColorScheme = .current,
        bodyFontFamily: String? = nil,
        in window: NSWindow?,
        onDismiss: (() -> Void)? = nil
    ) {
        let outcome = MermaidDiagramRenderer.shared.renderSynchronously(
            source: source,
            scheme: scheme,
            bodyFontFamily: bodyFontFamily,
            scale: 3.0,
            transparentBackground: false,
            cacheable: true
        )
        guard case let .rendered(diagram) = outcome else { return }
        dismiss(notify: false)

        guard let targetWindow = window ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
        self.imagePaths = []
        self.currentIndex = 0
        self.onDismiss = onDismiss

        let view = AgentImageLightboxView(frame: PreviewPanel.defaultFrame)
        view.displayMermaid(
            image: diagram.image,
            intrinsicSize: diagram.intrinsicSize,
            source: source,
            scheme: scheme,
            bodyFontFamily: bodyFontFamily
        )
        presentPanel(view, in: targetWindow)
    }

    private func presentPanel(_ view: AgentImageLightboxView, in targetWindow: NSWindow) {
        let panel = PreviewPanel(title: view.previewTitle, kind: .image)
        self.panel = panel
        contentView = view
        panel.setContent(view, actions: view.previewActions)
        panel.onKeyDown = { [weak view] event in view?.handleLightboxKeyEvent(event) ?? false }
        panel.onClose = { [weak self] in self?.didClose() }
        panel.show(in: targetWindow, firstResponder: view)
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
        if !notify { onDismiss = nil }
        panel?.close()
    }

    private func didClose() {
        let parent = panel?.owner
        let callback = onDismiss
        panel = nil
        contentView = nil
        imagePaths = []
        currentIndex = 0
        onDismiss = nil
        if parent != nil { callback?() }
    }
}
