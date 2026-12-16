import SwiftUI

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

struct BorderBeam: View {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinning = false

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            if reduceMotion {
                beam(phase: 0)
            } else if size.width == size.height && cornerRadius >= size.width / 2 {
                // A circle can rotate a single rendered frame.
                beam(phase: 0)
                    .rotationEffect(.degrees(spinning ? 360 : 0))
                    .onAppear {
                        withAnimation(.linear(duration: 1.96).repeatForever(autoreverses: false)) {
                            spinning = true
                        }
                    }
                    .onDisappear { spinning = false }
            } else {
                TimelineView(.animation) { tick in
                    let phase = (tick.date.timeIntervalSinceReferenceDate / 5).truncatingRemainder(dividingBy: 1)
                    beam(phase: phase)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func beam(phase: Double) -> some View {
        Rectangle().fill(ShaderLibrary.borderBeam(.boundingRect, .float(cornerRadius), .float(phase)))
    }
}

final class BorderBeamView: NSHostingView<BorderBeam> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
