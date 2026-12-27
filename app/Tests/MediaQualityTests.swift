import UIKit
import XCTest
@testable import Meshage

/// Photo preparation per media-quality level: full keeps the original bytes,
/// balanced/small re-encode to bounded JPEGs that are much smaller.
final class MediaQualityTests: XCTestCase {
    /// A large, photo-like (noisy) PNG so JPEG re-encoding has real work to do.
    private func largePNG(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { ctx in
            let cg = ctx.cgContext
            var seed: UInt32 = 0x1234_5678
            func next() -> CGFloat {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return CGFloat((seed >> 16) & 0xFF) / 255.0
            }
            for y in stride(from: 0, to: height, by: 8) {
                for x in stride(from: 0, to: width, by: 8) {
                    cg.setFillColor(red: next(), green: next(), blue: next(), alpha: 1)
                    cg.fill(CGRect(x: x, y: y, width: 8, height: 8))
                }
            }
        }
        return image.pngData()!
    }

    private func longestEdge(_ data: Data) throws -> CGFloat {
        let image = try XCTUnwrap(UIImage(data: data))
        return max(image.size.width, image.size.height) * image.scale
    }

    /// Per-pixel noise — incompressible by both PNG and JPEG, like the fine
    /// detail of a real photograph.
    private func noisePNG(width: Int, height: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var seed: UInt32 = 0x9E37_79B9
        for i in 0..<bytes.count {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            bytes[i] = UInt8((seed >> 24) & 0xFF)
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        let cg = CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        return UIImage(cgImage: cg).pngData()!
    }

    /// A camera-like original: JPEG at full quality of a detailed 3200×2000 frame.
    private func cameraLikeJPEG() -> Data {
        let image = UIImage(data: noisePNG(width: 3200, height: 2000))!
        return image.jpegData(compressionQuality: 1.0)!
    }

    func testPhotoQualityLevels() throws {
        let original = cameraLikeJPEG()
        XCTAssertGreaterThan(original.count, 2_000_000, "test fixture should be a large original")

        // Full quality: byte-for-byte the original, with its real MIME type.
        let full = try XCTUnwrap(ImageAttachment.prepare(original, quality: .full))
        XCTAssertEqual(full.data, original)
        XCTAssertEqual(full.mimeType, "image/jpeg")

        // Balanced: a JPEG no larger than 2048 px on its long edge, much smaller.
        let balanced = try XCTUnwrap(ImageAttachment.prepare(original, quality: .balanced))
        XCTAssertEqual(balanced.mimeType, "image/jpeg")
        XCTAssertLessThanOrEqual(try longestEdge(balanced.data), 2048)
        XCTAssertLessThan(balanced.data.count, original.count / 2, "re-encode should shrink a camera-sized image dramatically")

        // Small: 1280 px, smaller still.
        let small = try XCTUnwrap(ImageAttachment.prepare(original, quality: .small))
        XCTAssertEqual(small.mimeType, "image/jpeg")
        XCTAssertLessThanOrEqual(try longestEdge(small.data), 1280)
        XCTAssertLessThan(small.data.count, balanced.data.count)
    }

    func testReencodeIsNeverLargerThanTheOriginal() throws {
        // A source that compresses unusually well as PNG (tiled noise): the
        // JPEG re-encode would be bigger, so the original is kept as-is.
        let original = largePNG(width: 3200, height: 2000)
        let prepared = try XCTUnwrap(ImageAttachment.prepare(original, quality: .balanced))
        XCTAssertEqual(prepared.data, original)
        XCTAssertEqual(prepared.mimeType, "image/png")
    }

    @MainActor
    func testQualitySettingDefaultsToBalancedAndReadsBack() throws {
        let store = ChatStore(database: try AppDatabase.inMemory())
        XCTAssertEqual(MediaQuality.current(from: store), .balanced)
        store.setSetting(MediaQuality.settingKey, MediaQuality.small.rawValue)
        XCTAssertEqual(MediaQuality.current(from: store), .small)
        store.setSetting(MediaQuality.settingKey, MediaQuality.full.rawValue)
        XCTAssertEqual(MediaQuality.current(from: store), .full)
        store.setSetting(MediaQuality.settingKey, "nonsense")
        XCTAssertEqual(MediaQuality.current(from: store), .balanced)
    }
}

/// The synthesized ringback tone: a well-formed 3-second PCM WAV loop.
final class RingbackToneTests: XCTestCase {
    @MainActor
    func testRingbackIsAWellFormedLoopingWav() {
        let data = RingbackTone.wavData()
        XCTAssertEqual(String(data: data.prefix(4), encoding: .utf8), "RIFF")
        XCTAssertEqual(String(data: data[8..<12], encoding: .utf8), "WAVE")
        // 44-byte header + 3 s at 44.1 kHz, 16-bit mono.
        XCTAssertEqual(data.count, 44 + 3 * 44_100 * 2)
        // First second has signal, the rest is silence (the "ring… ring…" gap).
        let samples = data.dropFirst(44).withUnsafeBytes { $0.bindMemory(to: Int16.self) }
        let tonePeak = samples.prefix(44_100).map { abs(Int($0)) }.max() ?? 0
        let gapPeak = samples.dropFirst(44_100).map { abs(Int($0)) }.max() ?? 0
        XCTAssertGreaterThan(tonePeak, 2000)
        XCTAssertEqual(gapPeak, 0)
    }
}
