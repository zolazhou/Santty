import SwiftUI

#if canImport(AppKit)
import AppKit

extension NSView {
    /// Call after setting the host layer's corner radius.
    func setBorderBeam(_ active: Bool) {
        let existing = subviews.first { $0 is BorderBeamView } as? BorderBeamView
        guard active else {
            existing?.removeFromSuperview()
            return
        }
        let radius = layer?.cornerRadius ?? 0
        if let existing {
            if existing.rootView.cornerRadius != radius {
                existing.rootView = BorderBeam(cornerRadius: radius)
            }
            return
        }
        let beam = BorderBeamView(rootView: BorderBeam(cornerRadius: radius))
        beam.sizingOptions = []
        beam.frame = bounds
        beam.autoresizingMask = [.width, .height]
        addSubview(beam)
    }
}

final class BorderBeamView: NSHostingView<BorderBeam> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#endif

struct BorderBeam: View {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            if reduceMotion {
                beam(phase: 0)
            } else {
                let circle = size.width == size.height && cornerRadius >= size.width / 2
                TimelineView(.animation) { _ in
                    // Reattaching a pane must not start another repeating rotation.
                    let phase = (CACurrentMediaTime() / (circle ? 1.96 : 5)).truncatingRemainder(dividingBy: 1)
                    if circle {
                        beam(phase: 0).rotationEffect(.degrees(360 * phase))
                    } else {
                        beam(phase: phase)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func beam(phase: Double) -> some View {
        Rectangle().fill(ShaderLibrary.borderBeam(.boundingRect, .float(cornerRadius), .float(phase)))
    }
}
