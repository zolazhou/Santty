import AppKit
import QuartzCore

@MainActor
private final class WorkspaceFloatingOverlayView: NSView {
    override var mouseDownCanMoveWindow: Bool {
        false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else {
            return nil
        }

        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else {
            return nil
        }

        for subview in subviews.reversed() {
            guard !subview.isHidden, subview.alphaValue > 0 else { continue }
            guard subview.frame.contains(localPoint) else {
                continue
            }

            if let hitView = subview.hitTest(localPoint) {
                return hitView
            }

            return subview
        }

        return nil
    }
}

@MainActor
private final class WorkspaceFloatingPaneContainerView: NSView {
    private let contentView: NSView

    override var mouseDownCanMoveWindow: Bool {
        false
    }

    init(contentView: NSView, frame: NSRect) {
        self.contentView = contentView
        super.init(frame: frame)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(contentView)
        contentView.frame = bounds
        contentView.autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        contentView.frame = bounds
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else {
            return nil
        }

        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else {
            return nil
        }

        for subview in subviews.reversed() {
            if let hitView = subview.hitTest(localPoint) {
                return hitView
            }
        }

        return contentView
    }

    override func mouseDown(with _: NSEvent) {}
    override func rightMouseDown(with _: NSEvent) {}
    override func otherMouseDown(with _: NSEvent) {}
    override func scrollWheel(with _: NSEvent) {}
}

@MainActor
final class WorkspaceRootView: NSView {
    var isFloatingOverlayOnly = false
    let contentLayoutView = NSView()
    let contentContainerView = NSView()
    let toolbarView = WorkspaceToolbarView()
    var tabStripView: WorkspaceTabStripView {
        toolbarView.tabStripView
    }

    private let floatingOverlayView = WorkspaceFloatingOverlayView()
    private var renderedContentView: NSView?
    private var floatingPaneView: WorkspaceFloatingPaneContainerView?
    private var floatingPaneContentView: NSView?
    private var lastFloatingPaneInitialFrame: NSRect?
    private var isFloatingPaneAnimating = false
    var debugIsFloatingPaneAnimating: Bool { isFloatingPaneAnimating }
    private var customFloatingPaneSize: NSSize?
    private var contentFrame: NSRect {
        contentContainerView.convert(contentContainerView.bounds, to: self)
    }
    private var toolbarFrame = NSRect.zero

    override var acceptsFirstResponder: Bool {
        true
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        applyWindowBackgroundColor()
        addSubview(contentLayoutView)
        contentLayoutView.addSubview(contentContainerView)
        addSubview(toolbarView)
        addSubview(floatingOverlayView)

        floatingOverlayView.wantsLayer = true
        floatingOverlayView.layer?.backgroundColor = NSColor.clear.cgColor
    }

    convenience init() {
        self.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyWindowBackgroundColor()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        layoutSubtreeIfNeeded()
        if isFloatingOverlayOnly {
            guard !isHidden, alphaValue > 0 else {
                return nil
            }
            let localPoint = convert(point, from: superview)
            return floatingOverlayView.hitTest(localPoint)
        }
        return super.hitTest(point)
    }

    private let sectionSpacing = WorkspaceLayoutMetrics.workspaceSectionSpacing
    private let toolbarHeight = WorkspaceLayoutMetrics.tabStripHeight

    override func layout() {
        super.layout()
        let showToolbar = !isFloatingOverlayOnly && (!tabItems.isEmpty || !toolbarView.workspaceSwitcher.isHidden)
        if showToolbar {
            toolbarView.isHidden = false
            toolbarFrame = NSRect(
                x: bounds.minX,
                y: bounds.minY,
                width: bounds.width,
                height: min(toolbarHeight, bounds.height)
            )
            toolbarView.frame = toolbarFrame
        } else {
            toolbarView.isHidden = true
            toolbarFrame = .zero
        }

        let contentHeight: CGFloat
        if showToolbar {
            contentHeight = max(0, bounds.height - toolbarFrame.height - sectionSpacing)
        } else {
            contentHeight = max(0, bounds.height)
        }
        contentLayoutView.frame = NSRect(
            x: bounds.minX,
            y: showToolbar ? toolbarFrame.maxY + sectionSpacing : bounds.minY,
            width: bounds.width,
            height: contentHeight
        )
        if contentContainerView.superview === contentLayoutView {
            contentContainerView.frame = contentLayoutView.bounds
        }
        contentLayoutView.layoutSubtreeIfNeeded()
        floatingOverlayView.frame = bounds
        renderedContentView?.frame = contentContainerView.bounds
        if let floatingPaneView, !isFloatingPaneAnimating {
            floatingPaneView.frame = floatingPaneTargetFrame()
        }
    }

    func installRenderedContentView(_ view: NSView) {
        if renderedContentView?.superview === contentContainerView {
            renderedContentView?.removeFromSuperview()
        }

        renderedContentView = view
        view.frame = contentContainerView.bounds
        contentContainerView.addSubview(view)
        needsLayout = true
    }

