import AppKit
import WebKit

@MainActor
final class BrowserWebView: WKWebView {
    var onMouseDown: (() -> Void)?
    var onBottomStripHover: ((Bool) -> Void)?

    private var bottomStripTrackingArea: NSTrackingArea?

    static var bottomStripHeight: CGFloat {
        BrowserLocationBarView.height + BrowserLocationBarView.bottomMargin + 8
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onMouseDown?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let bottomStripTrackingArea {
            removeTrackingArea(bottomStripTrackingArea)
        }
        let trackingArea = NSTrackingArea(
            rect: NSRect(x: 0, y: 0, width: bounds.width, height: Self.bottomStripHeight),
            options: [.mouseEnteredAndExited, .activeInActiveApp],
            owner: self
        )
        addTrackingArea(trackingArea)
        bottomStripTrackingArea = trackingArea
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if event.trackingArea === bottomStripTrackingArea {
            onBottomStripHover?(true)
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if event.trackingArea === bottomStripTrackingArea {
            onBottomStripHover?(false)
        }
    }
}

@MainActor
final class BrowserPaneHostView: NSView, NSMenuItemValidation {
    let paneID: PaneID
    let nameBadge = PaneNameBadgeView()
    let webView: BrowserWebView
    let locationBar = BrowserLocationBarView()
    private let vibrancyView = AppAppearanceDefaults.makeVibrancyView(
        tintViewAlpha: AppAppearanceDefaults.vibrancyTintAlpha
    )
    private let errorView = NSVisualEffectView()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")

    var addressField: NSTextField {
        locationBar.textField
    }

    var onFocusRequest: ((PaneID) -> Void)?
    var onLocationBarReveal: (() -> Void)?
    var onLocationBarConceal: (() -> Void)?
    var onZoomScaleChange: ((CGFloat) -> Void)?
    private(set) var zoomScale: CGFloat = BrowserPaneController.defaultZoomScale
    private var isFocused = false
    private var isFloating = false

    override var mouseDownCanMoveWindow: Bool {
        false
    }

    var canPerformZoom: Bool {
        guard !isHiddenOrHasHiddenAncestor, let window, window.attachedSheet == nil else {
            return false
        }
        guard let firstResponder = window.firstResponder else { return false }
        if firstResponder === self { return true }
        if let view = firstResponder as? NSView {
            return view.isDescendant(of: self)
        }
        return false
    }

    var isAddressFieldVisible: Bool {
        locationBar.isBarVisible
    }

    var isErrorVisible: Bool {
        !errorView.isHidden
    }

    private var isMouseOverLocationBar: Bool {
        guard let window else {
            return false
        }
        let point = locationBar.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return locationBar.bounds.contains(point)
    }

    private var isMouseOverBottomStrip: Bool {
        guard let window else {
            return false
        }
        let point = webView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return point.y >= 0 && point.y <= BrowserWebView.bottomStripHeight
            && webView.bounds.contains(point)
    }

    init(paneID: PaneID) {
        self.paneID = paneID
        let webView = BrowserWebView(
            frame: NSRect(x: 0, y: 0, width: 720, height: 480),
            configuration: WKWebViewConfiguration()
        )
        self.webView = webView
        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = true

        vibrancyView.frame = bounds
        addSubview(vibrancyView)

        webView.autoresizingMask = [.width, .height]
        webView.isHidden = true
        addSubview(webView)

        // The location bar floats above the web content; the error view sits
        // between them so the bar keeps its shadow/border on top.
        errorView.material = .popover
        errorView.blendingMode = .withinWindow
        errorView.state = .active
        errorView.wantsLayer = true
        errorView.layer?.cornerRadius = 8
        errorView.layer?.masksToBounds = true
        errorView.isHidden = true

        errorLabel.alignment = .center
        errorLabel.font = .systemFont(ofSize: 13)
        errorLabel.textColor = .secondaryLabelColor
        errorView.addSubview(errorLabel)
        addSubview(errorView)

        addSubview(locationBar)
        addSubview(nameBadge)

        webView.onMouseDown = { [weak self] in
            guard let self else {
                return
            }
            if !self.isFloating {
                self.onFocusRequest?(paneID)
            }
            self.onLocationBarConceal?()
        }
        webView.onBottomStripHover = { [weak self] entered in
            guard let self else {
                return
            }
            if entered {
                self.onLocationBarReveal?()
            } else if !self.isMouseOverLocationBar {
                self.onLocationBarConceal?()
            }
        }
        locationBar.onHoverExit = { [weak self] in
            guard let self, !self.isMouseOverBottomStrip else {
                return
            }
            self.onLocationBarConceal?()
        }
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        nameBadge.layout(in: self)
        vibrancyView.frame = bounds
        webView.frame = bounds

        let barWidth = max(0, bounds.width - BrowserLocationBarView.sideMargin * 2)
        locationBar.frame = NSRect(
            x: BrowserLocationBarView.sideMargin,
            y: BrowserLocationBarView.bottomMargin,
            width: barWidth,
            height: BrowserLocationBarView.height
        )

        errorLabel.preferredMaxLayoutWidth = min(360, max(0, bounds.width - 64))
        let labelSize = errorLabel.intrinsicContentSize
        let errorSize = NSSize(
            width: labelSize.width + 32,
            height: labelSize.height + 20
        )
        errorView.frame = NSRect(
            x: (bounds.width - errorSize.width) / 2,
            y: (bounds.height - errorSize.height) / 2,
            width: errorSize.width,
            height: errorSize.height
        )
        errorLabel.frame = errorView.bounds.insetBy(dx: 16, dy: 10)
    }

