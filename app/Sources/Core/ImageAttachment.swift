import UIKit

/// Prepares picked images for attachment (M5 polish): modern iPhone cameras
/// produce 25–75 MB ProRAW/48MP originals — re-encode to a bounded JPEG so
/// relay blob uploads stay well under `RELAY_MAX_BLOB_BYTES` and mobile
/// uploads stay sane.
enum ImageAttachment {
    static let maxDimension: CGFloat = 2048
    static let jpegQuality: CGFloat = 0.8

    /// Downscale + re-encode `data` as JPEG. Returns the prepared data and
    /// MIME type, or nil when the input isn't a decodable image (caller
    /// decides: send raw or reject).
    static func prepare(_ data: Data, maxDimension: CGFloat = ImageAttachment.maxDimension) -> (data: Data, mimeType: String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let encoded = UIImage(cgImage: scaled).jpegData(compressionQuality: jpegQuality)
        guard let encoded, encoded.count < data.count * 2 else { return nil } // sanity: don't balloon
        return (encoded, "image/jpeg")
    }
}
