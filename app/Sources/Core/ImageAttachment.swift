import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Prepares picked photos and videos for sending (M5 polish → media quality):
/// modern iPhone cameras produce 25–75 MB ProRAW/48MP originals and 4K videos
/// of hundreds of MB — re-encoding to a bounded JPEG / 720p H.264 before the
/// upload is what makes sending feel instant instead of a coffee break.
enum ImageAttachment {
    static let maxDimension: CGFloat = 2048
    static let jpegQuality: CGFloat = 0.8

    /// Bounded decode cache for bubble thumbnails / viewer copies. Keyed by
    /// path + size so the full image is never materialized just to draw a
    /// 240 pt bubble.
    private static let thumbnails = NSCache<NSString, UIImage>()

    /// Downscale + re-encode `data` as JPEG. Returns the prepared data and
    /// MIME type, or nil when the input isn't a decodable image (caller
    /// decides: send raw or reject).
    static func prepare(_ data: Data, maxDimension: CGFloat = ImageAttachment.maxDimension) -> (data: Data, mimeType: String)? {
        encodeJPEG(data, maxDimension: maxDimension, quality: jpegQuality)
    }

    /// Quality-aware photo preparation. Full quality keeps the original bytes
    /// and their real MIME type; the other levels re-encode to a bounded JPEG
    /// — unless the original is already smaller and fits the upload cap
    /// (screenshots, PNGs, lightly compressed sources): never send a bigger
    /// file than the one we were handed.
    static func prepare(_ data: Data, quality: MediaQuality, maxBytes: Int = 25 * 1024 * 1024) -> (data: Data, mimeType: String)? {
        guard let maxDimension = quality.imageMaxDimension else {
            return (data, mimeType(forImageData: data))
        }
        guard let encoded = encodeJPEG(data, maxDimension: maxDimension, quality: quality.jpegQuality) else {
            return nil
        }
        if encoded.data.count >= data.count, data.count <= maxBytes {
            return (data, mimeType(forImageData: data))
        }
        return encoded
    }

    private static func encodeJPEG(_ data: Data, maxDimension: CGFloat, quality: CGFloat) -> (data: Data, mimeType: String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let encoded = UIImage(cgImage: scaled).jpegData(compressionQuality: quality)
        guard let encoded, encoded.count < data.count * 2 else { return nil } // sanity: don't balloon
        return (encoded, "image/jpeg")
    }

    /// Real MIME type of image bytes (HEIC, PNG, JPEG…), detected from the data.
    static func mimeType(forImageData data: Data) -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let uti = CGImageSourceGetType(source) as String?,
              let type = UTType(uti) else { return "image/jpeg" }
        return type.preferredMIMEType ?? "image/jpeg"
    }

    // MARK: Video

    /// Transcode a picked video for sending. `full` sends the file untouched;
    /// the other levels export H.264 MP4 with the index at the front
    /// (`shouldOptimizeForNetworkUse`) so playback can start before the whole
    /// file has arrived. Nil when the file is unreadable or even the export
    /// still exceeds `maxBytes`.
    static func prepareVideo(
        url: URL, quality: MediaQuality, maxBytes: Int = 25 * 1024 * 1024
    ) async -> (data: Data, mimeType: String, durationMs: Int, thumbnail: UIImage?)? {
        let asset = AVURLAsset(url: url)
        let seconds = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
        let durationMs = Int((seconds.isFinite ? max(0, seconds) : 0) * 1000)
        let thumbnail = await videoThumbnail(asset)

        if let preset = quality.videoPreset, let exported = await exportVideo(asset, preset: preset),
           exported.count <= maxBytes {
            return (exported, "video/mp4", durationMs, thumbnail)
        }
        // Full quality (or a failed export): the original file, if it fits.
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= maxBytes else {
            return nil
        }
        let ext = url.pathExtension.lowercased()
        let mime: String
        switch ext {
        case "mov": mime = "video/quicktime"
        case "mp4", "m4v": mime = "video/mp4"
        default: mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "video/quicktime"
        }
        return (data, mime, durationMs, thumbnail)
    }

    private static func exportVideo(_ asset: AVURLAsset, preset: String) async -> Data? {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { return nil }
        session.shouldOptimizeForNetworkUse = true
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("meshage-video-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: out) }

        if #available(iOS 18.0, *) {
            do {
                try await session.export(to: out, as: .mp4)
            } catch {
                return nil
            }
            return try? Data(contentsOf: out, options: .mappedIfSafe)
        } else {
            session.outputURL = out
            session.outputFileType = .mp4
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { cont.resume() }
            }
            guard session.status == .completed else { return nil }
            return try? Data(contentsOf: out, options: .mappedIfSafe)
        }
    }

    private static func videoThumbnail(_ asset: AVURLAsset) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        guard let (cgImage, _) = try? await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600)) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// Decode a bounded-size copy of the image at `url` (ImageIO downsamples
    /// during decode, so memory stays proportional to the thumbnail).
    static func thumbnail(at url: URL, maxPixelSize: CGFloat) -> UIImage? {
        let key = "\(url.path)#\(Int(maxPixelSize))" as NSString
        if let cached = thumbnails.object(forKey: key) { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let image = UIImage(cgImage: cgImage)
        thumbnails.setObject(image, forKey: key)
        return image
    }

    /// "1.2 MB" — file-card size label.
    static func formattedSize(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
