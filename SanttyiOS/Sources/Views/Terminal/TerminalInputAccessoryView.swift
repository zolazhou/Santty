import GhosttyVt
import UIKit

/// Four cardinal directions emitted by the virtual terminal D-pad joystick.
enum VirtualDPadDirection: Equatable, CaseIterable, Sendable {
    case up
    case down
    case left
    case right

    var ghosttyKey: GhosttyKey {
        switch self {
        case .up: GHOSTTY_KEY_ARROW_UP
        case .down: GHOSTTY_KEY_ARROW_DOWN
        case .left: GHOSTTY_KEY_ARROW_LEFT
        case .right: GHOSTTY_KEY_ARROW_RIGHT
        }
    }

    var symbolName: String {
        switch self {
        case .up: "chevron.up"
        case .down: "chevron.down"
        case .left: "chevron.left"
        case .right: "chevron.right"
        }
    }

    /// Resolves a drag offset from the joystick center into a cardinal direction outside the deadzone.
    static func resolve(dx: CGFloat, dy: CGFloat, deadzone: CGFloat = 16) -> VirtualDPadDirection? {
        let distance = hypot(dx, dy)
        guard distance >= deadzone else { return nil }
        if abs(dx) >= abs(dy) {
            return dx < 0 ? .left : .right
        } else {
            return dy < 0 ? .up : .down
        }
    }

    /// Continuous repeat cadence: slightly faster when the thumb is pushed into the outer ring.
    static func repeatInterval(distance: CGFloat) -> TimeInterval {
        distance >= 42 ? 0.055 : 0.085
    }
}

/// Floating glass capsule container adopting iOS 26+ Liquid Glass with a crisp material fallback on iOS 17–25.
@MainActor
private final class FloatingGlassCapsuleView: UIView {
    private let effectView: UIVisualEffectView
    private let borderLayer = CAShapeLayer()

    var contentView: UIView { effectView.contentView }

    init(interactive: Bool = true) {
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular)
            glass.isInteractive = interactive
            self.effectView = UIVisualEffectView(effect: glass)
        } else {
            self.effectView = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
        }
        super.init(frame: .zero)

        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.22
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 3)

        effectView.clipsToBounds = true
        effectView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effectView)
        NSLayoutConstraint.activate([
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        if #available(iOS 26.0, *) {
            // UIGlassEffect renders its own specular rim.
        } else {
            borderLayer.fillColor = UIColor.clear.cgColor
            borderLayer.lineWidth = 0.5
            layer.addSublayer(borderLayer)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let radius = min(bounds.width, bounds.height) * 0.5
        effectView.layer.cornerRadius = radius
        effectView.layer.cornerCurve = .continuous
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath

        if borderLayer.superlayer != nil {
            borderLayer.frame = bounds
            borderLayer.path = UIBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), cornerRadius: radius).cgPath
            borderLayer.strokeColor = UIColor.label.withAlphaComponent(0.14).cgColor
        }
    }
}

/// Horizontal scroll view with subtle left/right alpha fade masks when content extends beyond bounds.
@MainActor
final class FadedHorizontalScrollView: UIScrollView {
    private let fadeMask = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = true
        delaysContentTouches = false
        canCancelContentTouches = true

        fadeMask.startPoint = CGPoint(x: 0, y: 0.5)
        fadeMask.endPoint = CGPoint(x: 1, y: 0.5)
        layer.mask = fadeMask
    }

    required init?(coder: NSCoder) { nil }

    override func touchesShouldCancel(in view: UIView) -> Bool {
        if view is UIControl { return true }
        return super.touchesShouldCancel(in: view)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateFadeMask()
    }

    override var contentOffset: CGPoint {
        didSet { updateFadeMask() }
    }

    private func updateFadeMask() {
        guard bounds.width > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = bounds
        let maxOffsetX = max(0, contentSize.width - bounds.width)
        let fadeWidth = min(18.0, bounds.width * 0.12)
        let leftRatio = (contentOffset.x > 2 && maxOffsetX > 1) ? NSNumber(value: Double(fadeWidth / bounds.width)) : 0
        let rightRatio = (contentOffset.x < maxOffsetX - 2 && maxOffsetX > 1)
            ? NSNumber(value: Double(1.0 - fadeWidth / bounds.width))
            : 1

        let clear = UIColor.clear.cgColor
        let opaque = UIColor.black.cgColor
        fadeMask.colors = [
            leftRatio.doubleValue > 0 ? clear : opaque,
            opaque,
            opaque,
            rightRatio.doubleValue < 1 ? clear : opaque,
        ]
        fadeMask.locations = [0, leftRatio, rightRatio, 1]
        CATransaction.commit()
    }
}