    func focusAddressField() {
        locationBar.focusTextField()
    }

    @objc func increaseFontSize(_ sender: Any?) { _ = zoom(by: BrowserPaneController.zoomStep) }
    @objc func decreaseFontSize(_ sender: Any?) { _ = zoom(by: -BrowserPaneController.zoomStep) }
    @objc func resetFontSize(_ sender: Any?) { _ = zoom(by: nil) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(increaseFontSize(_:)),
             #selector(decreaseFontSize(_:)),
             #selector(resetFontSize(_:)):
            return canPerformZoom
        default:
            return false
        }
    }

    @discardableResult
    func zoom(by delta: CGFloat?) -> Bool {
        guard canPerformZoom else { return false }
        let target = delta.map { zoomScale + $0 } ?? BrowserPaneController.defaultZoomScale
        applyZoomScale(target)
        return true
    }

    func applyZoomScale(_ rawScale: CGFloat) {
        let next = BrowserPaneController.normalizedZoomScale(rawScale)
        guard abs(zoomScale - next) >= 0.0001 else { return }
        zoomScale = next
        webView.pageZoom = next
        onZoomScaleChange?(next)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if performZoomKeyEquivalent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    func performZoomKeyEquivalent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.window == nil || event.window === window else {
            return false
        }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad])
        guard modifiers == .command || modifiers == [.command, .shift] else { return false }
        let delta: CGFloat?
        switch event.charactersIgnoringModifiers {
        case "=", "+":
            delta = BrowserPaneController.zoomStep
        case "-" where modifiers == .command:
            delta = -BrowserPaneController.zoomStep
        case "0" where modifiers == .command:
            delta = nil
        default:
            return false
        }
        return zoom(by: delta)
    }

    func showWebView() {
        webView.isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func showError(_ message: String?) {
        guard let message, !message.isEmpty else {
            errorView.isHidden = true
            return
        }

        errorLabel.stringValue = message
        errorView.isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func updatePresentation(isFocused: Bool, isFloating: Bool) {
        self.isFocused = isFocused
        self.isFloating = isFloating
        updateAppearance()
    }

    func updateAppearance() {
        nameBadge.isFocused = isFocused
        vibrancyView.isHidden = !(AppAppearanceSettings.isWindowHidden || isFloating)
        vibrancyView.blendingMode =
            isFloating
            ? AppAppearanceDefaults.floatingPaneVibrancyBlendingMode
            : AppAppearanceDefaults.vibrancyBlendingMode
        vibrancyView.material =
            isFloating
            ? AppAppearanceDefaults.floatingPaneVibrancyMaterial
            : AppAppearanceDefaults.vibrancyMaterial
        applyVibrancyTintAlpha(
            isFloating
                ? AppAppearanceDefaults.floatingPaneVibrancyTintAlpha
                : AppAppearanceDefaults.vibrancyTintAlpha
        )
        layer?.cornerRadius = AppAppearanceSettings.paneCornerRadius
        layer?.borderWidth =
            isFocused ? AppAppearanceSettings.activePaneBorderWidth : 1
        layer?.borderColor =
            (isFocused
                ? AppAppearanceSettings.accentColor
                : NSColor.separatorColor.withAlphaComponent(0.45)
            ).cgColor
        layer?.backgroundColor = NSColor.black.withAlphaComponent(
            AppAppearanceSettings.isWindowHidden ? 0 : 0.5
        ).cgColor
        needsLayout = true
    }

    private func applyVibrancyTintAlpha(_ alpha: CGFloat) {
        guard
            let tintView = vibrancyView.subviews.first(where: {
                $0.identifier == AppAppearanceDefaults.vibrancyTintIdentifier
            })
        else {
            return
        }

        tintView.layer?.backgroundColor = NSColor.black.withAlphaComponent(alpha).cgColor
    }
}

@MainActor
final class BrowserPaneController: NSObject, PaneControlling, WKNavigationDelegate {
    private enum LoadState: Equatable {
        case empty
        case loading
        case loaded
        case failed(String)
    }

    static let defaultZoomScale: CGFloat = 1
    static let zoomScaleRange: ClosedRange<CGFloat> = SavedWorkspace.Pane.zoomScaleRange
    static let zoomStep: CGFloat = 0.1

    static func normalizedZoomScale(_ value: CGFloat?) -> CGFloat {
        guard let value, value.isFinite else { return defaultZoomScale }
        let clamped = min(zoomScaleRange.upperBound, max(zoomScaleRange.lowerBound, value))
        let rounded = (clamped * 100).rounded() / 100
        return abs(rounded - defaultZoomScale) < 0.0001 ? defaultZoomScale : rounded
    }

    let id: PaneID
    let browserHostView: BrowserPaneHostView

    var hostView: NSView {
        browserHostView
    }

    var zoomScale: CGFloat { browserHostView.zoomScale }
    var persistedZoomScale: CGFloat? {
        abs(zoomScale - Self.defaultZoomScale) < 0.0001 ? nil : zoomScale
    }

    var onFocusRequest: ((PaneID) -> Void)? {
        didSet {
            browserHostView.onFocusRequest = onFocusRequest
        }
    }

    var onTitleChange: ((PaneID) -> Void)?
    var onStatePersistChange: ((PaneID) -> Void)?

    private(set) var isLive = false
    private(set) var displayTitle = "Browser"
    var name: String? {
        didSet { browserHostView.nameBadge.name = name }
    }

    private var lastRequestedURL: URL?
    var restorationURL: String? { browserHostView.webView.url?.absoluteString ?? lastRequestedURL?.absoluteString }
    private var loadState: LoadState = .empty
    private var progressObservation: NSKeyValueObservation?

    var focusTargetView: NSView {
        browserHostView.isAddressFieldVisible
            ? browserHostView.addressField
            : browserHostView.webView
    }

    private var isAddressFieldEditing: Bool {
        browserHostView.addressField.currentEditor() != nil
    }

    init(id: PaneID = UUID(), zoomScale: CGFloat? = nil) {
        self.id = id
        browserHostView = BrowserPaneHostView(paneID: id)
        super.init()

        let initialScale = Self.normalizedZoomScale(zoomScale)
        if initialScale != Self.defaultZoomScale {
            browserHostView.applyZoomScale(initialScale)
        }
        browserHostView.onFocusRequest = onFocusRequest
        browserHostView.onZoomScaleChange = { [weak self] _ in
            guard let self else { return }
            self.onStatePersistChange?(self.id)
        }
        browserHostView.locationBar.onSubmitURL = { [weak self] rawURL in
            self?.loadURLString(rawURL)
        }
        browserHostView.locationBar.onCancel = { [weak self] in
            self?.handleLocationBarCancel()
        }
        browserHostView.onLocationBarReveal = { [weak self] in
            self?.revealLocationBar()
        }
        browserHostView.onLocationBarConceal = { [weak self] in
            self?.concealLocationBar()
        }
        browserHostView.webView.navigationDelegate = self
        progressObservation = browserHostView.webView.observe(
            \.estimatedProgress, options: [.new]
        ) { [weak self] webView, _ in
            MainActor.assumeIsolated {
                self?.browserHostView.locationBar.updateProgress(webView.estimatedProgress)
            }
        }
    }

    func startIfNeeded() {
        guard loadState == .empty else {
            return
        }

        browserHostView.focusAddressField()
    }

    func fitToSize() {
        browserHostView.needsLayout = true
        browserHostView.layoutSubtreeIfNeeded()
    }

    @discardableResult
    func zoom(by delta: CGFloat?) -> Bool {
        browserHostView.zoom(by: delta)
    }

    func setNameVisible(_ visible: Bool) {
        browserHostView.nameBadge.isRevealed = visible
    }

    func updatePresentation(isFocused: Bool, isFloating: Bool) {
        browserHostView.updatePresentation(isFocused: isFocused, isFloating: isFloating)
    }

    func updateAppearance() {
        browserHostView.updateAppearance()
    }

    func focusLocationBar() {
        browserHostView.locationBar.setVisible(true, animated: true)
        browserHostView.focusAddressField()
    }

    private func revealLocationBar() {
        guard loadState == .loaded else {
            return
        }

        browserHostView.locationBar.setVisible(true, animated: true)
    }

    private func concealLocationBar() {
        guard loadState == .loaded,
            browserHostView.locationBar.isBarVisible,
            !isAddressFieldEditing
        else {
            return
        }

        browserHostView.locationBar.setVisible(false, animated: true)
    }

    private func handleLocationBarCancel() {
        if loadState == .loaded {
            browserHostView.locationBar.setVisible(false, animated: true)
        }
        if !browserHostView.webView.isHidden {
            browserHostView.window?.makeFirstResponder(browserHostView.webView)
        }
    }

    func loadURLString(_ rawURL: String) {
        guard let url = Self.normalizedURL(from: rawURL) else {
            NSSound.beep()
            return
        }
        loadURL(url, focus: true)
    }

    func loadURL(_ url: URL, focus: Bool) {
        lastRequestedURL = url
        loadState = .loading
        browserHostView.showWebView()
        browserHostView.showError(nil)
        browserHostView.locationBar.resetProgress()
        browserHostView.locationBar.setVisible(true, animated: true)
        if !isAddressFieldEditing { browserHostView.addressField.stringValue = url.absoluteString }
        browserHostView.webView.load(URLRequest(url: url))
        if focus { browserHostView.window?.makeFirstResponder(browserHostView.webView) }
        displayTitle = url.host ?? url.absoluteString
        onTitleChange?(id)
    }

    private static func normalizedURL(from rawURL: String) -> URL? {
        let value = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            return nil
        }

        let candidate =
            value.contains("://") || value.hasPrefix("localhost")
            ? value
            : "https://\(value)"
        guard let url = URL(string: candidate), url.scheme != nil else {
            return nil
        }

        return url
    }

    nonisolated func webView(_: WKWebView, didStartProvisionalNavigation _: WKNavigation!) {
        MainActor.assumeIsolated {
            loadState = .loading
            browserHostView.showWebView()
            browserHostView.showError(nil)
            browserHostView.locationBar.resetProgress()
            browserHostView.locationBar.setVisible(true, animated: true)
            if !isAddressFieldEditing, let url = browserHostView.webView.url {
                browserHostView.addressField.stringValue = url.absoluteString
            }
        }
    }

    nonisolated func webView(_: WKWebView, didFinish _: WKNavigation!) {
        MainActor.assumeIsolated {
            loadState = .loaded
            browserHostView.showError(nil)
            if !isAddressFieldEditing {
                browserHostView.locationBar.setVisible(false, animated: true)
            }
        }
    }

    nonisolated func webView(
        _: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error
    ) {
        MainActor.assumeIsolated {
            handleLoadFailure(error)
        }
    }

    nonisolated func webView(
        _: WKWebView, didFail _: WKNavigation!, withError error: Error
    ) {
        MainActor.assumeIsolated {
            handleLoadFailure(error)
        }
    }

    private func handleLoadFailure(_ error: Error) {
        // Cancellation errors fire when a new load interrupts an in-flight
        // one; they are not real failures.
        if (error as NSError).code == NSURLErrorCancelled {
            return
        }

        loadState = .failed(error.localizedDescription)
        browserHostView.locationBar.resetProgress()
        browserHostView.locationBar.setVisible(true, animated: true)
        browserHostView.showError(error.localizedDescription)
    }
}
