import Foundation
import Testing

@testable import TimelinePlaces

/// The real Google Maps Timeline exports for the env-gated tests: `OJ_REAL_TIMELINE` holds their
/// paths, split by ":". Only the controller sets it; the files are only read.
enum RealTimeline {
    static var paths: [String] {
        (ProcessInfo.processInfo.environment["OJ_REAL_TIMELINE"] ?? "").split(separator: ":").map(String.init)
            .filter { !$0.isEmpty }
    }

    static var isEnabled: Bool { !paths.isEmpty }

    static var files: [URL] { paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } }
}

/// The reader on the real Timeline (no server). It prints the count line only, and every failure
/// is a fixed message or a number.
@Suite(.enabled(if: RealTimeline.isEnabled)) struct RealTimelineTests {
    @Test(.timeLimit(.minutes(10))) func realTimelineReads() {
        let read: TimelineRead
        do {
            read = try TimelineReader.read(files: RealTimeline.files)
        } catch {
            Issue.record(Comment(rawValue: "REAL " + PlacesMessages.message(for: error)))
            return
        }
        print("REAL " + read.counts.line)
        let kept = read.counts.kept
        let unreadable = read.counts.unreadable
        let visits = read.counts.visits
        #expect(kept > 0)
        #expect(unreadable * 100 <= visits)
    }
}