/// Expanded floating circular virtual joystick D-pad rendered above the keyboard window.
@MainActor
final class VirtualDPadOverlayView: UIView {
    static let diameter: CGFloat = 152
    static let maxThumbOffset: CGFloat = 46

    var onDirectionTrigger: ((VirtualDPadDirection, GhosttyMods) -> Void)?
    var onCaptureModifiers: (() -> GhosttyMods)?
    var onConsumeModifiers: (() -> Void)?
    var onRequestDismiss: (() -> Void)?

    private let circleGlass = FloatingGlassCapsuleView(interactive: false)
    private let sectorHighlightLayer = CAShapeLayer()
    private let crossHairLayer = CAShapeLayer()
    private let thumbView = UIView()
    private var arrowViews: [VirtualDPadDirection: UIImageView] = [:]

    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let impactHaptic = UIImpactFeedbackGenerator(style: .light)

    private(set) var activeDirection: VirtualDPadDirection?
    private var activeDistance: CGFloat = 0
    private var activeModifiers: GhosttyMods = 0
    private var repeatTimer: Timer?
    private var autoDismissTimer: Timer?
    private var usedModifiersInGesture = false
    private(set) var isTransientMode = false

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.diameter, height: Self.diameter))
        backgroundColor = .clear
        isUserInteractionEnabled = true

        circleGlass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(circleGlass)
        NSLayoutConstraint.activate([
            circleGlass.leadingAnchor.constraint(equalTo: leadingAnchor),
            circleGlass.trailingAnchor.constraint(equalTo: trailingAnchor),
            circleGlass.topAnchor.constraint(equalTo: topAnchor),
            circleGlass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        sectorHighlightLayer.fillColor = UIColor.tintColor.withAlphaComponent(0.22).cgColor
        circleGlass.contentView.layer.addSublayer(sectorHighlightLayer)

        crossHairLayer.strokeColor = UIColor.label.withAlphaComponent(0.10).cgColor
        crossHairLayer.lineWidth = 1
        crossHairLayer.fillColor = UIColor.clear.cgColor
        circleGlass.contentView.layer.addSublayer(crossHairLayer)

        let arrowConfig = UIImage.SymbolConfiguration(pointSize: 16, weight: .bold)
        for dir in VirtualDPadDirection.allCases {
            let iv = UIImageView(image: UIImage(systemName: dir.symbolName, withConfiguration: arrowConfig))
            iv.tintColor = .secondaryLabel
            iv.contentMode = .center
            iv.frame = CGRect(x: 0, y: 0, width: 28, height: 28)
            circleGlass.contentView.addSubview(iv)
            arrowViews[dir] = iv
        }

        thumbView.frame = CGRect(x: 0, y: 0, width: 42, height: 42)
        thumbView.layer.cornerRadius = 21
        thumbView.backgroundColor = UIColor.label.withAlphaComponent(0.14)
        thumbView.layer.borderWidth = 1
        thumbView.layer.borderColor = UIColor.label.withAlphaComponent(0.22).cgColor
        circleGlass.contentView.addSubview(thumbView)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let arrowRadius: CGFloat = bounds.width * 0.34
        arrowViews[.up]?.center = CGPoint(x: center.x, y: center.y - arrowRadius)
        arrowViews[.down]?.center = CGPoint(x: center.x, y: center.y + arrowRadius)
        arrowViews[.left]?.center = CGPoint(x: center.x - arrowRadius, y: center.y)
        arrowViews[.right]?.center = CGPoint(x: center.x + arrowRadius, y: center.y)

        // Subtle diagonal X dividers delineating the 4 directional sectors.
        let r = bounds.width * 0.44
        let inner: CGFloat = 20
        let path = UIBezierPath()
        for angle in [CGFloat.pi * 0.25, CGFloat.pi * 0.75, CGFloat.pi * 1.25, CGFloat.pi * 1.75] {
            path.move(to: CGPoint(x: center.x + cos(angle) * inner, y: center.y + sin(angle) * inner))
            path.addLine(to: CGPoint(x: center.x + cos(angle) * r, y: center.y + sin(angle) * r))
        }
        crossHairLayer.frame = bounds
        crossHairLayer.path = path.cgPath

        sectorHighlightLayer.frame = bounds
        updateSectorHighlight()
        if activeDirection == nil {
            thumbView.center = center
        }
    }

    func prepareForTouchDown(modifiers: GhosttyMods) {
        isTransientMode = false
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
        activeModifiers = modifiers
        usedModifiersInGesture = false
        activeDirection = nil
        activeDistance = 0
        selectionHaptic.prepare()
        impactHaptic.impactOccurred(intensity: 0.7)
        resetThumbVisuals(animated: false)
    }

    func enterTransientInteractiveMode(timeout: TimeInterval = 2.8) {
        isTransientMode = true
        stopRepeat()
        activeDirection = nil
        activeDistance = 0
        resetThumbVisuals(animated: true)
        scheduleAutoDismiss(after: timeout)
    }

    func updateDrag(pointInSelf point: CGPoint) {
        let dx = point.x - bounds.midX
        let dy = point.y - bounds.midY
        updateDrag(dx: dx, dy: dy)
    }

    func updateDrag(dx: CGFloat, dy: CGFloat) {
        let distance = hypot(dx, dy)
        activeDistance = distance

        // Move thumb nub smoothly within the outer ring.
        let clamped = min(distance, Self.maxThumbOffset)
        let angle = atan2(dy, dx)
        let offsetX = distance > 0.01 ? cos(angle) * clamped : 0
        let offsetY = distance > 0.01 ? sin(angle) * clamped : 0
        thumbView.center = CGPoint(x: bounds.midX + offsetX, y: bounds.midY + offsetY)

        let nextDirection = VirtualDPadDirection.resolve(dx: dx, dy: dy)
        if nextDirection != activeDirection {
            activeDirection = nextDirection
            updateDirectionVisuals()
            stopRepeat()
            if let dir = nextDirection {
                fireDirection(dir)
                startInitialRepeatTimer(for: dir)
            }
        }
    }

    func endCurrentDrag(shouldConsumeModifiers: Bool) {
        stopRepeat()
        activeDirection = nil
        activeDistance = 0
        updateDirectionVisuals()
        resetThumbVisuals(animated: true)
        if shouldConsumeModifiers, usedModifiersInGesture {
            onConsumeModifiers?()
            usedModifiersInGesture = false
        }
    }

    func cancelAllTimers() {
        stopRepeat()
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
    }

    // MARK: - Direct touches on the expanded pad (when opened via quick tap)

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isTransientMode, let touch = touches.first else { return }
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
        activeModifiers = onCaptureModifiers?() ?? 0
        usedModifiersInGesture = false
        selectionHaptic.prepare()
        let pt = touch.location(in: self)
        // Treat taps inside any quadrant (even closer to center) as immediate directional triggers.
        let dx = pt.x - bounds.midX
        let dy = pt.y - bounds.midY
        if let dir = VirtualDPadDirection.resolve(dx: dx, dy: dy, deadzone: 12) {
            activeDirection = dir
            activeDistance = hypot(dx, dy)
            updateDrag(dx: dx, dy: dy)
            // Ensure immediate trigger even if resolve(deadzone: 16) in updateDrag returned nil.
            if activeDirection == nil {
                activeDirection = dir
                updateDirectionVisuals()
                fireDirection(dir)
                startInitialRepeatTimer(for: dir)
            }
        } else {
            updateDrag(dx: dx, dy: dy)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isTransientMode, let touch = touches.first else { return }
        updateDrag(pointInSelf: touch.location(in: self))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isTransientMode else { return }
        endCurrentDrag(shouldConsumeModifiers: true)
        scheduleAutoDismiss(after: 2.4)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isTransientMode else { return }
        endCurrentDrag(shouldConsumeModifiers: false)
        scheduleAutoDismiss(after: 2.4)
    }

    // MARK: - Helpers

    private func fireDirection(_ direction: VirtualDPadDirection) {
        if activeModifiers != 0 {
            usedModifiersInGesture = true
        }
        selectionHaptic.selectionChanged()
        onDirectionTrigger?(direction, activeModifiers)
    }

    private func startInitialRepeatTimer(for direction: VirtualDPadDirection) {
        stopRepeat()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.30, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.continueRepeat(expectedDirection: direction)
            }
        }
    }

    private func continueRepeat(expectedDirection: VirtualDPadDirection) {
        guard activeDirection == expectedDirection else { return }
        fireDirection(expectedDirection)
        let interval = VirtualDPadDirection.repeatInterval(distance: activeDistance)
        repeatTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.continueRepeat(expectedDirection: expectedDirection)
            }
        }
    }

    private func stopRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    private func scheduleAutoDismiss(after delay: TimeInterval) {
        autoDismissTimer?.invalidate()
        autoDismissTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onRequestDismiss?()
            }
        }
    }

    private func updateDirectionVisuals() {
        for (dir, iv) in arrowViews {
            let active = (dir == activeDirection)
            iv.tintColor = active ? .tintColor : .secondaryLabel
            iv.transform = active ? CGAffineTransform(scaleX: 1.24, y: 1.24) : .identity
        }
        thumbView.backgroundColor = activeDirection != nil
            ? UIColor.tintColor.withAlphaComponent(0.32)
            : UIColor.label.withAlphaComponent(0.14)
        thumbView.layer.borderColor = activeDirection != nil
            ? UIColor.tintColor.withAlphaComponent(0.65).cgColor
            : UIColor.label.withAlphaComponent(0.22).cgColor
        updateSectorHighlight()
    }

    private func updateSectorHighlight() {
        guard let dir = activeDirection else {
            sectorHighlightLayer.path = nil
            return
        }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = bounds.width * 0.48
        let startAngle: CGFloat
        let endAngle: CGFloat
        switch dir {
        case .right:
            startAngle = -.pi * 0.25
            endAngle = .pi * 0.25
        case .down:
            startAngle = .pi * 0.25
            endAngle = .pi * 0.75
        case .left:
            startAngle = .pi * 0.75
            endAngle = .pi * 1.25
        case .up:
            startAngle = -.pi * 0.75
            endAngle = -.pi * 0.25
        }
        let wedge = UIBezierPath()
        wedge.move(to: center)
        wedge.addArc(withCenter: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
        wedge.close()
        sectorHighlightLayer.path = wedge.cgPath
    }

    private func resetThumbVisuals(animated: Bool) {
        let work = {
            self.thumbView.center = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
            self.updateDirectionVisuals()
        }
        if animated {
            UIView.animate(
                withDuration: 0.18,
                delay: 0,
                usingSpringWithDamping: 0.72,
                initialSpringVelocity: 0.4,
                options: [.allowUserInteraction],
                animations: work
            )
        } else {
            work()
        }
    }
}

