import MeshCore
import UIKit
import XCTest
@testable import Meshage

/// Theme system guardrails: every palette/appearance passes WCAG AA contrast
/// (including the pattern composite behind chat), high contrast promotes
/// secondary tokens, choices persist locally, and photo backgrounds are
/// downscaled before storage.
@MainActor
final class ThemeTests: XCTestCase {
    func testEveryThemeMeetsContrastInLightDarkAndOnPattern() {
        for theme in AppThemeID.allCases {
            for dark in [false, true] {
                let spec = ThemeCatalog.spec(for: theme, dark: dark)
                let patternCanvas = ThemeContrast.composite(
                    spec.patternInk,
                    over: spec.canvas,
                    alpha: Double(spec.patternAlpha)
                )
                let pairs: [(name: String, a: UInt32, b: UInt32)] = [
                    ("primary/canvas", spec.textPrimary, spec.canvas),
                    ("secondary/canvas", spec.textSecondary, spec.canvas),
                    ("tertiary/canvas", spec.textTertiary, spec.canvas),
                    ("primary/surface", spec.textPrimary, spec.surface),
                    ("secondary/surface", spec.textSecondary, spec.surface),
                    ("tertiary/surface", spec.textTertiary, spec.surface),
                    ("tertiary/elevated", spec.textTertiary, spec.surfaceElevated),
                    ("onAccent/accent", spec.onAccent, spec.accent),
                    ("outgoingText/outgoingBubble", spec.outgoingText, spec.outgoingBubble),
                    ("accent/canvas", spec.accent, spec.canvas),
                    ("accent/surface", spec.accent, spec.surface),
                    ("relayed/canvas", spec.relayed, spec.canvas),
                    ("unreachable/canvas", spec.unreachable, spec.canvas),
                    ("primary/pattern", spec.textPrimary, patternCanvas),
                    ("secondary/pattern", spec.textSecondary, patternCanvas),
                    ("tertiary/pattern", spec.textTertiary, patternCanvas),
                    ("accent/pattern", spec.accent, patternCanvas),
                ]
                let mode = dark ? "dark" : "light"
                for pair in pairs {
                    let ratio = ThemeContrast.ratio(pair.a, pair.b)
                    XCTAssertGreaterThanOrEqual(
                        ratio, 4.5,
                        "\(theme.rawValue) \(mode) \(pair.name): \(String(format: "%.2f", ratio)):1"
                    )
                }
            }
        }
    }

    func testHighContrastPromotesTertiaryTextAndDisablesPattern() {
        for theme in AppThemeID.allCases {
            for dark in [false, true] {
                let normal = ThemeCatalog.resolved(theme: theme, dark: dark, highContrast: false)
                let high = ThemeCatalog.resolved(theme: theme, dark: dark, highContrast: true)
                XCTAssertEqual(high.textTertiary, normal.textSecondary)
                XCTAssertEqual(high.patternAlpha, 0)
                // Hairlines become more opaque (stronger separation).
                XCTAssertNotEqual(high.separator, normal.separator)
                XCTAssertNotEqual(high.incomingStroke, normal.incomingStroke)
            }
        }
    }

    func testThemeManagerPersistsAndRestoresAppearance() throws {
        let store = try ChatStore(database: try AppDatabase.inMemory())
        let manager = ThemeManager(store: store)
        XCTAssertEqual(manager.themeID, .ledger)
        XCTAssertEqual(manager.backgroundKind, .pattern)

        manager.selectTheme(.clay)
        manager.setBackgroundKind(.solid)
        manager.setPhotoBlur(14)
        manager.setPhotoDim(0.5)
        XCTAssertEqual(ThemeRuntime.shared.currentTheme, .clay)
        XCTAssertEqual(store.setting(SettingKey.appTheme), "clay")
        XCTAssertEqual(store.setting(SettingKey.chatBackgroundKind), "solid")
        XCTAssertEqual(store.setting(SettingKey.chatBackgroundBlur), "14.00")
        XCTAssertEqual(store.setting(SettingKey.chatBackgroundDim), "0.50")

        let restored = ThemeManager(store: store)
        XCTAssertEqual(restored.themeID, .clay)
        XCTAssertEqual(restored.backgroundKind, .solid)
        XCTAssertEqual(restored.photoBlur, 14)
        XCTAssertEqual(restored.photoDim, 0.5)

        // Leave the process-wide runtime in the default state for other tests.
        manager.selectTheme(.ledger)
        manager.setBackgroundKind(.pattern)
    }

    func testPhotoBackgroundIsDownscaledAndReencoded() {
        let source = UIGraphicsImageRenderer(size: CGSize(width: 3000, height: 2000)).image { context in
            UIColor(hex: 0x97462A).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
        }
        let prepared = PhotoBackgroundStore.prepare(source)
        let image = prepared ?? source
        XCTAssertLessThanOrEqual(max(image.size.width, image.size.height), 1600.5)
        XCTAssertEqual(image.size.width / image.size.height, 1.5, accuracy: 0.01)
        // JPEG encoding succeeds (and re-encoding strips source metadata).
        XCTAssertNotNil(image.jpegData(compressionQuality: 0.86))
    }
}
