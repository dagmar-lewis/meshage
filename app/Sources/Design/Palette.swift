import SwiftUI
import UIKit

/// Semantic color roles consumed by `Palette`. `Palette` keeps its static
/// API so every screen picks up the selected theme automatically; each role
/// resolves through `ThemeRuntime` against the current theme and trait
/// collection (light/dark + Increase Contrast).
enum ThemeRole {
    case background, canvas
    case surface, surfaceElevated, surfaceSunken
    case bubbleIncoming, bubbleIncomingStroke
    case textPrimary, textSecondary, textTertiary, onAccent
    case separator, separatorStrong, glassHairline, shadow
    case accent, accentPressed, accentSoft
    case bubbleOutgoing, bubbleOutgoingText, direct
    case relayed, relayedSoft, unreachable, unreachableSoft, destructive
}

extension ResolvedTheme {
    func color(for role: ThemeRole) -> UIColor {
        switch role {
        case .background, .canvas: return canvas
        case .surface, .bubbleIncoming: return surface
        case .surfaceElevated: return surfaceElevated
        case .surfaceSunken: return surfaceSunken
        case .bubbleIncomingStroke: return incomingStroke
        case .textPrimary: return textPrimary
        case .textSecondary: return textSecondary
        case .textTertiary: return textTertiary
        case .onAccent: return onAccent
        case .separator: return separator
        case .separatorStrong: return separatorStrong
        case .glassHairline: return glassHairline
        case .shadow: return shadow
        case .accent, .direct: return accent
        case .accentPressed: return accentPressed
        case .accentSoft: return accentSoft
        case .bubbleOutgoing: return outgoingBubble
        case .bubbleOutgoingText: return outgoingText
        case .relayed: return relayed
        case .relayedSoft: return relayedSoft
        case .unreachable, .destructive: return unreachable
        case .unreachableSoft: return unreachableSoft
        }
    }
}

/// Process-wide selected theme. `Palette` tokens are dynamic `UIColor`s whose
/// provider reads `currentTheme` at resolution time, so any view rebuilt
/// after a theme change renders the new palette.
final class ThemeRuntime: @unchecked Sendable {
    static let shared = ThemeRuntime()

    private let lock = NSLock()
    private var theme: AppThemeID = .ledger

    private init() {}

    var currentTheme: AppThemeID {
        lock.lock(); defer { lock.unlock() }
        return theme
    }

    func setTheme(_ id: AppThemeID) {
        lock.lock(); theme = id; lock.unlock()
    }

    func resolved(for traits: UITraitCollection) -> ResolvedTheme {
        let id = currentTheme
        return ThemeCatalog.resolved(
            theme: id,
            dark: traits.userInterfaceStyle == .dark,
            highContrast: traits.accessibilityContrast == .high
        )
    }

    func color(_ role: ThemeRole, traits: UITraitCollection) -> UIColor {
        resolved(for: traits).color(for: role)
    }
}

/// "Verdigris Glass" theme tokens — now resolved from the selected `AppTheme`
/// (default: Ledger). All tokens remain semantic/dynamic colors, so light,
/// dark, and Increase Contrast contexts are handled by the theme catalog.
public enum Palette {

    private static func themed(_ role: ThemeRole) -> Color {
        Color(uiColor: UIColor { traits in
            ThemeRuntime.shared.color(role, traits: traits)
        })
    }

    // MARK: Canvas & surfaces

    public static let background = themed(.background)
    public static let canvas = themed(.canvas)
    public static let surface = themed(.surface)
    public static let surfaceElevated = themed(.surfaceElevated)
    public static let surfaceSunken = themed(.surfaceSunken)
    public static let bubbleIncoming = themed(.bubbleIncoming)
    public static let bubbleIncomingStroke = themed(.bubbleIncomingStroke)

    // MARK: Text

    public static let textPrimary = themed(.textPrimary)
    public static let textSecondary = themed(.textSecondary)
    public static let textTertiary = themed(.textTertiary)
    public static let onAccent = themed(.onAccent)

    // MARK: Lines & shadows

    public static let separator = themed(.separator)
    public static let separatorStrong = themed(.separatorStrong)
    public static let glassHairline = themed(.glassHairline)
    public static let shadow = themed(.shadow)

    // MARK: Accent

    public static let accent = themed(.accent)
    public static let accentPressed = themed(.accentPressed)
    public static let accentSoft = themed(.accentSoft)

    // MARK: Message bubbles

    public static let bubbleOutgoing = themed(.bubbleOutgoing)
    public static let bubbleOutgoingText = themed(.bubbleOutgoingText)

    // MARK: Connection states

    public static let direct = themed(.direct)
    public static let relayed = themed(.relayed)
    public static let relayedSoft = themed(.relayedSoft)
    public static let unreachable = themed(.unreachable)
    public static let unreachableSoft = themed(.unreachableSoft)

    // MARK: Destructive

    public static let destructive = themed(.destructive)

    // MARK: Avatar tints (deterministic, privacy-safe: no photos stored)

    public struct AvatarTint {
        public let fill: Color
        public let ink: Color
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light)
        })
    }

    private static let avatarTints: [AvatarTint] = [
        // jade
        AvatarTint(
            fill: dynamic(light: 0xDCEFE7, dark: 0x12332C),
            ink: dynamic(light: 0x0A6352, dark: 0x7ADFC5)
        ),
        // clay
        AvatarTint(
            fill: dynamic(light: 0xF5E4DA, dark: 0x3A241C),
            ink: dynamic(light: 0x8F4527, dark: 0xF0B497)
        ),
        // sky
        AvatarTint(
            fill: dynamic(light: 0xDFEAF5, dark: 0x152B3D),
            ink: dynamic(light: 0x2D5F8C, dark: 0x9AC6EF)
        ),
        // sand
        AvatarTint(
            fill: dynamic(light: 0xF3EBD6, dark: 0x332B19),
            ink: dynamic(light: 0x7E5E20, dark: 0xE7C987)
        ),
        // lilac
        AvatarTint(
            fill: dynamic(light: 0xEBE3F6, dark: 0x2A2038),
            ink: dynamic(light: 0x5D418A, dark: 0xC5ADE9)
        ),
        // rose
        AvatarTint(
            fill: dynamic(light: 0xF7E0E5, dark: 0x3A1F27),
            ink: dynamic(light: 0x923C56, dark: 0xF0A9BC)
        ),
        // stone
        AvatarTint(
            fill: dynamic(light: 0xE3E9ED, dark: 0x1C2A30),
            ink: dynamic(light: 0x45596A, dark: 0xA8C0CF)
        ),
        // plum
        AvatarTint(
            fill: dynamic(light: 0xF1E1EC, dark: 0x33202D),
            ink: dynamic(light: 0x7A3D66, dark: 0xE3A9D0)
        ),
    ]

    /// Stable tint for an identity/alias. FNV-1a + a splitmix64 finaliser keeps
    /// it deterministic across launches while avoiding clumps for similar IDs.
    public static func avatarTint(for seed: String) -> AvatarTint {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        hash = (hash ^ (hash >> 30)) &* 0xBF58_476D_1CE4_E5B9
        hash = (hash ^ (hash >> 27)) &* 0x94D0_49BB_1331_11EB
        hash ^= hash >> 31
        return avatarTints[Int(hash % UInt64(avatarTints.count))]
    }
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