/// Transparent full-window backdrop used only while the expanded D-pad is in quick-tap transient mode,
/// so tapping anywhere outside smoothly closes the pad.
@MainActor
private final class VirtualDPadBackdropView: UIView {
    weak var padView: VirtualDPadOverlayView?
    var onTapOutside: (() -> Void)?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let padView {
            let ptInPad = convert(point, to: padView)
            if padView.bounds.contains(ptInPad) {
                return padView.hitTest(ptInPad, with: event) ?? padView
            }
        }
        return self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        onTapOutside?()
    }
}

/// Compact D-pad button docked in the right accessory capsule that expands into a floating
/// virtual joystick on press-and-drag, or stays open briefly on quick tap.
@MainActor
final class VirtualDPadButton: UIControl {
    var onDirectionTrigger: ((VirtualDPadDirection, GhosttyMods) -> Void)?
    var onCaptureModifiers: (() -> GhosttyMods)?
    var onConsumeModifiers: (() -> Void)?

    private let iconView = UIImageView()
    private var backdropView: VirtualDPadBackdropView?
    private var overlayView: VirtualDPadOverlayView?
    private var touchStartPoint: CGPoint = .zero
    private var touchStartTime: TimeInterval = 0
    private var didTriggerDuringHold = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        accessibilityLabel = "Arrow Pad"
        accessibilityHint = "Hold and slide for arrow keys, or tap briefly to expand"

