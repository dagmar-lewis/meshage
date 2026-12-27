import SwiftUI
import UIKit

/// Selectable app themes. Every theme ships both a light and a dark palette
/// so the app keeps following the system appearance (Apple HIG: avoid an
/// app-specific Light/Dark switch). Themes are local presentation choices —
/// nothing about them is ever sent on the wire.
enum AppThemeID: String, CaseIterable, Identifiable, Codable {
    case ledger
    case porcelain
    case clay
    case nocturne

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ledger: return "Ledger"
        case .porcelain: return "Porcelain"
        case .clay: return "Clay"
        case .nocturne: return "Nocturne"
        }
    }

    var tagline: String {
        switch self {
        case .ledger: return "Pine, verdigris, ruled paper"
        case .porcelain: return "Cool sage, white, quiet dots"
        case .clay: return "Warm sand, terracotta, contour lines"
        case .nocturne: return "Deep ink, glacier, constellations"
        }
    }
}

enum ThemePatternStyle: String {
    case ledger
    case dots
    case weave
    case constellation
}

/// One appearance's raw palette values (sRGB hex). Kept as data so contrast
/// tests can evaluate every pair exactly and the runtime can resolve colors
/// for any trait collection without maintaining parallel token lists.
struct ThemeSpec: Equatable {
    let canvas: UInt32
    let surface: UInt32
    let surfaceElevated: UInt32
    let surfaceSunken: UInt32
    let textPrimary: UInt32
    let textSecondary: UInt32
    let textTertiary: UInt32
    let accent: UInt32
    let accentPressed: UInt32
    let onAccent: UInt32
    let outgoingBubble: UInt32
    let outgoingText: UInt32
    let accentSoftAlpha: CGFloat
    let separatorAlpha: CGFloat
    let separatorStrongAlpha: CGFloat
    let glassHairlineAlpha: CGFloat
    let incomingStrokeAlpha: CGFloat
    let shadowAlpha: CGFloat
    let relayed: UInt32
    let relayedSoftAlpha: CGFloat
    let unreachable: UInt32
    let unreachableSoftAlpha: CGFloat
    let patternInk: UInt32
    let patternAlpha: CGFloat
    let patternStyle: ThemePatternStyle
}

/// Concrete colors resolved for one theme + appearance + contrast setting.
struct ResolvedTheme {
    let theme: AppThemeID
    let isDark: Bool
    let highContrast: Bool

    let canvas: UIColor
    let surface: UIColor
    let surfaceElevated: UIColor
    let surfaceSunken: UIColor
    let textPrimary: UIColor
    let textSecondary: UIColor
    let textTertiary: UIColor
    let accent: UIColor
    let accentPressed: UIColor
    let accentSoft: UIColor
    let onAccent: UIColor
    let outgoingBubble: UIColor
    let outgoingText: UIColor
    let separator: UIColor
    let separatorStrong: UIColor
    let glassHairline: UIColor
    let incomingStroke: UIColor
    let shadow: UIColor
    let relayed: UIColor
    let relayedSoft: UIColor
    let unreachable: UIColor
    let unreachableSoft: UIColor
    let patternInk: UIColor
    let patternAlpha: CGFloat
    let patternStyle: ThemePatternStyle

    var canvasColor: Color { Color(uiColor: canvas) }
    var surfaceColor: Color { Color(uiColor: surface) }
    var textPrimaryColor: Color { Color(uiColor: textPrimary) }
    var textSecondaryColor: Color { Color(uiColor: textSecondary) }
    var accentColor: Color { Color(uiColor: accent) }
    var outgoingBubbleColor: Color { Color(uiColor: outgoingBubble) }
    var outgoingTextColor: Color { Color(uiColor: outgoingText) }
    var patternInkColor: Color { Color(uiColor: patternInk) }
}

