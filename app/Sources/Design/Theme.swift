import SwiftUI
import UIKit

/// Layout, typography and motion tokens for the Verdigris Glass system.
/// Typography stays system (SF Pro) for Dynamic Type; monospaced design is
/// reserved for machine truth — fingerprints, relay addresses, durations.
public enum Theme {

    // Spacing scale (deliberate rhythm; every value is a step).
    public enum Space {
        public static let xxs: CGFloat = 4
        public static let xs: CGFloat = 8
        public static let sm: CGFloat = 12
        public static let md: CGFloat = 16
        public static let lg: CGFloat = 24
        public static let xl: CGFloat = 32
        public static let xxl: CGFloat = 48
    }

    // Radii — concentric where surfaces nest (bubble inside card inside sheet).
    public enum Radius {
        public static let xs: CGFloat = 6
        public static let sm: CGFloat = 10
        public static let md: CGFloat = 14
        public static let lg: CGFloat = 20
        public static let xl: CGFloat = 28
        public static let card: CGFloat = 24
        public static let control: CGFloat = 16
        public static let bubble: CGFloat = 22
        /// Tight corner where consecutive bubbles in a group meet.
        public static let bubbleJoined: CGFloat = 7
        public static let sheet: CGFloat = 32
    }

    // Comfortable reading/caps so iPad columns never stretch into a newspaper.
    public enum Layout {
        public static let contentMaxWidth: CGFloat = 720
        public static let threadMaxWidth: CGFloat = 680
        public static let readableWidth: CGFloat = 420
        public static let avatarRow: CGFloat = 48
    }

    // Springs (critically damped default; bounce only for carried momentum).
    public enum Motion {
        public static let defaultSpring = Animation.spring(response: 0.35, dampingFraction: 1.0)
        public static let quickSpring = Animation.spring(response: 0.28, dampingFraction: 1.0)
        public static let momentumSpring = Animation.spring(response: 0.35, dampingFraction: 0.8)
        public static let quickFade = Animation.easeOut(duration: 0.15)
        public static let bubble = Animation.spring(response: 0.3, dampingFraction: 1.0)
    }

    // Monospaced "machine truth" sizes built on Dynamic Type styles so they
    // still scale with the user's text setting.
    public enum Mono {
        public static func font(_ style: Font.TextStyle = .callout, weight: Font.Weight = .medium) -> Font {
            .system(style, design: .monospaced, weight: weight)
        }
    }

    // Semantic type roles (backed by Dynamic Type styles, never hard-coded pt).
    public enum TypeScale {
        /// Big screen-title weight for custom headers (e.g. onboarding).
        public static let display = Font.system(size: 34, weight: .bold, design: .default)
        public static let sectionTitle = Font.title3.weight(.semibold)
        public static let rowTitle = Font.body.weight(.semibold)
        public static let rowBody = Font.subheadline
        public static let label = Font.caption.weight(.semibold)
        public static let caption = Font.caption2
    }
}

/// Haptics — meaningful moments only (send, deliver, error). Never ambient.
public enum Haptics {
    public static func messageSent() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    public static func delivered() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    public static func error() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
    public static func contactAdded() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    public static func selection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }
}