        let config = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)
        iconView.image = UIImage(systemName: "dpad", withConfiguration: config)
            ?? UIImage(systemName: "circle.grid.cross", withConfiguration: config)
        iconView.tintColor = .label
        iconView.contentMode = .center
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func removeFromSuperview() {
        dismissOverlay(animated: false)
        super.removeFromSuperview()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        if overlayView != nil {
            dismissOverlay(animated: false)
        }
        guard let hostWindow = window else { return }

        touchStartTime = touch.timestamp
        didTriggerDuringHold = false
        touchStartPoint = touch.location(in: hostWindow)

        let pad = VirtualDPadOverlayView()
        pad.onDirectionTrigger = { [weak self] dir, mods in
            self?.didTriggerDuringHold = true
            self?.onDirectionTrigger?(dir, mods)
        }
        pad.onCaptureModifiers = onCaptureModifiers
        pad.onConsumeModifiers = onConsumeModifiers
        pad.onRequestDismiss = { [weak self] in
            self?.dismissOverlay(animated: true)
        }

        // Anchor above the button, clamped nicely inside safe bounds so it never clips off the right edge.
        let buttonCenter = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: hostWindow)
        let half = VirtualDPadOverlayView.diameter * 0.5
        let margin: CGFloat = 14
        let clampedX = min(
            max(buttonCenter.x - 18, half + margin),
            hostWindow.bounds.width - half - margin
        )
        let clampedY = max(
            buttonCenter.y - half - 14,
            hostWindow.safeAreaInsets.top + half + margin
        )
        pad.center = CGPoint(x: clampedX, y: clampedY)
        pad.transform = CGAffineTransform(scaleX: 0.32, y: 0.32)
        pad.alpha = 0

        let backdrop = VirtualDPadBackdropView(frame: hostWindow.bounds)
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.isUserInteractionEnabled = false // During direct hold-drag, VirtualDPadButton owns the touch.
        backdrop.padView = pad
        backdrop.onTapOutside = { [weak self] in
            self?.dismissOverlay(animated: true)
        }
        backdrop.addSubview(pad)
        hostWindow.addSubview(backdrop)

        backdropView = backdrop
        overlayView = pad
        iconView.tintColor = .tintColor

        let capturedMods = onCaptureModifiers?() ?? 0
        pad.prepareForTouchDown(modifiers: capturedMods)

        UIView.animate(
            withDuration: 0.22,
            delay: 0,
            usingSpringWithDamping: 0.72,
            initialSpringVelocity: 0.7,
            options: [.allowUserInteraction]
        ) {
            pad.transform = .identity
            pad.alpha = 1
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first, let hostWindow = window, let pad = overlayView else { return }
        let current = touch.location(in: hostWindow)
        // Track relative to the initial thumb touchdown so moving immediately feels natural like a joystick.
        let dx = current.x - touchStartPoint.x
        let dy = current.y - touchStartPoint.y
        pad.updateDrag(dx: dx, dy: dy)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let pad = overlayView else { return }
        let elapsed = (touches.first?.timestamp ?? touchStartTime) - touchStartTime
        if !didTriggerDuringHold && elapsed < 0.28 {
            // Quick tap -> keep expanded briefly so the user can tap or slide on the pad.
            backdropView?.isUserInteractionEnabled = true
            pad.enterTransientInteractiveMode(timeout: 2.8)
            iconView.tintColor = .tintColor
        } else {
            pad.endCurrentDrag(shouldConsumeModifiers: true)
            dismissOverlay(animated: true)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        overlayView?.endCurrentDrag(shouldConsumeModifiers: false)
        dismissOverlay(animated: true)
    }

    func dismissOverlay(animated: Bool) {
        iconView.tintColor = .label
        guard let pad = overlayView, let backdrop = backdropView else { return }
        pad.cancelAllTimers()
        overlayView = nil
        backdropView = nil

        if animated {
            backdrop.isUserInteractionEnabled = false
            UIView.animate(
                withDuration: 0.16,
                delay: 0,
                options: [.curveEaseIn]
            ) {
                pad.transform = CGAffineTransform(scaleX: 0.35, y: 0.35)
                pad.alpha = 0
            } completion: { _ in
                backdrop.removeFromSuperview()
            }
        } else {
            backdrop.removeFromSuperview()
        }
    }
}

