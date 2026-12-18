import AVFoundation
import Foundation
import ImageIO

/// Pixel size after orientation, and the duration for videos.
public struct MediaInfo: Codable, Sendable, Equatable {
    public let isVideo: Bool
    /// Width after orientation or the preferred transform.
    public let width: Int
    /// Height after orientation or the preferred transform.
    public let height: Int
    /// Seconds. Nil for images.
    public let duration: Double?

    public init(isVideo: Bool, width: Int, height: Int, duration: Double?) {
        self.isVideo = isVideo
        self.width = width
        self.height = height
        self.duration = duration
    }
}

public enum MediaProbeError: Error, Equatable {
    case unreadable(String)
}

public enum MediaProbe {
    private static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    /// Probe an image or a video. Images are read by content (ImageIO), so a wrong
    /// extension still works. Throws `MediaProbeError.unreadable` when neither reader can.
    public static func probe(_ file: URL) async throws -> MediaInfo {
        let isVideoName = videoExtensions.contains(file.pathExtension.lowercased())
        if !isVideoName, let info = probeImage(file) { return info }
        if let info = await probeVideo(file) { return info }
        if isVideoName, let info = probeImage(file) { return info }
        throw MediaProbeError.unreadable(file.lastPathComponent)
    }

    private static func probeImage(_ file: URL) -> MediaInfo? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
            CGImageSourceGetCount(source) > 0,
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
            let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
            w > 0, h > 0
        else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let swap = (5...8).contains(orientation)
        return MediaInfo(
            isVideo: false, width: swap ? h : w, height: swap ? w : h, duration: nil)
    }

    private static func probeVideo(_ file: URL) async -> MediaInfo? {
        let asset = AVURLAsset(url: file)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
            let track = tracks.first,
            let (size, transform) = try? await track.load(.naturalSize, .preferredTransform),
            let duration = try? await asset.load(.duration)
        else { return nil }
        let rect = CGRect(origin: .zero, size: size).applying(transform)
        let w = Int(abs(rect.width).rounded())
        let h = Int(abs(rect.height).rounded())
        let seconds = duration.seconds
        guard w > 0, h > 0, seconds.isFinite else { return nil }
        return MediaInfo(isVideo: true, width: w, height: h, duration: seconds)
    }
}
