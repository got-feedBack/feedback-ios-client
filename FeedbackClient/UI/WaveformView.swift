// WaveformView.swift
// FeedbackClient
//
// Static loading-screen waveform graphic for ConnectingView's `.connecting` state.
// Not a literal audio meter — bar geometry is transcribed verbatim from the design
// handoff's `waveform-data.json` (a manual trace of the feedBack web app's own
// canvas-drawn waveform visual, which has no exportable static asset).

import SwiftUI

struct WaveformView: View {

    /// (x offset, height), both in the source viewBox's coordinate space
    /// (0 0 289.8 56). Transcribed bar-for-bar from `waveform-data.json`.
    private static let bars: [(x: CGFloat, h: CGFloat)] = [
        (0, 16.8), (4.8, 26.8), (9.3, 19.5), (14.1, 13.6),
        (18.6, 30.9), (23.2, 29.5), (27.7, 19.5), (32.5, 26.8),
        (37, 35), (41.8, 31.4), (46.4, 14.1), (50.9, 35.9),
        (55.5, 44.1), (60.2, 20), (64.8, 27.7), (69.5, 48.6),
        (74.1, 35), (78.6, 12.3), (83.2, 40.5), (88, 48.6),
        (92.5, 31.4), (97.3, 22.7), (101.8, 50.5), (106.4, 46.8),
        (110.9, 11.4), (115.7, 41.4), (120.2, 50.9), (125, 32.7),
        (129.5, 26.8), (134.3, 43.2), (138.9, 46.8), (143.4, 22.3),
        (148, 28.6), (152.7, 48.6), (157.3, 33.2), (162, 27.7),
        (166.6, 40.5), (171.1, 37.3), (175.7, 23.2), (180.5, 33.2),
        (185, 35), (189.8, 31.4), (194.3, 27.7), (198.9, 29.5),
        (203.4, 32.7), (208.2, 17.7), (212.7, 30.5), (217.5, 26.8),
        (222, 19.5), (226.6, 25), (231.4, 25), (235.9, 20),
        (240.5, 15.9), (245.2, 20.5), (249.8, 18.6), (254.3, 13.2),
        (259.1, 14.1), (263.6, 16.8), (268.4, 10.5), (273, 8.6),
        (277.5, 11.4), (282.3, 8.6), (286.8, 5.9),
    ]

    private static let viewBoxWidth: CGFloat = 289.8
    private static let viewBoxHeight: CGFloat = 56
    private static let barWidth: CGFloat = 3
    private static let barCornerRadius: CGFloat = 1

    /// The handoff displays the waveform at 1.5× the reference geometry (435×84pt).
    var scale: CGFloat = 1.5

    /// Luminosity-travel period — one full sweep of the glow's brightness crest
    /// across the bars. The handoff calls animation here an unspecified
    /// nice-to-have ("gentle opacity breathing"); confirmed wanted, refined to a
    /// luminosity wave that travels side to side rather than a uniform pulse.
    private static let travelPeriod: Double = 1.1
    /// How many brightness crests are visible across the width at once.
    private static let travelCycles: Double = 2.0

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { context, _ in
                let time = timeline.date.timeIntervalSinceReferenceDate

                // Blurred halo underneath, per-bar brightness traveling left to
                // right in sync with a sine sweep — the glow "waves" across the
                // bars rather than pulsing everywhere at once. `.plusLighter`
                // (additive) blending is what makes this read as a bright glow
                // against the dark background rather than just faded color.
                context.drawLayer { layer in
                    layer.blendMode = .plusLighter
                    layer.addFilter(.blur(radius: 12))
                    Self.drawBars(in: &layer, scale: scale) { i, n in
                        let posFrac = Double(i) / Double(max(n - 1, 1))
                        let wavePhase = time / Self.travelPeriod - posFrac * Self.travelCycles
                        let intensity = (sin(wavePhase * 2 * .pi) + 1) / 2 // 0...1
                        return 0.4 + intensity * 0.6
                    }
                }

                // Crisp bars on top, unblurred and at full, true color.
                Self.drawBars(in: &context, scale: scale) { _, _ in 1.0 }
            }
            .frame(width: Self.viewBoxWidth * scale, height: Self.viewBoxHeight * scale)
        }
    }

    private static func drawBars(in context: inout GraphicsContext, scale: CGFloat, opacity: (Int, Int) -> Double) {
        let n = bars.count
        for (i, bar) in bars.enumerated() {
            let t = Double(i) / Double(n - 1)
            let color = lerpColor(waveLeftRGB, waveRightRGB, t)

            let x = bar.x * scale
            let w = barWidth * scale
            let h = bar.h * scale
            let y = (viewBoxHeight * scale - h) / 2
            let rect = CGRect(x: x, y: y, width: w, height: h)
            let path = Path(roundedRect: rect, cornerRadius: barCornerRadius * scale)
            context.fill(path, with: .color(color.opacity(opacity(i, n))))
        }
    }

    // wave.left (#2E63C7) / wave.right (#23C2DE), as 0...1 RGB components. Kept as
    // plain constants (rather than resolving `Color.brandWaveLeft`/`brandWaveRight`
    // at runtime via `Color.resolve(in:)`, which needs iOS 17) so this lerp works
    // down to the project's iOS 16 deployment target.
    private static let waveLeftRGB: (r: Double, g: Double, b: Double) = (0x2E / 255, 0x63 / 255, 0xC7 / 255)
    private static let waveRightRGB: (r: Double, g: Double, b: Double) = (0x23 / 255, 0xC2 / 255, 0xDE / 255)

    /// Per-bar RGB lerp between the two wave colors, matching the design reference's
    /// own JS (`hexToRgb`/`lerp`/`toHex`) exactly so the gradient is bar-for-bar identical.
    private static func lerpColor(_ from: (r: Double, g: Double, b: Double), _ to: (r: Double, g: Double, b: Double), _ t: Double) -> Color {
        Color(
            red: from.r + (to.r - from.r) * t,
            green: from.g + (to.g - from.g) * t,
            blue: from.b + (to.b - from.b) * t
        )
    }
}

// MARK: - Preview

#Preview {
    WaveformView()
        .padding(40)
        .background(Color.brandBgBase)
}