/// Three-capsule floating terminal input accessory bar docked above the iOS software keyboard:
/// - Left capsule: Command Palette (`⌘`)
/// - Center capsule: Horizontally scrollable terminal control keys + common programming symbols
/// - Right capsule: Virtual D-pad joystick + Dismiss Keyboard
@MainActor
final class TerminalAccessoryToolbar: UIInputView {
    static let programmingSymbols: [String] = [
        "/", "-", "|", "~", "_", ":", ".", "$", "&", "\\",
        "\"", "'", "(", ")", "[", "]", "{", "}", "<", ">",
    ]

    private weak var target: iOSTerminalInputRenderView?
    private var ctrlButton: UIButton?
    private var altButton: UIButton?
    private var shiftButton: UIButton?
    private var dpadButton: VirtualDPadButton?

    init(target: iOSTerminalInputRenderView) {
        self.target = target
        super.init(frame: CGRect(x: 0, y: 0, width: 390, height: 54), inputViewStyle: .default)
        allowsSelfSizing = true
        backgroundColor = .clear
        buildUI()
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 54)
    }

    func updateModifiers(ctrl: Bool, alt: Bool, shift: Bool) {
        styleToggle(ctrlButton, active: ctrl)
        styleToggle(altButton, active: alt)
        styleToggle(shiftButton, active: shift)
    }

    func dismissTransientOverlays() {
        dpadButton?.dismissOverlay(animated: false)
    }

    private func buildUI() {
        // 1. Left capsule: Command Palette (`⌘`)
        let leftCapsule = FloatingGlassCapsuleView()
        leftCapsule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(leftCapsule)

        let paletteBtn = makeIconButton(
            systemName: "command",
            pointSize: 17,
            weight: .medium,
            accessibilityLabel: "Command Palette"
        ) { [weak self] in
            self?.dismissTransientOverlays()
            self?.target?.openCommandPalette(startInGoToPane: false)
        }
        paletteBtn.translatesAutoresizingMaskIntoConstraints = false
        leftCapsule.contentView.addSubview(paletteBtn)
        NSLayoutConstraint.activate([
            paletteBtn.leadingAnchor.constraint(equalTo: leftCapsule.contentView.leadingAnchor),
            paletteBtn.trailingAnchor.constraint(equalTo: leftCapsule.contentView.trailingAnchor),
            paletteBtn.topAnchor.constraint(equalTo: leftCapsule.contentView.topAnchor),
            paletteBtn.bottomAnchor.constraint(equalTo: leftCapsule.contentView.bottomAnchor),
        ])

        // 2. Center capsule: Scrollable control keys + programming symbols
        // Keep glass non-interactive on the scrollable pill so UIScrollView owns horizontal pan gestures cleanly.
        let centerCapsule = FloatingGlassCapsuleView(interactive: false)
        centerCapsule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(centerCapsule)

        let scroll = FadedHorizontalScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        centerCapsule.contentView.addSubview(scroll)

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 2
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: centerCapsule.contentView.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: centerCapsule.contentView.trailingAnchor, constant: -4),
            scroll.topAnchor.constraint(equalTo: centerCapsule.contentView.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: centerCapsule.contentView.bottomAnchor),

            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])

        // Core terminal keys (matching compact symbol style, with slight peek of scrollable keys at right edge)
        stack.addArrangedSubview(makeIconButton(
            systemName: "escape",
            pointSize: 16,
            weight: .medium,
            width: 35,
            accessibilityLabel: "Escape"
        ) { [weak self] in
            self?.target?.sendSpecialKey(GHOSTTY_KEY_ESCAPE)
        })

        let ctrl = makeIconButton(
            systemName: "control",
            pointSize: 16,
            weight: .medium,
            width: 35,
            accessibilityLabel: "Control"
        ) { [weak self] in
            self?.target?.toggleStickyCtrl()
        }
        ctrlButton = ctrl
        stack.addArrangedSubview(ctrl)

        let alt = makeIconButton(
            systemName: "option",
            pointSize: 16,
            weight: .medium,
            width: 35,
            accessibilityLabel: "Option"
        ) { [weak self] in
            self?.target?.toggleStickyAlt()
        }
        altButton = alt
        stack.addArrangedSubview(alt)

        let shift = makeIconButton(
            systemName: "shift",
            pointSize: 16,
            weight: .medium,
            width: 35,
            accessibilityLabel: "Shift"
        ) { [weak self] in
            self?.target?.toggleStickyShift()
        }
        shiftButton = shift
        stack.addArrangedSubview(shift)

        stack.addArrangedSubview(makeIconButton(
            systemName: "arrow.right.to.line",
            pointSize: 15,
            weight: .medium,
            width: 35,
            accessibilityLabel: "Tab"
        ) { [weak self] in
            self?.target?.sendSpecialKey(GHOSTTY_KEY_TAB)
        })

        stack.addArrangedSubview(makeDivider())

        // Quick shortcuts
        stack.addArrangedSubview(makeTextKeyButton("^C", width: 38, accessibilityLabel: "Control C") { [weak self] in
            self?.target?.sendCtrlLetter("c")
        })
        stack.addArrangedSubview(makeTextKeyButton("^D", width: 38, accessibilityLabel: "Control D") { [weak self] in
            self?.target?.sendCtrlLetter("d")
        })
        stack.addArrangedSubview(makeIconButton(
            systemName: "doc.on.clipboard",
            pointSize: 15,
            weight: .medium,
            width: 38,
            accessibilityLabel: "Paste"
        ) { [weak self] in
            self?.target?.pasteFromClipboard()
        })

        stack.addArrangedSubview(makeDivider())

        // Common programming symbols
        for symbol in Self.programmingSymbols {
            stack.addArrangedSubview(makeTextKeyButton(symbol, width: 34, accessibilityLabel: symbol) { [weak self] in
                self?.target?.insertText(symbol)
            })
        }

        // 3. Right capsule: Virtual D-pad joystick + Dismiss Keyboard
        let rightCapsule = FloatingGlassCapsuleView()
        rightCapsule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rightCapsule)

        let dpad = VirtualDPadButton()
        dpad.translatesAutoresizingMaskIntoConstraints = false
        dpad.onCaptureModifiers = { [weak self] in
            self?.target?.activeStickyModifiers() ?? 0
        }
        dpad.onDirectionTrigger = { [weak self] direction, modifiers in
            self?.target?.sendSpecialKey(direction.ghosttyKey, modifiers: modifiers, clearModifiers: false)
        }
        dpad.onConsumeModifiers = { [weak self] in
            self?.target?.clearStickyModifiers()
        }
        dpadButton = dpad

        let hideKb = makeIconButton(
            systemName: "keyboard.chevron.compact.down",
            pointSize: 17,
            weight: .medium,
            accessibilityLabel: "Hide Keyboard"
        ) { [weak self] in
            self?.dismissTransientOverlays()
            _ = self?.target?.resignFirstResponder()
        }
        hideKb.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = UIStackView(arrangedSubviews: [dpad, hideKb])
        rightStack.axis = .horizontal
        rightStack.distribution = .fillEqually
        rightStack.spacing = 0
        rightStack.translatesAutoresizingMaskIntoConstraints = false
        rightCapsule.contentView.addSubview(rightStack)

        NSLayoutConstraint.activate([
            rightStack.leadingAnchor.constraint(equalTo: rightCapsule.contentView.leadingAnchor, constant: 2),
            rightStack.trailingAnchor.constraint(equalTo: rightCapsule.contentView.trailingAnchor, constant: -2),
            rightStack.topAnchor.constraint(equalTo: rightCapsule.contentView.topAnchor),
            rightStack.bottomAnchor.constraint(equalTo: rightCapsule.contentView.bottomAnchor),
        ])

        // Top-level capsule layout
        NSLayoutConstraint.activate([
            leftCapsule.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 8),
            leftCapsule.centerYAnchor.constraint(equalTo: centerYAnchor),
            leftCapsule.widthAnchor.constraint(equalToConstant: 44),
            leftCapsule.heightAnchor.constraint(equalToConstant: 44),

            rightCapsule.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8),
            rightCapsule.centerYAnchor.constraint(equalTo: centerYAnchor),
            rightCapsule.widthAnchor.constraint(equalToConstant: 86),
            rightCapsule.heightAnchor.constraint(equalToConstant: 44),

            centerCapsule.leadingAnchor.constraint(equalTo: leftCapsule.trailingAnchor, constant: 8),
            centerCapsule.trailingAnchor.constraint(equalTo: rightCapsule.leadingAnchor, constant: -8),
            centerCapsule.centerYAnchor.constraint(equalTo: centerYAnchor),
            centerCapsule.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    private func makeIconButton(
        systemName: String,
        pointSize: CGFloat,
        weight: UIImage.SymbolWeight,
        width: CGFloat? = nil,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(
            systemName: systemName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        )
        config.baseForegroundColor = .label
        config.contentInsets = .zero
        config.cornerStyle = .capsule

        let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        button.accessibilityLabel = accessibilityLabel
        button.translatesAutoresizingMaskIntoConstraints = false
        if let width {
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: width),
                button.heightAnchor.constraint(equalToConstant: 36),
            ])
        }
        return button
    }

    private func makeTextKeyButton(
        _ title: String,
        width: CGFloat,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> UIButton {
        var config = UIButton.Configuration.plain()
        var attr = AttributedString(title)
        attr.font = .monospacedSystemFont(ofSize: 15, weight: .medium)
        config.attributedTitle = attr
        config.baseForegroundColor = .label
        config.contentInsets = .zero
        config.cornerStyle = .capsule

        let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        button.accessibilityLabel = accessibilityLabel
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: width),
            button.heightAnchor.constraint(equalToConstant: 36),
        ])
        return button
    }

    private func makeDivider() -> UIView {
        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        let line = UIView()
        line.backgroundColor = UIColor.separator.withAlphaComponent(0.55)
        line.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(line)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 8),
            container.heightAnchor.constraint(equalToConstant: 24),
            line.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            line.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            line.widthAnchor.constraint(equalToConstant: 1),
            line.heightAnchor.constraint(equalToConstant: 18),
        ])
        return container
    }

    private func styleToggle(_ button: UIButton?, active: Bool) {
        guard let button, var config = button.configuration else { return }
        config.background.backgroundColor = active ? UIColor.tintColor : .clear
        config.baseForegroundColor = active ? .white : .label
        button.configuration = config
    }
}
