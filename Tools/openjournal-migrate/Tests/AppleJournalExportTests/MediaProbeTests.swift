import AVFoundation
import OpenJournalCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import AppleJournalExport

private func tempURL(_ name: String) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("oj-probe-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent(name)
}

private func solidImage(width: Int, height: Int) throws -> CGImage {
    let ctx = try #require(
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(ctx.makeImage())
}

@discardableResult
private func writeImage(
    _ url: URL, type: UTType, width: Int, height: Int, orientation: Int? = nil
) throws -> Bool {
    let image = try solidImage(width: width, height: height)
    guard
        let dest = CGImageDestinationCreateWithURL(
            url as CFURL, type.identifier as CFString, 1, nil)
    else { return false }
    var props: [CFString: Any] = [:]
    if let orientation { props[kCGImagePropertyOrientation] = orientation }
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    return CGImageDestinationFinalize(dest)
}

private func writeVideo(
    _ url: URL, width: Int, height: Int, seconds: Int, rotation: CGFloat = 0
) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(
        mediaType: .video,
        outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
    input.transform = CGAffineTransform(rotationAngle: rotation)
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    for i in 0..<seconds {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pb = try #require(buffer)
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            memset(base, i % 2 == 0 ? 0x40 : 0xC0, CVPixelBufferGetDataSize(pb))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(10)) }
        adaptor.append(pb, withPresentationTime: CMTime(value: Int64(i), timescale: 1))
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: Int64(seconds), timescale: 1))
    await writer.finishWriting()
    if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
}

@Suite struct MediaProbeTests {
    @Test func orientedSizeFromExif() async throws {
        let url = tempURL("a.jpg")
        try writeImage(url, type: .jpeg, width: 1000, height: 500, orientation: 6)
        let info = try await MediaProbe.probe(url)
        #expect(info == MediaInfo(isVideo: false, width: 500, height: 1000, duration: nil))
    }

    @Test func unrotatedOrientationKeepsSize() async throws {
        let url = tempURL("a.jpg")
        try writeImage(url, type: .jpeg, width: 1000, height: 500, orientation: 3)
        let info = try await MediaProbe.probe(url)
        #expect(info.width == 1000 && info.height == 500)
    }

    @Test func pngSize() async throws {
        let url = tempURL("a.png")
        try writeImage(url, type: .png, width: 300, height: 200)
        let info = try await MediaProbe.probe(url)
        #expect(info == MediaInfo(isVideo: false, width: 300, height: 200, duration: nil))
    }

    @Test func videoSizeAndDuration() async throws {
        let url = tempURL("a.mov")
        try await writeVideo(url, width: 320, height: 240, seconds: 2)
        let info = try await MediaProbe.probe(url)
        #expect(info.isVideo)
        #expect(info.width == 320 && info.height == 240)
        let d = try #require(info.duration)
        #expect(abs(d - 2.0) <= 0.1)
    }

    @Test func rotatedVideoSwapsSize() async throws {
        for (name, angle) in [("r90.mov", CGFloat.pi / 2), ("r270.mov", CGFloat.pi * 3 / 2)] {
            let url = tempURL(name)
            try await writeVideo(url, width: 320, height: 240, seconds: 2, rotation: angle)
            let info = try await MediaProbe.probe(url)
            #expect(info.isVideo && info.width == 240 && info.height == 320, "\(name)")
        }
        let url = tempURL("r180.mov")
        try await writeVideo(url, width: 320, height: 240, seconds: 2, rotation: .pi)
        let info = try await MediaProbe.probe(url)
        #expect(info.width == 320 && info.height == 240)
    }

    @Test func heicOrientationSwapsSize() async throws {
        let url = tempURL("a.heic")
        let written = try writeImage(url, type: .heic, width: 800, height: 400, orientation: 6)
        guard written else { Issue.record("HEIC writing is unavailable on this machine"); return }
        let info = try await MediaProbe.probe(url)
        #expect(info.width == 400 && info.height == 800)
    }

    @Test func wrongExtensionStillWorks() async throws {
        let heic = tempURL("a.jpeg")
        let written = try writeImage(heic, type: .heic, width: 640, height: 480)
        guard written else { Issue.record("HEIC writing is unavailable on this machine"); return }
        let info0 = try await MediaProbe.probe(heic)
        #expect(info0.width == 640 && info0.height == 480 && !info0.isVideo)
        let png = tempURL("b.heic")
        try writeImage(png, type: .png, width: 120, height: 80)
        let info = try await MediaProbe.probe(png)
        #expect(info.width == 120 && info.height == 80)
    }

    @Test func unreadableFileThrows() async throws {
        let url = tempURL("junk.jpg")
        try Data("not media".utf8).write(to: url)
        await #expect(throws: MediaProbeError.self) { try await MediaProbe.probe(url) }
        let video = tempURL("junk.mov")
        try Data("not media".utf8).write(to: video)
        await #expect(throws: MediaProbeError.self) { try await MediaProbe.probe(video) }
    }

