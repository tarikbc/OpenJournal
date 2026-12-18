import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Small upright pictures of export files and Immich thumbnails.
enum MediaFrames {
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    /// A picture of `file` at most `maxPixel` on its long side, upright. A video gives its
    /// frame at 0.5 s (or its first frame when shorter). Images are read by content, so a
    /// wrong extension still works.
    static func picture(of file: URL, maxPixel: Int) async throws -> CGImage {
        let isVideoName = videoExtensions.contains(file.pathExtension.lowercased())
        if !isVideoName, let image = thumbnail(CGImageSourceCreateWithURL(file as CFURL, nil), maxPixel) {
            return image
        }
        if let image = try? await videoFrame(file, maxPixel: maxPixel) { return image }
        if Task.isCancelled { throw CancellationError() }
        if isVideoName, let image = thumbnail(CGImageSourceCreateWithURL(file as CFURL, nil), maxPixel) {
            return image
        }
        throw VisionComparerError.unreadablePicture
    }

    static func picture(data: Data, maxPixel: Int) -> CGImage? {
        thumbnail(CGImageSourceCreateWithData(data as CFData, nil), maxPixel)
    }

    /// True when ImageIO knows the format; nothing is decoded.
    static func looksLikeImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetType(source) != nil && CGImageSourceGetCount(source) > 0
    }

    static func jpeg(_ image: CGImage, quality: Double = 0.8) -> Data? {
        let data = NSMutableData()
        guard
            let dest = CGImageDestinationCreateWithData(
                data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(
            dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    private static func thumbnail(_ source: CGImageSource?, _ maxPixel: Int) -> CGImage? {
        guard let source, CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func videoFrame(_ file: URL, maxPixel: Int) async throws -> CGImage {
        let asset = AVURLAsset(url: file)
        let seconds = try await asset.load(.duration).seconds
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        let at = seconds.isFinite && seconds > 0.5 ? 0.5 : 0
        return try await generator.image(at: CMTime(seconds: at, preferredTimescale: 600)).image
    }
}

/// A cache key for a file that changes when the file does: its name, size and modification time.
enum FileStamp {
    static func key(_ file: URL, name: String) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
        let time = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        let text = "\(name)\u{1F}\(size)\u{1F}\(time)"
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