    func installFloatingPaneView(_ contentView: NSView, initialFrame: NSRect, animated: Bool) {
        if floatingPaneContentView !== contentView {
            floatingPaneView?.removeFromSuperview()
        }

        var installedContainer: WorkspaceFloatingPaneContainerView?
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contentView.layer?.removeAllAnimations()
            contentView.removeFromSuperview()
            let container = WorkspaceFloatingPaneContainerView(
                contentView: contentView,
                frame: initialFrame
            )
            installedContainer = container
            container.layer?.removeAllAnimations()
            container.frame = initialFrame
            contentView.frame = container.bounds
            floatingOverlayView.addSubview(container)
            container.layer?.removeAllAnimations()
            container.layoutSubtreeIfNeeded()
            CATransaction.commit()
        }
        floatingPaneView = installedContainer
        floatingPaneContentView = contentView
        lastFloatingPaneInitialFrame = initialFrame
        isFloatingPaneAnimating = animated
        needsLayout = true
    }

    func removeFloatingPaneView() {
        if floatingPaneView?.superview === floatingOverlayView {
            floatingPaneView?.removeFromSuperview()
        }
        floatingPaneView = nil
        floatingPaneContentView = nil
        lastFloatingPaneInitialFrame = nil
        isFloatingPaneAnimating = false
        customFloatingPaneSize = nil
    }

    func beginFloatingPaneAnimation() {
        isFloatingPaneAnimating = true
    }

    func finishFloatingPaneAnimation() {
        isFloatingPaneAnimating = false
        floatingPaneView?.frame = floatingPaneTargetFrame()
        floatingPaneView?.layoutSubtreeIfNeeded()
    }

    func setFloatingPaneFrame(_ frame: NSRect) {
        floatingPaneView?.frame = frame
        floatingPaneView?.layoutSubtreeIfNeeded()
    }

    func animateFloatingPaneFrame(to frame: NSRect) {
        floatingPaneView?.animator().frame = frame
    }

    func setCustomFloatingPaneSize(_ size: NSSize?) {
        customFloatingPaneSize = size
        if !isFloatingPaneAnimating, let floatingPaneView {
            let targetFrame = floatingPaneTargetFrame()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = WorkspaceFloatingPaneConfiguration.animationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                floatingPaneView.animator().frame = targetFrame
            } completionHandler: { [weak floatingPaneView] in
                Task { @MainActor in
                    floatingPaneView?.layoutSubtreeIfNeeded()
                }
            }
        }
    }

    func floatingPaneTargetFrame(size: NSSize? = nil) -> NSRect {
        let bounds = contentFrame
        let targetSize: NSSize

        if let custom = size ?? customFloatingPaneSize {
            targetSize = NSSize(
                width: min(
                    bounds.width,
                    max(custom.width, WorkspaceLayoutMetrics.minimumPaneSize.width)
                ),
                height: min(
                    bounds.height,
                    max(custom.height, WorkspaceLayoutMetrics.minimumPaneSize.height)
                )
            )
        } else {
            targetSize = NSSize(
                width: min(
                    bounds.width,
                    max(bounds.width * 0.8, WorkspaceLayoutMetrics.minimumPaneSize.width)
                ),
                height: min(
                    bounds.height,
                    max(bounds.height * 0.9, WorkspaceLayoutMetrics.minimumPaneSize.height)
                )
            )
        }

        return NSRect(
            x: bounds.minX + (bounds.width - targetSize.width) / 2,
            y: bounds.minY + (bounds.height - targetSize.height) / 2,
            width: targetSize.width,
            height: targetSize.height
        )
    }

    func floatingPaneFrame(for view: NSView) -> NSRect? {
        guard view.superview != nil else {
            return nil
        }

        layoutSubtreeIfNeeded()
        let windowFrame = view.convert(view.bounds, to: nil)
        let frame = floatingOverlayView.convert(windowFrame, from: nil)
        return frame.isEmpty ? nil : frame
    }

    func placeholderFrame(for paneID: PaneID) -> NSRect? {
        guard let placeholder = findPlaceholder(for: paneID, in: contentContainerView) else {
            return nil
        }

        layoutSubtreeIfNeeded()
        let windowFrame = placeholder.convert(placeholder.bounds, to: nil)
        return floatingOverlayView.convert(windowFrame, from: nil)
    }

    func detachedPaneStatusCellFrame(for paneID: PaneID) -> NSRect? {
        guard let windowFrame = toolbarView.detachedPaneCellFrame(for: paneID) else {
            return nil
        }

        return floatingOverlayView.convert(windowFrame, from: nil)
    }

    private func findPlaceholder(for paneID: PaneID, in view: NSView)
        -> TerminalPanePlaceholderView?
    {
        for subview in view.subviews {
            if let placeholder = subview as? TerminalPanePlaceholderView,
                placeholder.paneID == paneID
            {
                return placeholder
            }

            if let placeholder = findPlaceholder(for: paneID, in: subview) {
                return placeholder
            }
        }

        return nil
    }

    private var tabItems: [WorkspaceTabStripItem] = []

    func updateTabItems(_ items: [WorkspaceTabStripItem]) {
        tabItems = items
        tabStripView.items = items
        needsLayout = true
    }

    func updateDetachedPaneStatusItems(
        _ items: [DetachedPaneStatusItem],
        target: AnyObject?,
        action: Selector
    ) {
        toolbarView.updateDetachedPanes(items, target: target, action: action)
        needsLayout = true
    }

    func updateAppearance() {
        toolbarView.updateAppearance()
        updatePlaceholderAppearances(in: contentContainerView)
        needsLayout = true
    }

    private func updatePlaceholderAppearances(in view: NSView) {
        for subview in view.subviews {
            if let placeholder = subview as? TerminalPanePlaceholderView {
                placeholder.updateAppearance()
            }

            updatePlaceholderAppearances(in: subview)
        }
    }

    var debugContentFrame: NSRect { contentFrame }
    var debugTabStripFrame: NSRect { toolbarFrame }
    var debugRenderedContentFrame: NSRect {
        guard let renderedContentView else {
            return .zero
        }

        return contentContainerView.convert(renderedContentView.frame, to: self)
    }
    var debugFloatingPaneFrame: NSRect? {
        guard let floatingPaneView else {
            return nil
        }

        layoutSubtreeIfNeeded()
        return floatingOverlayView.convert(floatingPaneView.frame, to: self)
    }
    var debugLastFloatingPaneInitialFrame: NSRect? {
        guard let lastFloatingPaneInitialFrame else {
            return nil
        }

        return floatingOverlayView.convert(lastFloatingPaneInitialFrame, to: self)
    }

    func debugPlaceholderFrame(for paneID: PaneID) -> NSRect? {
        guard let frame = placeholderFrame(for: paneID) else {
            return nil
        }

        return floatingOverlayView.convert(frame, to: self)
    }

    func debugDetachedPaneStatusCellFrame(for paneID: PaneID) -> NSRect? {
        guard let frame = detachedPaneStatusCellFrame(for: paneID) else {
            return nil
        }

        return floatingOverlayView.convert(frame, to: self)
    }

    func debugDetachedPaneStatusCellIsActive(for paneID: PaneID) -> Bool? {
        toolbarView.debugDetachedPaneCellIsActive(for: paneID)
    }

    func debugHitTerminalPaneID(at point: NSPoint) -> PaneID? {
        debugHitTerminalPane(at: point)?.paneID
    }

    func debugHitTerminalPane(at point: NSPoint) -> (paneID: PaneID, isInsideFloatingPane: Bool)? {
        guard let hitView = hitTest(superview.map { convert(point, to: $0) } ?? point) else {
            return nil
        }

        let isInsideFloatingPane = isHitViewInsideFloatingPane(hitView)
        var current: NSView? = hitView
        while let view = current {
            if let paneHostView = view as? TerminalPaneHostView {
                return (paneHostView.paneID, isInsideFloatingPane)
            }
            current = view.superview
        }

        return nil
    }

    func debugHitIsInsideFloatingPane(at point: NSPoint) -> Bool {
        guard let hitView = hitTest(superview.map { convert(point, to: $0) } ?? point) else {
            return false
        }

        return isHitViewInsideFloatingPane(hitView)
    }

    private func isHitViewInsideFloatingPane(_ hitView: NSView) -> Bool {
        guard let floatingPaneView else {
            return false
        }

        var current: NSView? = hitView
        while let view = current {
            if view === floatingPaneView {
                return true
            }
            current = view.superview
        }

        return false
    }

    func debugPlaceholderUsesHiddenWindowPresentation(for paneID: PaneID) -> Bool? {
        findPlaceholder(for: paneID, in: contentContainerView)?.debugUsesHiddenWindowPresentation
    }

    func debugPlaceholderVibrancyBlendingMode(
        for paneID: PaneID
    ) -> NSVisualEffectView.BlendingMode? {
        findPlaceholder(for: paneID, in: contentContainerView)?.debugVibrancyBlendingMode
    }

    func debugPlaceholderVibrancyTintAlpha(for paneID: PaneID) -> CGFloat? {
        findPlaceholder(for: paneID, in: contentContainerView)?.debugVibrancyTintAlpha
    }

    func debugSelectedTabBackgroundColor(for id: UUID) -> NSColor? {
        tabStripView.debugSelectedTabBackgroundColor(for: id)
    }

    func debugSelectedTabBackground(for id: UUID) -> AppAppearanceSettings.ActiveTabBackground? {
        tabStripView.debugSelectedTabBackground(for: id)
    }

    func debugTabUsesHiddenWindowPresentation(for id: UUID) -> Bool? {
        tabStripView.debugTabUsesHiddenWindowPresentation(for: id)
    }

    func debugTabIndexText(for id: UUID) -> String? {
        tabStripView.debugTabIndexText(for: id)
    }

    func debugTabCloseButtonIsHidden(for id: UUID) -> Bool? {
        tabStripView.debugTabCloseButtonIsHidden(for: id)
    }

    private func applyWindowBackgroundColor() {
        layer?.backgroundColor = NSColor.clear.cgColor
    }
}