enum ThemeCatalog {
    static func spec(for theme: AppThemeID, dark: Bool) -> ThemeSpec {
        switch (theme, dark) {
        case (.ledger, false):
            return ThemeSpec(
                canvas: 0xF2F5F1, surface: 0xFFFFFF, surfaceElevated: 0xFAFCF9, surfaceSunken: 0xE8EDE8,
                textPrimary: 0x111A16, textSecondary: 0x56635D, textTertiary: 0x5F6C66,
                accent: 0x0A7762, accentPressed: 0x085E4E, onAccent: 0xFFFFFF,
                outgoingBubble: 0x0A7762, outgoingText: 0xFFFFFF,
                accentSoftAlpha: 0.12, separatorAlpha: 0.07, separatorStrongAlpha: 0.14,
                glassHairlineAlpha: 0.08, incomingStrokeAlpha: 0.07, shadowAlpha: 0.07,
                relayed: 0x965808, relayedSoftAlpha: 0.12, unreachable: 0xBE3A30, unreachableSoftAlpha: 0.10,
                patternInk: 0x111A16, patternAlpha: 0.02, patternStyle: .ledger
            )
        case (.ledger, true):
            return ThemeSpec(
                canvas: 0x0C100F, surface: 0x171D1B, surfaceElevated: 0x202825, surfaceSunken: 0x121817,
                textPrimary: 0xEAF2EE, textSecondary: 0xA3B0AA, textTertiary: 0x85938D,
                accent: 0x5AD9BB, accentPressed: 0x7CE6CC, onAccent: 0x04120E,
                outgoingBubble: 0x177A67, outgoingText: 0xF2FBF8,
                accentSoftAlpha: 0.16, separatorAlpha: 0.09, separatorStrongAlpha: 0.16,
                glassHairlineAlpha: 0.12, incomingStrokeAlpha: 0.08, shadowAlpha: 0.42,
                relayed: 0xE2A94B, relayedSoftAlpha: 0.16, unreachable: 0xF1796F, unreachableSoftAlpha: 0.16,
                patternInk: 0xEAF2EE, patternAlpha: 0.03, patternStyle: .ledger
            )
        case (.porcelain, false):
            return ThemeSpec(
                canvas: 0xECF2EF, surface: 0xFFFFFF, surfaceElevated: 0xF7FAF8, surfaceSunken: 0xE2EAE6,
                textPrimary: 0x0E1B17, textSecondary: 0x4C5F57, textTertiary: 0x596C63,
                accent: 0x097463, accentPressed: 0x085B4E, onAccent: 0xFFFFFF,
                outgoingBubble: 0x097463, outgoingText: 0xFFFFFF,
                accentSoftAlpha: 0.12, separatorAlpha: 0.07, separatorStrongAlpha: 0.14,
                glassHairlineAlpha: 0.08, incomingStrokeAlpha: 0.07, shadowAlpha: 0.06,
                relayed: 0x8C5F0B, relayedSoftAlpha: 0.12, unreachable: 0xB83A32, unreachableSoftAlpha: 0.10,
                patternInk: 0x0E1B17, patternAlpha: 0.02, patternStyle: .dots
            )
        case (.porcelain, true):
            return ThemeSpec(
                canvas: 0x0B1413, surface: 0x14201E, surfaceElevated: 0x1C2B28, surfaceSunken: 0x0E1A18,
                textPrimary: 0xE9F3F0, textSecondary: 0x9FB2AC, textTertiary: 0x859B93,
                accent: 0x5DD6BE, accentPressed: 0x7EE6D0, onAccent: 0x041310,
                outgoingBubble: 0x177F6D, outgoingText: 0xF1FBF8,
                accentSoftAlpha: 0.16, separatorAlpha: 0.09, separatorStrongAlpha: 0.16,
                glassHairlineAlpha: 0.12, incomingStrokeAlpha: 0.08, shadowAlpha: 0.42,
                relayed: 0xDBA94E, relayedSoftAlpha: 0.16, unreachable: 0xEF7A70, unreachableSoftAlpha: 0.16,
                patternInk: 0xE9F3F0, patternAlpha: 0.03, patternStyle: .dots
            )
        case (.clay, false):
            return ThemeSpec(
                canvas: 0xF5EFE7, surface: 0xFFFDF9, surfaceElevated: 0xFBF7F0, surfaceSunken: 0xEBE1D4,
                textPrimary: 0x241B15, textSecondary: 0x635147, textTertiary: 0x766256,
                accent: 0x97462A, accentPressed: 0x7B3820, onAccent: 0xFFF8F2,
                outgoingBubble: 0x97462A, outgoingText: 0xFFF8F2,
                accentSoftAlpha: 0.12, separatorAlpha: 0.08, separatorStrongAlpha: 0.15,
                glassHairlineAlpha: 0.08, incomingStrokeAlpha: 0.08, shadowAlpha: 0.07,
                relayed: 0x85570B, relayedSoftAlpha: 0.13, unreachable: 0xB23A32, unreachableSoftAlpha: 0.10,
                patternInk: 0x241B15, patternAlpha: 0.02, patternStyle: .weave
            )
        case (.clay, true):
            return ThemeSpec(
                canvas: 0x17110E, surface: 0x221A15, surfaceElevated: 0x2C221C, surfaceSunken: 0x120D0B,
                textPrimary: 0xF4ECE4, textSecondary: 0xBBA99B, textTertiary: 0xA18F82,
                accent: 0xE38B63, accentPressed: 0xF0A27D, onAccent: 0x1B0D07,
                outgoingBubble: 0xA9512F, outgoingText: 0xFFF7F0,
                accentSoftAlpha: 0.16, separatorAlpha: 0.10, separatorStrongAlpha: 0.17,
                glassHairlineAlpha: 0.12, incomingStrokeAlpha: 0.08, shadowAlpha: 0.45,
                relayed: 0xE0AA5C, relayedSoftAlpha: 0.16, unreachable: 0xF08076, unreachableSoftAlpha: 0.16,
                patternInk: 0xF4ECE4, patternAlpha: 0.025, patternStyle: .weave
            )
        case (.nocturne, false):
            return ThemeSpec(
                canvas: 0xEEF1F6, surface: 0xFFFFFF, surfaceElevated: 0xF7F9FC, surfaceSunken: 0xE2E8F0,
                textPrimary: 0x111823, textSecondary: 0x4C5868, textTertiary: 0x596576,
                accent: 0x286076, accentPressed: 0x1E4C5E, onAccent: 0xFFFFFF,
                outgoingBubble: 0x286076, outgoingText: 0xFFFFFF,
                accentSoftAlpha: 0.12, separatorAlpha: 0.07, separatorStrongAlpha: 0.14,
                glassHairlineAlpha: 0.08, incomingStrokeAlpha: 0.07, shadowAlpha: 0.07,
                relayed: 0x8A5C0B, relayedSoftAlpha: 0.12, unreachable: 0xB23932, unreachableSoftAlpha: 0.10,
                patternInk: 0x111823, patternAlpha: 0.02, patternStyle: .constellation
            )
        case (.nocturne, true):
            return ThemeSpec(
                canvas: 0x0B1018, surface: 0x151C27, surfaceElevated: 0x1F2835, surfaceSunken: 0x090D14,
                textPrimary: 0xE8EEF8, textSecondary: 0xA1AEC1, textTertiary: 0x8896A9,
                accent: 0x7CC7E0, accentPressed: 0x9AD9EE, onAccent: 0x061218,
                outgoingBubble: 0x1F6A84, outgoingText: 0xF2FBFF,
                accentSoftAlpha: 0.16, separatorAlpha: 0.09, separatorStrongAlpha: 0.16,
                glassHairlineAlpha: 0.12, incomingStrokeAlpha: 0.08, shadowAlpha: 0.45,
                relayed: 0xE1AA57, relayedSoftAlpha: 0.16, unreachable: 0xF07C76, unreachableSoftAlpha: 0.16,
                patternInk: 0xE8EEF8, patternAlpha: 0.03, patternStyle: .constellation
            )
        }
    }

