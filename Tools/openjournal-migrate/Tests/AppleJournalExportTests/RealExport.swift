import Foundation
import Testing

@testable import AppleJournalExport

/// The real export named by `OJ_REAL_EXPORT`, for the env-gated tests. These tests print counts
/// and fixed messages only, so a failure here records a fixed message: the thrown error could
/// hold the folder path.
func realExport() -> ExportParseResult? {
    guard let path = ProcessInfo.processInfo.environment["OJ_REAL_EXPORT"] else { return nil }
    guard let result = try? ExportParser.parse(folder: URL(fileURLWithPath: path)) else {
        Issue.record("REAL export folder has no Entries folder")
        return nil
    }
    return result
}
