// PillButtonStyle.swift
// FeedbackClient
//
// Fully-rounded (Capsule) button chrome shared by Connect, Try Again, and Go Back.
// Callers control font and width (e.g. `.frame(maxWidth: .infinity)` for the
// full-width Connect button vs. content-sized for the Go Back/Try Again row) — these
// styles only apply fill, padding, and shadow.
//
// The "Clear Web Cache" button is visually similar but uses an 18pt corner-radius
// rectangle (not a pill) per the design reference's literal markup, and is styled
// directly at its call site in SettingsView rather than here.

import SwiftUI

/// `accent.blue` fill, white label, blue glow shadow. Used by Connect and Try Again.
struct PrimaryPillButtonStyle: ButtonStyle {
    var horizontalPadding: CGFloat = 22
    var verticalPadding: CGFloat = 16

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.brandTextPrimary)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(Color.brandAccentBlue, in: Capsule())
            .shadow(color: Color.brandAccentBlue.opacity(isEnabled ? 0.4 : 0), radius: 24, x: 0, y: 10)
            // No separate disabled mock was specified — dim per the handoff's own
            // guidance ("reduce opacity / desaturate").
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.4)
    }
}

/// Translucent fill + 1pt border. Used by "Go Back".
struct SecondaryPillButtonStyle: ButtonStyle {
    var horizontalPadding: CGFloat = 26
    var verticalPadding: CGFloat = 13

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.brandTextSecondary)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(Color.brandSurfaceSecondaryButton, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.brandSurfaceCardBorderStrong, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}
