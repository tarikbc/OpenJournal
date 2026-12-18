import Foundation
import JournalImport
import Testing

/// The import's documentation says what the tool does: these phrases are checked word for word.
/// The files are read from the source tree (`#filePath`).
@Suite struct ReadmeTests {
    /// `Tools/openjournal-migrate`.
    private static let tool = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func text(_ url: URL) throws -> String {
        // Joined lines: a phrase may wrap.
        try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")
    }

    private static func readme() throws -> String { try text(tool.appendingPathComponent("README.md")) }

    private static func format() throws -> String {
        try text(
            tool.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("spec/FORMAT.md"))
    }

    /// The `### <title>` section of the README, up to the next heading of level 2 or 3.
    private static func section(_ title: String, in text: String) throws -> String {
        let start = try #require(text.range(of: "### \(title) "))
        let rest = text[start.upperBound...]
        let end =
            [rest.range(of: " ### ")?.lowerBound, rest.range(of: " ## ")?.lowerBound]
            .compactMap { $0 }.min() ?? rest.endIndex
        return String(rest[..<end])
    }

    @Test func deleteTheExportOnlyWhenNothingIsLeft() throws {
        let readme = try Self.readme()
        let procedure = try Self.section("The procedure", in: readme)
        #expect(procedure.contains("**Only when it says to delete the export folder and the out folder**"))
        // The devices and the token go only with the export; a needed rerun keeps them.
        let delete = try #require(procedure.range(of: "**Only when it says to delete the export folder"))
        let revoke = try #require(procedure.range(of: "Then revoke **every** device named \"Mac import\""))
        let token = try #require(procedure.range(of: "delete the device token"))
        #expect(delete.lowerBound < revoke.lowerBound && revoke.lowerBound < token.lowerBound)
        #expect(
            procedure.contains(
                "Keep the export folder, the out folder, and **the device and the token for the next run**"))
        #expect(!procedure.contains("Clean up.** Revoke"))
        #expect(
            procedure.contains("`Keep the export folder: N items are stored nowhere else (see import-report.json)`"))
        for name in [
            "`notInImmich`", "`duplicateInTrash`", "`undecided`", "`attachmentTooLarge`", "`unknownKind`",
            "`tooLarge`", "`conflict`", "`cannotOpen`",
        ] {
            #expect(procedure.contains(name), "\(name)")
        }
        #expect(
            ImportRunner.keepExport(7)
                == "Keep the export folder: 7 items are stored nowhere else (see import-report.json)")
        let uploads = try Self.section("Uploads", in: readme)
        #expect(uploads.contains("**keep the export folder**: for `notInImmich` and `duplicateInTrash` items"))
    }

    @Test func plainRerunShowsNoUpdate() throws {
        let reruns = try Self.section("Reruns", in: try Self.readme())
        #expect(reruns.contains("**A plain rerun must show `updated: 0` in its dry run.**"))
        #expect(reruns.contains("`--allow-content-change`"))
        #expect(reruns.contains("`contentChanged` or `exportIssuesGrew`"))
    }

    @Test func neverAdvisesDeletingTheState() throws {
        let readme = try Self.readme()
        #expect(readme.contains("**Never delete `import-state.json`** while the import is not done."))
        #expect(readme.contains("\"may also mean the state file was lost\""))
        #expect(try Self.section("Uploads", in: readme).contains("`--retry-hidden-duplicates`"))
        for advice in ["remove import-state.json", "delete import-state.json", "remove `import-state.json`"] {
            #expect(!readme.lowercased().contains(advice.lowercased()), "\(advice)")
        }
    }

    @Test func keychainAndInvitesAreDescribedTruly() throws {
        let readme = try Self.readme()
        #expect(readme.contains("**make the invite right before the commit run**"))
        #expect(readme.contains("kept only in the **login Keychain**. On macOS that is a file-based keychain"))
        #expect(readme.contains("not synced to iCloud"))
        #expect(readme.contains("readable while the login keychain is unlocked"))
        #expect(readme.contains("Migration Assistant"))
        #expect(
            readme.contains("A refusal after pairing (no keyring yet, a wrong recovery key) keeps the device token"))
        #expect(readme.contains("Immich deduplicates, so it never stores a file twice"))
        for claim in ["never spends an invite", "never uploads a file twice", "never moved to another device"] {
            #expect(!readme.contains(claim), "\(claim)")
        }
    }

    @Test func rerunRulesAreStated() throws {
        let readme = try Self.readme()
        #expect(readme.contains("**Give the same `--server` address on every rerun.**"))
        #expect(readme.contains("**same Immich user**"))
        #expect(readme.contains("**Import from one export only.**"))
        #expect(readme.contains("revoke **every** device named \"Mac import\""))
        #expect(readme.contains("**Never rerun the import after the journal key changed**"))
        #expect(readme.contains("The request's User-Agent is the macOS default, which names the tool"))
        #expect(readme.contains("Immich does not store it"))
        #expect(!readme.contains("names no device or app"))
        let format = try Self.format()
        #expect(format.contains("the import must never run again after the journal key changed"))
    }
}
