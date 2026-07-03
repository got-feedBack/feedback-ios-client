// BrandTheme.swift
// FeedbackClient
//
// Design tokens for the dark-theme restyle of SettingsView and ConnectingView.
// Values are transcribed verbatim from the design handoff at
// `design ref/design_handoff_feedback_client_styling/README.md` — treat as exact.

import SwiftUI

extension Color {

    /// `#RRGGBB` or `#RRGGBBAA` hex string. Malformed input yields black — every call
    /// site below uses a compile-time-constant literal, so this can't fail at runtime.
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        s.removeAll { $0 == "#" }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        let r, g, b, a: UInt64
        switch s.count {
        case 8: (r, g, b, a) = ((v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF)
        default: (r, g, b, a) = ((v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF, 0xFF)
        }
        self.init(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, opacity: Double(a) / 255)
    }

    // MARK: - Background

    static let brandBgBase = Color(hex: "#0A1628")
    static let brandGlowCenter = Color(hex: "#1C3A68")
    static let brandGlowMid = Color(hex: "#10254A")
    static let brandGlowEdge = Color(hex: "#0A1628")

    // MARK: - Accent

    static let brandAccentBlue = Color(hex: "#2E6FF2")
    static let brandAccentError = Color(hex: "#E2596B")

    // MARK: - Text

    static let brandTextPrimary = Color.white
    static let brandTextSecondary = Color.white.opacity(0.85)
    /// Dimmer than `brandTextSecondary` — used only for the Connection Failed body copy.
    static let brandTextSecondaryDim = Color.white.opacity(0.55)
    static let brandTextTertiary = Color.white.opacity(0.45)
    static let brandTextMuted = Color.white.opacity(0.40)
    static let brandTextLink = Color(hex: "#5FA4FF")

    // MARK: - Surfaces

    static let brandSurfaceCard = Color.white.opacity(0.06)
    static let brandSurfaceCardBorder = Color.white.opacity(0.10)
    static let brandSurfaceCardBorderStrong = Color.white.opacity(0.14)
    static let brandSurfaceSecondaryButton = Color.white.opacity(0.08)
    /// Clear Web Cache's fill — dimmer than `brandSurfaceCard`.
    static let brandSurfaceCacheButton = Color.white.opacity(0.04)

    // MARK: - Ribbon (decorative background lines)

    static let brandRibbonPurple = Color(hex: "#8B6FE8")
    static let brandRibbonBlue = Color(hex: "#4F8EF0")
    static let brandRibbonTeal = Color(hex: "#38C8D8")
    static let brandRibbonGreen = Color(hex: "#33C98F")
    static let brandRibbonYellow = Color(hex: "#E8C23E")
    static let brandRibbonRed = Color(hex: "#E2596B")

    // MARK: - Waveform

    static let brandWaveLeft = Color(hex: "#2E63C7")
    static let brandWaveRight = Color(hex: "#23C2DE")
}

extension Font {
    /// "Connection Failed" headline.
    static let brandHeadline = Font.system(size: 24, weight: .bold)
    /// Loading status copy ("Listening for feedBack…").
    static let brandStatus = Font.system(size: 18, weight: .medium)
    /// Input values, Connect button label.
    static let brandBody = Font.system(size: 17, weight: .medium)
    static let brandBodySemibold = Font.system(size: 17, weight: .semibold)
    /// "Clear Web Cache" label, Connection Failed nav title.
    static let brandLabel = Font.system(size: 16, weight: .medium)
    /// Error body copy.
    static let brandErrorBody = Font.system(size: 16, weight: .regular)
    /// "Go Back" / "Try Again" button labels.
    static let brandButtonLabel = Font.system(size: 15, weight: .semibold)
    /// Helper/footnote copy.
    static let brandFootnote = Font.system(size: 13, weight: .regular)
    /// Section eyebrow labels — pair with `.textCase(.uppercase)` and `.tracking(1)`.
    static let brandEyebrow = Font.system(size: 12, weight: .semibold)
    /// "Client" wordmark accent. Falls back to system italic if Caveat-Bold isn't
    /// registered (e.g. a debug build that skipped the font resource).
    static func brandScript(size: CGFloat) -> Font {
        .custom("Caveat-Bold", size: size)
    }
}
