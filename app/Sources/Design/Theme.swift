import SwiftUI

/// Layout + motion tokens. Typography stays system (SF Pro) for Dynamic Type;
/// fingerprints/keys use monospaced design for scan-ability.
public enum Theme {

    // Spacing scale (rem-like rhythm; every value deliberate).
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
        public static let sm: CGFloat = 8
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 16
        public static let bubble: CGFloat = 18
    }

    // Springs (apple-design: critically damped default; bounce only for momentum).
    public enum Motion {
        public static let defaultSpring = Animation.spring(response: 0.35, dampingFraction: 1.0)
        public static let momentumSpring = Animation.spring(response: 0.35, dampingFraction: 0.8)
        public static let quickFade = Animation.easeOut(duration: 0.15)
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
}
