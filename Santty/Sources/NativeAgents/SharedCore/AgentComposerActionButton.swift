import SwiftUI

/// Single source of truth for the Agent Composer circular Send / Stop button styling
/// shared between macOS (`AgentComposerView`) and iOS (`MobileAgentPaneView`).
enum AgentComposerActionButtonTokens {
    static let baseDiameter: CGFloat = 28

    // Stop (busy) state — dark circular pill with subtle rim, rounded square stop glyph,
    // and animated `BorderBeam` Metal shader perimeter.
    static let stopBackgroundWhite: CGFloat = 0.135
    static let stopBorderAlpha: CGFloat = 0.055
    static let stopBorderWidth: CGFloat = 0.7
    static let stopGlyphWhite: CGFloat = 0.71

    static func stopGlyphSide(scale: CGFloat) -> CGFloat {
        max(8, (10 * scale).rounded())
    }

    static func stopGlyphCornerRadius(scale: CGFloat) -> CGFloat {
        max(1.5, 1.8 * scale)
    }

    // Send (idle) state — high-contrast circular pill with arrow.up glyph.
    static let sendBackgroundEnabledAlpha: CGFloat = 0.94
    static let sendBackgroundDisabledAlpha: CGFloat = 0.28
}

/// Cross-platform SwiftUI Send / Stop composer button matching macOS `AgentComposerView`
/// pixel-for-pixel, including the animated `BorderBeam` perimeter while streaming/busy.
struct AgentComposerActionButton: View {
    let isBusy: Bool
    let canSend: Bool
    var diameter: CGFloat = 30
    let onSend: () -> Void
    let onStop: () -> Void

    private var scale: CGFloat {
        diameter / AgentComposerActionButtonTokens.baseDiameter
    }

    var body: some View {
        Button {
            if isBusy {
                onStop()
            } else if canSend {
                onSend()
            }
        } label: {
            ZStack {
                if isBusy {
                    Circle()
                        .fill(Color(white: AgentComposerActionButtonTokens.stopBackgroundWhite))
                    Circle()
                        .strokeBorder(
                            Color.white.opacity(AgentComposerActionButtonTokens.stopBorderAlpha),
                            lineWidth: AgentComposerActionButtonTokens.stopBorderWidth
                        )
                    BorderBeam(cornerRadius: diameter / 2)
                        .clipShape(Circle())
                    RoundedRectangle(
                        cornerRadius: AgentComposerActionButtonTokens.stopGlyphCornerRadius(scale: scale),
                        style: .continuous
                    )
                    .fill(Color(white: AgentComposerActionButtonTokens.stopGlyphWhite))
                    .frame(
                        width: AgentComposerActionButtonTokens.stopGlyphSide(scale: scale),
                        height: AgentComposerActionButtonTokens.stopGlyphSide(scale: scale)
                    )
                } else {
                    Circle()
                        .fill(
                            Color.white.opacity(
                                canSend
                                    ? AgentComposerActionButtonTokens.sendBackgroundEnabledAlpha
                                    : AgentComposerActionButtonTokens.sendBackgroundDisabledAlpha
                            )
                        )
                    Image(systemName: "arrow.up")
                        .font(.system(size: max(12, (13.5 * scale).rounded()), weight: .semibold))
                        .foregroundStyle(.black)
                }
            }
            .frame(width: diameter, height: diameter)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!isBusy && !canSend)
        .accessibilityLabel(isBusy ? "Stop" : "Send")
    }
}
