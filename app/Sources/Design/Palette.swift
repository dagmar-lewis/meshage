import SwiftUI
import UIKit

/// "Verdigris" design system — semantic color tokens (light + dark).
///
/// Direction notes (design brief in PLAN work session, 2026-11):
/// - Warm-tinted neutrals; never pure black/white/gray (reads unfinished).
/// - One accent — verdigris (patinated-copper teal-green) — does double duty as
///   the interactive tint AND the "direct connection" state color. One idea.
/// - Amber = relayed, red = unreachable. State colors carry meaning, not decoration.
/// - No gradients, no glows. Hierarchy from spacing, weight and tint.
public enum Palette {

    private static func dynamic(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }

    // MARK: Surfaces (warm-tinted)

    /// App background — warm paper (light) / warm charcoal (dark).
    public static let background = dynamic(
        light: UIColor(hex: 0xF6F4F1), dark: UIColor(hex: 0x131110)
    )

    /// Cards, sheets, message bubbles of the other side.
    public static let surface = dynamic(
        light: UIColor(hex: 0xFFFFFF), dark: UIColor(hex: 0x1D1B19)
    )

    /// Elevated chrome: composers, bars over busy content.
    public static let surfaceElevated = dynamic(
        light: UIColor(hex: 0xFDFCFA), dark: UIColor(hex: 0x242220)
    )

    // MARK: Text (warm ink)

    public static let textPrimary = dynamic(
        light: UIColor(hex: 0x1E1B17), dark: UIColor(hex: 0xEAE6E0)
    )
    public static let textSecondary = dynamic(
        light: UIColor(hex: 0x6F6A63), dark: UIColor(hex: 0xA6A099)
    )
    public static let textTertiary = dynamic(
        light: UIColor(hex: 0x99938B), dark: UIColor(hex: 0x6E6861)
    )

    // MARK: Lines

    public static let separator = dynamic(
        light: UIColor(hex: 0x1E1B17, alpha: 0.08), dark: UIColor(hex: 0xEAE6E0, alpha: 0.10)
    )

    // MARK: Accent — verdigris (interactive tint AND "direct" state)

    public static let accent = dynamic(
        light: UIColor(hex: 0x2C7A6B), dark: UIColor(hex: 0x58B39F)
    )
    /// Pressed/emphasized accent (on-press feedback, selected states).
    public static let accentPressed = dynamic(
        light: UIColor(hex: 0x235F53), dark: UIColor(hex: 0x6EC5B2)
    )
    /// Accent-tinted background for badges and chips (subtle, not neon).
    public static let accentSoft = dynamic(
        light: UIColor(hex: 0x2C7A6B, alpha: 0.12), dark: UIColor(hex: 0x58B39F, alpha: 0.16)
    )

    /// Outgoing message bubble — the one saturated surface in the app.
    public static let bubbleOutgoing = dynamic(
        light: UIColor(hex: 0x2C7A6B), dark: UIColor(hex: 0x2A6C5F)
    )
    /// Text on the outgoing bubble.
    public static let bubbleOutgoingText = dynamic(
        light: UIColor(hex: 0xFFFFFF), dark: UIColor(hex: 0xEFFAF6)
    )

    // MARK: Connection states

    /// Direct P2P link — same hue as accent (the app's one idea).
    public static let direct = accent
    /// Delivered via relay — amber, calm not alarming.
    public static let relayed = dynamic(
        light: UIColor(hex: 0xA16207), dark: UIColor(hex: 0xD19A3D)
    )
    public static let relayedSoft = dynamic(
        light: UIColor(hex: 0xA16207, alpha: 0.12), dark: UIColor(hex: 0xD19A3D, alpha: 0.16)
    )
    /// Unreachable / failed — red, reserved for problems only.
    public static let unreachable = dynamic(
        light: UIColor(hex: 0xB3261E), dark: UIColor(hex: 0xE5645C)
    )
    public static let unreachableSoft = dynamic(
        light: UIColor(hex: 0xB3261E, alpha: 0.10), dark: UIColor(hex: 0xE5645C, alpha: 0.16)
    )

    // MARK: Destructive

    public static let destructive = unreachable
}

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}
