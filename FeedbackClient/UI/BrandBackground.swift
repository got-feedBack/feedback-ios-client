// BrandBackground.swift
// FeedbackClient
//
// Shared two-layer dark background for the restyled Settings/Connecting screens:
// a radial glow plus the decorative "ribbon lines" motif. Both layers are static
// (not animated) per the design handoff, even though the feedBack web app's own
// version of this background is a live canvas animation.

import SwiftUI

/// Full-bleed dark background. Sits behind all screen content.
///
/// - Parameter ribbonOpacity: varies per screen per the handoff — 0.4 on the
///   Configuration screen, 0.25 on Loading/Connection Failed (lower so the ribbon
///   doesn't compete with centered content).
/// - Parameter glowCenterY: vertical glow center as a fraction of height. The mock
///   spec's 0.38 (slightly above true center) reads well on the Configuration
///   screen, where content is top-anchored — but Loading/Connection Failed center
///   their content at true 50%, so the glow should match that instead of the
///   mock's literal value, or the brightest point of the glow visibly drifts away
///   from the waveform/icon it's supposed to sit behind.
struct BrandBackground: View {
    var ribbonOpacity: Double
    var glowCenterY: Double = 0.5

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            // Elliptical radial glow, ~70% of width × 55% of height. RadialGradient
            // itself only describes a circle, so the glow is drawn as a circle whose
            // diameter matches the target width, then squashed vertically to the
            // target height — the resulting ellipse has the correct extents in each
            // axis independent of the container's own aspect ratio.
            let ellipseW = w * 0.70
            let ellipseH = h * 0.55

            ZStack {
                Color.brandBgBase

                RadialGradient(
                    gradient: Gradient(stops: [
                        .init(color: .brandGlowCenter, location: 0),
                        .init(color: .brandGlowMid, location: 0.45),
                        .init(color: .brandGlowEdge, location: 1.0),
                    ]),
                    center: .center,
                    startRadius: 0,
                    endRadius: ellipseW / 2
                )
                .frame(width: ellipseW, height: ellipseW)
                .scaleEffect(x: 1, y: ellipseH / ellipseW)
                .position(x: w * 0.5, y: h * glowCenterY)

                Image("RibbonLines")
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: w, height: h)
                    .clipped()
                    .opacity(ribbonOpacity)
            }
            .frame(width: w, height: h)
            .clipped()
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}

// MARK: - Preview

#Preview {
    BrandBackground(ribbonOpacity: 0.4)
}