    static func resolved(theme: AppThemeID, dark: Bool, highContrast: Bool = false) -> ResolvedTheme {
        let spec = spec(for: theme, dark: dark)
        let canvas = UIColor(hex: spec.canvas)
        let surface = UIColor(hex: spec.surface)
        let surfaceElevated = UIColor(hex: spec.surfaceElevated)
        let surfaceSunken = UIColor(hex: spec.surfaceSunken)
        let textPrimary = UIColor(hex: spec.textPrimary)
        let textSecondary = UIColor(hex: spec.textSecondary)
        // Increase Contrast: promote tertiary text and strengthen hairlines.
        let textTertiary = highContrast ? textSecondary : UIColor(hex: spec.textTertiary)
        let accent = UIColor(hex: spec.accent)
        let accentPressed = UIColor(hex: spec.accentPressed)
        let onAccent = UIColor(hex: spec.onAccent)
        let outgoingBubble = UIColor(hex: spec.outgoingBubble)
        let outgoingText = UIColor(hex: spec.outgoingText)
        let relayed = UIColor(hex: spec.relayed)
        let unreachable = UIColor(hex: spec.unreachable)

        func alpha(_ base: CGFloat, _ boost: CGFloat) -> CGFloat {
            highContrast ? min(0.7, base + boost) : base
        }
        let separator = textPrimary.withAlphaComponent(alpha(spec.separatorAlpha, 0.16))
        let separatorStrong = textPrimary.withAlphaComponent(alpha(spec.separatorStrongAlpha, 0.20))
        let glassHairline = textPrimary.withAlphaComponent(alpha(spec.glassHairlineAlpha, 0.14))
        let incomingStroke = textPrimary.withAlphaComponent(alpha(spec.incomingStrokeAlpha, 0.14))

        return ResolvedTheme(
            theme: theme,
            isDark: dark,
            highContrast: highContrast,
            canvas: canvas,
            surface: surface,
            surfaceElevated: surfaceElevated,
            surfaceSunken: surfaceSunken,
            textPrimary: textPrimary,
            textSecondary: textSecondary,
            textTertiary: textTertiary,
            accent: accent,
            accentPressed: accentPressed,
            accentSoft: accent.withAlphaComponent(spec.accentSoftAlpha),
            onAccent: onAccent,
            outgoingBubble: outgoingBubble,
            outgoingText: outgoingText,
            separator: separator,
            separatorStrong: separatorStrong,
            glassHairline: glassHairline,
            incomingStroke: incomingStroke,
            shadow: UIColor.black.withAlphaComponent(spec.shadowAlpha),
            relayed: relayed,
            relayedSoft: relayed.withAlphaComponent(spec.relayedSoftAlpha),
            unreachable: unreachable,
            unreachableSoft: unreachable.withAlphaComponent(spec.unreachableSoftAlpha),
            patternInk: UIColor(hex: spec.patternInk),
            patternAlpha: highContrast ? 0 : spec.patternAlpha,
            patternStyle: spec.patternStyle
        )
    }
}

// MARK: - Contrast test helpers

/// sRGB relative luminance / WCAG contrast utilities used by the theme tests.
enum ThemeContrast {
    static func luminance(_ hex: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let c = Double((hex >> shift) & 0xFF) / 255.0
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    static func ratio(_ a: UInt32, _ b: UInt32) -> Double {
        let la = luminance(a)
        let lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// Composite `ink` at `alpha` over `background`, matching how the pattern
    /// layer is drawn.
    static func composite(_ ink: UInt32, over background: UInt32, alpha: Double) -> UInt32 {
        func channel(_ shift: UInt32) -> UInt32 {
            let fg = Double((ink >> shift) & 0xFF)
            let bg = Double((background >> shift) & 0xFF)
            return UInt32(((fg * alpha) + (bg * (1 - alpha))).rounded())
        }
        return (channel(16) << 16) | (channel(8) << 8) | channel(0)
    }
}