    /// Runs only with OJ_REAL_EXPORT set. Prints counts only.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OJ_REAL_EXPORT"] != nil))
    func realExportProbeSample() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["OJ_REAL_EXPORT"])
        let folder = URL(fileURLWithPath: path)
        let fm = FileManager.default
        var root = folder
        if !fm.fileExists(atPath: folder.appendingPathComponent("Entries").path) {
            let subs = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
                .map { folder.appendingPathComponent($0) }
                .filter { fm.fileExists(atPath: $0.appendingPathComponent("Entries").path) }
            root = try #require(subs.first)
        }
        let result = try ExportParser.parse(folder: folder)
        let files = result.entries.flatMap(\.assets).filter { $0.kind.isMatchable }
            .compactMap(\.file)
        let step = max(1, files.count / 200)
        let sample = files.enumerated().filter { $0.offset % step == 0 }.prefix(200).map(\.element)
        var images = 0, videos = 0, failed = 0
        var failedByExt: [String: Int] = [:]
        var histogram: [String: Int] = [:]
        for file in sample {
            do {
                let info = try await MediaProbe.probe(root.appendingPathComponent(file))
                if info.isVideo { videos += 1 } else { images += 1 }
                let ratio = (Double(info.width) / Double(info.height) * 10).rounded() / 10
                histogram[String(ratio), default: 0] += 1
            } catch {
                failed += 1
                failedByExt[URL(fileURLWithPath: file).pathExtension.lowercased(), default: 0] += 1
            }
        }
        print("REAL probed=\(sample.count) of \(files.count) failed=\(failed) images=\(images) videos=\(videos)")
        print("REAL failedByExt=\(failedByExt.sorted { $0.key < $1.key })")
        print("REAL aspectHistogram=\(histogram.sorted { Double($0.key)! < Double($1.key)! })")
        #expect(failed == 0)
    }

    /// Runs only with OJ_REAL_EXPORT, IMMICH_URL and IMMICH_API_KEY set. Prints counts only.
    @Test(
        .enabled(
            if: ["OJ_REAL_EXPORT", "IMMICH_URL", "IMMICH_API_KEY"].allSatisfy {
                ProcessInfo.processInfo.environment[$0] != nil
            }))
    func realSizesAgreeWithImmich() async throws {
        let env = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: try #require(env["OJ_REAL_EXPORT"]))
        let urlString = try #require(env["IMMICH_URL"])
        let client = ImmichClient(
            baseURL: try #require(URL(string: urlString)),
            apiKey: try #require(env["IMMICH_API_KEY"]))
        let fm = FileManager.default
        var root = folder
        if !fm.fileExists(atPath: folder.appendingPathComponent("Entries").path) {
            let subs = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
                .map { folder.appendingPathComponent($0) }
                .filter { fm.fileExists(atPath: $0.appendingPathComponent("Entries").path) }
            root = try #require(subs.first)
        }
        let result = try ExportParser.parse(folder: folder)
        var candidates: [(day: String, file: String, date: Date)] = []
        for entry in result.entries {
            for a in entry.assets where [.photo, .livePhoto, .video].contains(a.kind) {
                if let f = a.file, let d = a.sidecar?.date { candidates.append((entry.day, f, d)) }
            }
        }
        let step = max(1, candidates.count / 40)
        let sample = candidates.enumerated().filter { $0.offset % step == 0 }.prefix(40).map(\.element)
        var dayCache: [String: [ImmichAsset]] = [:]
        struct Tally { var pairs = 0, agree = 0, swapped = 0, differs = 0 }
        var image = Tally(), video = Tally()
        var skipped = 0
        for c in sample {
            if dayCache[c.day] == nil {
                dayCache[c.day] = try await client.assets(on: DayWindow(day: c.day))
            }
            let near = dayCache[c.day]!.filter { abs($0.fileCreatedAt.timeIntervalSince(c.date)) <= 2 }
            guard near.count == 1, let w = near[0].width, let h = near[0].height, w > 0, h > 0,
                let info = try? await MediaProbe.probe(root.appendingPathComponent(c.file))
            else { skipped += 1; continue }
            func ratio(_ a: Int, _ b: Int) -> Double { Double(a) / Double(b) }
            func close(_ x: Double, _ y: Double) -> Bool { abs(x - y) / y <= 0.03 }
            let mine = ratio(info.width, info.height), theirs = ratio(w, h)
            var t = info.isVideo ? video : image
            t.pairs += 1
            if close(mine, theirs) { t.agree += 1 }
            else if close(1 / mine, theirs) { t.swapped += 1 }
            else { t.differs += 1 }
            if info.isVideo { video = t } else { image = t }
        }
        print("LIVE sample=\(sample.count) unmatchedOrSkipped=\(skipped)")
        print("LIVE image pairs=\(image.pairs) agree=\(image.agree) agreeOnlySwapped=\(image.swapped) differs=\(image.differs)")
        print("LIVE video pairs=\(video.pairs) agree=\(video.agree) agreeOnlySwapped=\(video.swapped) differs=\(video.differs)")
    }
}
