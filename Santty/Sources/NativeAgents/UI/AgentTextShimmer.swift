import AppKit
import QuartzCore

/// Lightweight GPU-driven CoreAnimation shimmer mask for in-progress Agent timeline
/// status text (e.g. `"Working…"`, `"Thinking…"`, `"Reading vitest.config.ts"`).
///
/// - Sizes its sweep span to the rendered text width inside full-bounds masking so
///   short strings shimmer smoothly without clipping or long dead gaps.
/// - Preserves running phase across frequent 33ms streaming updates unless the text
///   width changes meaningfully.
/// - Suspends immediately when deactivated, detached from a window, or when macOS
///   Reduce Motion is enabled.
@MainActor
final class AgentTextShimmer {
    private static let animationKey = "santty.agent.textShimmer"

    private weak var targetView: NSView?
    private let maskLayer = CAGradientLayer()

    private(set) var isActive = false
    private(set) var isAnimating = false
    private var textWidth: CGFloat = 0
    private var lastAppliedEndRatio: CGFloat = -1
    private var isAttachedToWindow = false

    init(targetView: NSView) {
        self.targetView = targetView
        targetView.wantsLayer = true
        maskLayer.startPoint = CGPoint(x: 0, y: 0.46)
        maskLayer.endPoint = CGPoint(x: 1, y: 0.54)
        maskLayer.colors = [
            NSColor.black.withAlphaComponent(0.42).cgColor,
            NSColor.black.withAlphaComponent(0.42).cgColor,
            NSColor.black.withAlphaComponent(1.0).cgColor,
            NSColor.black.withAlphaComponent(0.42).cgColor,
            NSColor.black.withAlphaComponent(0.42).cgColor,
        ]
    }

    func setActive(_ active: Bool, textWidth: CGFloat = 0) {
        let clampedWidth = max(0, textWidth)
        let changedActive = (isActive != active)
        isActive = active
        self.textWidth = clampedWidth

        if !active {
            if changedActive || isAnimating || targetView?.layer?.mask === maskLayer {
                stopMaskAndAnimation()
            }
            return
        }

        isAttachedToWindow = (targetView?.window != nil)
        syncAnimation(forceRestart: false)
    }

    func updateLayout(textWidth: CGFloat? = nil) {
        if let textWidth {
            self.textWidth = max(0, textWidth)
        }
        guard isActive else { return }
        syncAnimation(forceRestart: false)
    }

    func updateWindowAttachment(isAttached: Bool) {
        isAttachedToWindow = isAttached
        guard isActive else {
            stopMaskAndAnimation()
            return
        }
        if isAttached {
            syncAnimation(forceRestart: false)
        } else {
            stopMaskAndAnimation()
        }
    }

    private func syncAnimation(forceRestart: Bool) {
        guard isActive,
              let view = targetView,
              let hostLayer = view.layer,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else {
            stopMaskAndAnimation()
            return
        }

        // Suspend background CoreAnimation work when detached from a window or hidden.
        let attached = isAttachedToWindow || view.window != nil
        guard attached, !view.isHiddenOrHasHiddenAncestor, view.bounds.width > 1, view.bounds.height > 1 else {
            stopMaskAndAnimation()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.frame = view.bounds
        if hostLayer.mask !== maskLayer {
            hostLayer.mask = maskLayer
        }
        CATransaction.commit()

        let width = view.bounds.width
        let effectiveTextW = textWidth > 0 ? min(width, textWidth + 18) : width
        let endRatio = min(1.0, max(0.10, effectiveTextW / width))

        if !forceRestart,
           isAnimating,
           maskLayer.animation(forKey: Self.animationKey) != nil,
           abs(lastAppliedEndRatio - endRatio) < 0.08 {
            return
        }

        let bandHalf = min(0.26, max(0.065, endRatio * 0.36))
        let startCenter = -bandHalf * 1.4
        let endCenter = endRatio + bandHalf * 1.4

        let fromLocations: [NSNumber] = [
            NSNumber(value: Double(startCenter - bandHalf * 1.5)),
            NSNumber(value: Double(startCenter - bandHalf)),
            NSNumber(value: Double(startCenter)),
            NSNumber(value: Double(startCenter + bandHalf)),
            NSNumber(value: Double(startCenter + bandHalf * 1.5)),
        ]
        let toLocations: [NSNumber] = [
            NSNumber(value: Double(endCenter - bandHalf * 1.5)),
            NSNumber(value: Double(endCenter - bandHalf)),
            NSNumber(value: Double(endCenter)),
            NSNumber(value: Double(endCenter + bandHalf)),
            NSNumber(value: Double(endCenter + bandHalf * 1.5)),
        ]

        maskLayer.locations = fromLocations
        let anim = CABasicAnimation(keyPath: "locations")
        anim.fromValue = fromLocations
        anim.toValue = toLocations
        anim.duration = 1.65
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.isRemovedOnCompletion = false

        maskLayer.removeAnimation(forKey: Self.animationKey)
        maskLayer.add(anim, forKey: Self.animationKey)
        lastAppliedEndRatio = endRatio
        isAnimating = true
    }

    private func stopMaskAndAnimation() {
        maskLayer.removeAnimation(forKey: Self.animationKey)
        if targetView?.layer?.mask === maskLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            targetView?.layer?.mask = nil
            CATransaction.commit()
        }
        isAnimating = false
        lastAppliedEndRatio = -1
    }
}
