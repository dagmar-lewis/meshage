import SwiftUI
import UIKit

/// Renders the chat wallpaper behind the thread: a theme-aware procedural
/// pattern, the solid theme canvas, or a local-only photo with blur + dim.
/// Decorative only — marked accessibility-hidden so VoiceOver ignores it.
struct ChatBackgroundView: View {
    let theme: AppThemeID
    let kind: ChatBackgroundKind
    let photoImage: UIImage?
    let blur: Double
    let dim: Double

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var resolved: ResolvedTheme {
        ThemeCatalog.resolved(
            theme: theme,
            dark: colorScheme == .dark,
            highContrast: colorSchemeContrast == .increased
        )
    }

    private var effectiveDim: Double {
        min(0.9, dim + (reduceTransparency ? 0.15 : 0))
    }

    var body: some View {
        ZStack {
            Color(uiColor: resolved.canvas)

            switch kind {
            case .pattern:
                if resolved.patternAlpha > 0 {
                    ChatPatternView(
                        style: resolved.patternStyle,
                        ink: resolved.patternInkColor,
                        alpha: resolved.patternAlpha
                    )
                    .allowsHitTesting(false)
                }
            case .solid:
                EmptyView()
            case .photo:
                if let photoImage {
                    GeometryReader { proxy in
                        Image(uiImage: photoImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .scaleEffect(1.06) // cover blur edge bleed
                            .blur(radius: CGFloat(blur), opaque: false)
                            .overlay(Color.black.opacity(effectiveDim))
                            .clipped()
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Static procedural patterns, drawn once per layout pass in a `Canvas`.
/// No motion, no network, no image assets — just quiet texture that scales
/// crisply on any screen.
struct ChatPatternView: View {
    let style: ThemePatternStyle
    let ink: Color
    let alpha: CGFloat

    var body: some View {
        Canvas { context, size in
            var strokes = Path()
            var dots = Path()

            switch style {
            case .ledger:
                // Ruled ledger paper: horizontal hairlines + sparse margin dots.
                let spacing: CGFloat = 30
                var row = 0
                var y: CGFloat = spacing / 2
                while y < size.height {
                    strokes.move(to: CGPoint(x: 0, y: y))
                    strokes.addLine(to: CGPoint(x: size.width, y: y))
                    if row.isMultiple(of: 2) {
                        var x: CGFloat = 24
                        while x < size.width {
                            dots.addEllipse(in: CGRect(x: x - 0.7, y: y - 0.7, width: 1.4, height: 1.4))
                            x += 60
                        }
                    }
                    row += 1
                    y += spacing
                }
            case .dots:
                // Airy staggered dot matrix.
                let spacing: CGFloat = 26
                var row = 0
                var y: CGFloat = spacing / 2
                while y < size.height {
                    var x: CGFloat = row.isMultiple(of: 2) ? spacing / 2 : spacing
                    while x < size.width {
                        dots.addEllipse(in: CGRect(x: x - 0.95, y: y - 0.95, width: 1.9, height: 1.9))
                        x += spacing
                    }
                    row += 1
                    y += spacing
                }
            case .weave:
                // Soft contour strata, like threads pressed into clay.
                var base: CGFloat = 18
                var phase: CGFloat = 0
                while base < size.height + 16 {
                    var path = Path()
                    var x: CGFloat = 0
                    while x <= size.width {
                        let wave = sin((x + phase) / 46) * 4.2
                        let point = CGPoint(x: x, y: base + wave)
                        if x == 0 { path.move(to: point) } else { path.addLine(to: point) }
                        x += 8
                    }
                    strokes.addPath(path)
                    base += 34
                    phase += 19
                }
            case .constellation:
                // Sparse deterministic stars with occasional connecting lines.
                let cell: CGFloat = 44
                let columns = max(1, Int(size.width / cell) + 1)
                let rows = max(1, Int(size.height / cell) + 1)
                var previous: CGPoint?
                for row in 0..<rows {
                    for column in 0..<columns {
                        guard Self.unit(column, row, salt: 17) > 0.42 else {
                            previous = nil
                            continue
                        }
                        let x = (CGFloat(column) + Self.unit(column, row, salt: 3)) * cell
                        let y = (CGFloat(row) + Self.unit(column, row, salt: 9)) * cell
                        let point = CGPoint(x: x, y: y)
                        dots.addEllipse(in: CGRect(x: x - 1.05, y: y - 1.05, width: 2.1, height: 2.1))
                        if let previous, Self.unit(column, row, salt: 23) > 0.56 {
                            strokes.move(to: previous)
                            strokes.addLine(to: point)
                        }
                        previous = point
                    }
                }
            }

            if !strokes.isEmpty {
                context.stroke(
                    strokes,
                    with: .color(ink.opacity(alpha)),
                    style: StrokeStyle(lineWidth: 0.75, lineCap: .round)
                )
            }
            if !dots.isEmpty {
                context.fill(dots, with: .color(ink.opacity(alpha)))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Deterministic pseudo-random in 0..<1 for a grid cell + salt. Keeps the
    /// constellation identical across redraws and launches.
    private static func unit(_ column: Int, _ row: Int, salt: UInt64) -> CGFloat {
        var value = UInt64(bitPattern: Int64(column &* 374_761_393 &+ row &* 668_265_263)) &+ salt &* 2_246_822_519
        value ^= value >> 13
        value = value &* 1_274_126_177
        value ^= value >> 16
        return CGFloat(value % 1000) / 1000
    }
}
