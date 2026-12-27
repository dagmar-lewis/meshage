import AVFoundation
import UIKit

/// How outgoing photos and videos are prepared before they are encrypted and
/// sent. Smaller media upload markedly faster and use less relay storage;
/// "full" sends the originals untouched.
enum MediaQuality: String, CaseIterable, Identifiable {
    /// Original bytes (camera HEIC/ProRAW, original video files).
    case full
    /// What most messengers send: photos scaled to ~2 MP JPEG, video at 720p.
    case balanced
    /// Strong compression for slow connections: photos ~1.2 MP, video 480p.
    case small

    /// Persisted in the `setting` table; absent = `.balanced`.
    static let settingKey = SettingKey.mediaQuality

    var id: String { rawValue }

    var title: String {
        switch self {
        case .full: return "Full quality"
        case .balanced: return "Balanced"
        case .small: return "Small"
        }
    }

    var detail: String {
        switch self {
        case .full: return "Originals, not compressed — slowest to send (files up to 25 MB)."
        case .balanced: return "Photos scaled to 2 MP JPEG, videos to 720p H.264 — much faster to send."
        case .small: return "Photos scaled to 1.2 MP, videos to 480p — fastest, lightest on data."
        }
    }

    /// Longest edge for photos; nil keeps the original bytes.
    var imageMaxDimension: CGFloat? {
        switch self {
        case .full: return nil
        case .balanced: return 2048
        case .small: return 1280
        }
    }

    var jpegQuality: CGFloat {
        switch self {
        case .full: return 1.0
        case .balanced: return 0.8
        case .small: return 0.65
        }
    }

    /// `AVAssetExportSession` preset for video; nil sends the original file.
    var videoPreset: String? {
        switch self {
        case .full: return nil
        case .balanced: return AVAssetExportPreset1280x720
        case .small: return AVAssetExportPreset640x480
        }
    }

    /// The user's current choice from the store.
    @MainActor
    static func current(from store: ChatStore) -> MediaQuality {
        store.setting(settingKey).flatMap(MediaQuality.init(rawValue:)) ?? .balanced
    }
}
