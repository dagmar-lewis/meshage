import Foundation
import SwiftUI
import UIKit

/// How the chat thread is backed. Pattern and solid are procedural and
/// theme-aware; photo is a local-only image chosen from the photo library.
enum ChatBackgroundKind: String, CaseIterable, Identifiable, Codable {
    case pattern
    case solid
    case photo

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pattern: return "Pattern"
        case .solid: return "Solid"
        case .photo: return "Photo"
        }
    }
}

struct AppearanceState: Equatable {
    var theme: AppThemeID = .ledger
    var background: ChatBackgroundKind = .pattern
    var photoBlur: Double = 10
    var photoDim: Double = 0.35
    /// Bumped only when the theme palette changes; `ThemeHost` uses it to
    /// rebuild the view tree so the static `Palette` tokens resolve again.
    var generation: Int = 0
}

/// Owns the device-local appearance choices: selected theme and chat
/// background. Nothing here is ever sent over the wire, included in messages,
/// or shared with contacts/relays.
@MainActor
final class ThemeManager: ObservableObject {
    let store: ChatStore
    @Published private(set) var state: AppearanceState
    @Published private(set) var photoImage: UIImage?
    /// Presented by `ThemeHost` (outside the re-rendered content subtree, so
    /// picking a theme does not dismiss the sheet).
    @Published var showingAppearance = false

    init(store: ChatStore) {
        self.store = store
        // Debug/verification hooks, matching the app's `-debug.*` convention:
        //   -debug.theme <ledger|porcelain|clay|nocturne>
        //   -debug.background <pattern|solid>
        //   -debug.appearance   (open the Appearance sheet on launch)
        let args = ProcessInfo.processInfo.arguments
        func argValue(_ flag: String) -> String? {
            guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
            return args[index + 1]
        }
        let debugTheme = argValue("-debug.theme").flatMap(AppThemeID.init(rawValue:))
        let theme = debugTheme ?? store.setting(SettingKey.appTheme).flatMap(AppThemeID.init(rawValue:)) ?? .ledger
        let image = PhotoBackgroundStore.load()
        let debugBackground = argValue("-debug.background").flatMap(ChatBackgroundKind.init(rawValue:))
        var background = debugBackground ?? store.setting(SettingKey.chatBackgroundKind).flatMap(ChatBackgroundKind.init(rawValue:)) ?? .pattern
        if background == .photo, image == nil { background = .pattern }
        let blur = store.setting(SettingKey.chatBackgroundBlur).flatMap(Double.init) ?? 10
        let dim = store.setting(SettingKey.chatBackgroundDim).flatMap(Double.init) ?? 0.35
        self.state = AppearanceState(
            theme: theme,
            background: background,
            photoBlur: min(24, max(0, blur)),
            photoDim: min(0.85, max(0, dim)),
            generation: 0
        )
        self.photoImage = image
        self.showingAppearance = args.contains("-debug.appearance")
        ThemeRuntime.shared.setTheme(theme)
    }

    var themeID: AppThemeID { state.theme }
    var backgroundKind: ChatBackgroundKind { state.background }
    var photoBlur: Double { state.photoBlur }
    var photoDim: Double { state.photoDim }

    func selectTheme(_ id: AppThemeID) {
        guard id != state.theme else { return }
        // Set the runtime first: views rebuilt on the generation change below
        // must resolve the new palette immediately.
        ThemeRuntime.shared.setTheme(id)
        state.theme = id
        state.generation &+= 1
        persist()
    }

    func setBackgroundKind(_ kind: ChatBackgroundKind) {
        guard kind != state.background else { return }
        state.background = kind
        persist()
    }

    /// Downscale + re-encode the picked image (strips EXIF/location metadata),
    /// save it in the app container with file protection, and select it.
    @discardableResult
    func setPhoto(_ image: UIImage) -> Bool {
        guard let normalized = PhotoBackgroundStore.prepare(image),
              PhotoBackgroundStore.save(normalized) else {
            return false
        }
        photoImage = normalized
        state.background = .photo
        persist()
        return true
    }

    func removePhoto() {
        PhotoBackgroundStore.remove()
        photoImage = nil
        if state.background == .photo { state.background = .pattern }
        persist()
    }

    func setPhotoBlur(_ value: Double) {
        state.photoBlur = min(24, max(0, value))
        persist()
    }

    func setPhotoDim(_ value: Double) {
        state.photoDim = min(0.85, max(0, value))
        persist()
    }

    private func persist() {
        store.setSetting(SettingKey.appTheme, state.theme.rawValue)
        store.setSetting(SettingKey.chatBackgroundKind, state.background.rawValue)
        store.setSetting(SettingKey.chatBackgroundBlur, String(format: "%.2f", state.photoBlur))
        store.setSetting(SettingKey.chatBackgroundDim, String(format: "%.2f", state.photoDim))
    }
}

/// Local-only photo background storage. Files live in Application Support,
/// are re-rendered through `UIGraphicsImageRenderer` (no source metadata),
/// downscaled, and protected until first unlock so the app can draw the chat
/// background after a reboot.
enum PhotoBackgroundStore {
    private static let maxDimension: CGFloat = 1600

    static var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("backgrounds", isDirectory: true)
    }

    static var fileURL: URL {
        directoryURL.appendingPathComponent("chat-background.jpg")
    }

    /// Normalize orientation, downscale, and re-encode (JPEG drops EXIF).
    static func prepare(_ image: UIImage, maxDimension: CGFloat = maxDimension) -> UIImage? {
        let sourceSize = image.size
        guard sourceSize.width > 0, sourceSize.height > 0 else { return nil }
        let scale = min(1, maxDimension / max(sourceSize.width, sourceSize.height))
        let target = CGSize(
            width: max(1, floor(sourceSize.width * scale)),
            height: max(1, floor(sourceSize.height * scale))
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    @discardableResult
    static func save(_ image: UIImage) -> Bool {
        guard let data = image.jpegData(compressionQuality: 0.86) else { return false }
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return true
        } catch {
            return false
        }
    }

    static func load() -> UIImage? {
        UIImage(contentsOfFile: fileURL.path)
    }

    static func remove() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
