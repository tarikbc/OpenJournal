import Foundation
import JournalImport
import MediaMatcher
import OpenJournalCore
import Testing

private func parse(_ arguments: [String], environment: [String: String] = [:]) throws -> ImportOptions {
    try ImportOptions.parse(["import"] + arguments, environment: environment)
}

/// The message of the usage error that `arguments` give, or nil when they parse.
private func usageMessage(_ arguments: [String], environment: [String: String] = [:]) -> String? {
    do {
        _ = try parse(arguments, environment: environment)
        return nil
    } catch let error as UsageError {
        return error.message
    } catch {
        return "not a usage error: \(type(of: error))"
    }
}

@Suite struct ImportOptionsTests {
    @Test func dryRunIsDefault() throws {
        let options = try parse(["--out", "/tmp/oj-out"])
        #expect(options.out.path == "/tmp/oj-out")
        #expect(!options.commit)
        #expect(options.server == nil)
        #expect(options.invite == nil)
        #expect(options.export == nil)
        #expect(options.immich == nil)
        #expect(!options.allowUndecided)
        #expect(!options.uploadUnmatched)
        #expect(options.uploadKeyItem == nil)
        #expect(!options.acceptRestoredServer)
        #expect(options.immichReadKey == nil)

        let all = try parse(
            [
                "--out=/tmp/oj-out", "--export", "~/Export", "--allow-undecided", "--immich", "https://photos.test",
                "--upload-unmatched", "--upload-key-item", "immich-upload", "--time-zone", "Europe/Lisbon",
            ], environment: ["IMMICH_API_KEY": " read-key \n"])
        #expect(!all.commit)
        #expect(all.export?.path == (("~/Export" as NSString).expandingTildeInPath))
        #expect(all.allowUndecided)
        #expect(all.immich == URL(string: "https://photos.test"))
        #expect(all.uploadUnmatched)
        #expect(all.uploadKeyItem == "immich-upload")
        #expect(all.timeZone.identifier == "Europe/Lisbon")
        #expect(all.immichReadKey == "read-key")
    }

    @Test func outIsRequired() {
        #expect(usageMessage([]) != nil)
        #expect(usageMessage(["--out", ""]) != nil)
        #expect(usageMessage(["--export", "/tmp/x"]) != nil)
    }

    @Test func commitNeedsServer() throws {
        #expect(usageMessage(["--out", "/tmp/o", "--commit"])?.contains("--server") == true)
        let options = try parse(
            ["--out", "/tmp/o", "--commit", "--server", "https://journal.test", "--invite", "ABCD-1234"])
        #expect(options.commit)
        #expect(options.server == URL(string: "https://journal.test"))
        #expect(options.invite == "ABCD-1234")
        // A server without --commit is refused: a dry run never contacts the server.
        #expect(usageMessage(["--out", "/tmp/o", "--server", "https://journal.test"]) != nil)
    }

    @Test func serverMustBeSecure() throws {
        for bad in ["http://journal.lan", "ftp://journal.test", "journal.test", "https://"] {
            #expect(usageMessage(["--out", "/tmp/o", "--commit", "--server", bad]) != nil, "\(bad)")
        }
        for good in ["http://127.0.0.1:8097", "http://localhost:8097", "https://journal.test/oj/"] {
            #expect(try parse(["--out", "/tmp/o", "--commit", "--server", good]).server == URL(string: good))
        }
        // --immich follows the same rule.
        #expect(usageMessage(["--out", "/tmp/o", "--immich", "http://photos.lan"]) != nil)
        #expect(try parse(["--out", "/tmp/o", "--immich", "http://[::1]:2283"]).immich != nil)
    }

    @Test func recoveryKeyIsNeverAnOption() {
        let secret = "ABCDE-FGHJK-MNPQR"
        for arguments in [
            ["--out", "/tmp/o", "--recovery-key", secret],
            ["--out", "/tmp/o", "--recovery-key=\(secret)"],
            ["--out", "/tmp/o", "--commit", "--server", "https://journal.test", "--recovery-key", secret],
            ["--out", "/tmp/o", secret],
            ["--out", "/tmp/o", "--upload-key", secret],
            ["--out", "/tmp/o", "--token=\(secret)"],
        ] {
            let message = usageMessage(arguments)
            #expect(message != nil, "\(arguments.count)")
            // The value never shows in the message.
            #expect(message?.contains(secret) == false)
        }
        for name in ["--recovery-key", "--upload-key", "--token"] {
            #expect(usageMessage(["--out", "/tmp/o", name, secret])?.hasPrefix("No key is ever an option.") == true)
        }
    }

    @Test func timeZoneDefaultAndValidation() throws {
        #expect(try parse(["--out", "/tmp/o"]).timeZone.identifier == "America/Sao_Paulo")
        #expect(try parse(["--out", "/tmp/o", "--time-zone", "Asia/Tokyo"]).timeZone.identifier == "Asia/Tokyo")
        #expect(usageMessage(["--out", "/tmp/o", "--time-zone", "Mars/Base"]) != nil)
        #expect(usageMessage(["--out", "/tmp/o", "--time-zone", ""]) != nil)
    }

    @Test func inviteOnlyWithCommit() {
        #expect(usageMessage(["--out", "/tmp/o", "--invite", "ABCD"]) != nil)
        #expect(usageMessage(["--out", "/tmp/o", "--accept-restored-server"]) != nil)
        #expect(
            usageMessage(["--out", "/tmp/o", "--commit", "--server", "https://journal.test", "--invite", ""]) != nil)
    }

    @Test func uploadKeyItemNeedsUploadUnmatched() throws {
        #expect(usageMessage(["--out", "/tmp/o", "--upload-key-item", "immich-upload"]) != nil)
        #expect(
            usageMessage(["--out", "/tmp/o", "--upload-unmatched", "--upload-key-item", ""]) != nil)
        let options = try parse([
            "--out", "/tmp/o", "--commit", "--server", "https://journal.test", "--upload-unmatched",
            "--upload-key-item", "immich-upload", "--accept-restored-server",
        ])
        #expect(options.uploadUnmatched)
        #expect(options.uploadKeyItem == "immich-upload")
        #expect(options.acceptRestoredServer)
    }

    @Test func flagsTakeNoValueAndOptionsNeedOne() {
        #expect(usageMessage(["--out", "/tmp/o", "--commit=yes", "--server", "https://journal.test"]) != nil)
        #expect(usageMessage(["--out", "/tmp/o", "--export"]) != nil)
        #expect(usageMessage(["--out", "/tmp/o", "--out", "/tmp/p"]) != nil)
    }

    @Test func descriptionRedactsKeys() throws {
        let options = try parse(
            ["--out", "/tmp/o", "--commit", "--server", "https://journal.test", "--invite", "ZXCV-BNM9"],
            environment: ["IMMICH_API_KEY": "the-read-key-123"])
        for text in [String(describing: options), String(reflecting: options), dumped(options)] {
            #expect(!text.contains("the-read-key-123"))
            #expect(!text.contains("ZXCV-BNM9"))
            #expect(text.contains("<redacted>"))
        }
    }

    @Test func inviteMustBeAnInviteCode() throws {
        let commit = ["--out", "/tmp/o", "--commit", "--server", "https://journal.test", "--invite"]
        // 8 Crockford Base32 characters in any case; "-" and spaces are ignored, as the server does.
        for good in ["ABCD-1234", "abcd-efgh", "ABCD EFGH", "01234567", "Z9Z9-Z9Z9"] {
            #expect(try parse(commit + [good]).invite == good, "\(good.count)")
        }
        // Wrong length, letters outside the alphabet (I, L, O, U), other characters.
        let bad = [
            "INV-1", "ABCDEFGHJ", "ABCD-EFG", "ABCD-EFGO", "ABCD-EFGU", "ABCD-EFGI", "ABCD-EFGL", "ABCD_EFGH",
            "ABCD.EFGH", "ABCD-EFGÉ",
        ]
        for value in bad {
            let message = usageMessage(commit + [value])
            #expect(message?.hasPrefix("--invite needs the 8-character code") == true, "\(value.count)")
            #expect(message?.contains(value) == false)
        }
        // The recovery key given by mistake: its own message, and never shown.
        let recovery = RecoveryKey.generate().displayText
        for value in [recovery, recovery.lowercased().replacingOccurrences(of: "-", with: " ")] {
            let message = usageMessage(commit + [value])
            #expect(message?.hasPrefix("That --invite value is a recovery key.") == true)
            #expect(message?.contains(value) == false)
            #expect(message?.contains(String(recovery.prefix(5))) == false)
        }
    }

    @Test func uploadKeyItemIsNeverTheDeviceToken() throws {
        let base = ["--out", "/tmp/o", "--commit", "--server", "https://journal.test", "--upload-unmatched"]
        for item in ["OpenJournal import device", "openjournal IMPORT device", " OpenJournal import device "] {
            #expect(
                usageMessage(base + ["--upload-key-item", item])?.hasPrefix(
                    "--upload-key-item names the Keychain item of the OpenJournal device token.") == true)
        }
        #expect(try parse(base + ["--upload-key-item", "immich-upload"]).uploadKeyItem == "immich-upload")
    }

    @Test func retryHiddenDuplicatesNeedsCommitAndUploads() throws {
        let commit = ["--out", "/tmp/o", "--commit", "--server", "https://journal.test"]
        #expect(usageMessage(["--out", "/tmp/o", "--retry-hidden-duplicates"]) != nil)
        #expect(usageMessage(["--out", "/tmp/o", "--upload-unmatched", "--retry-hidden-duplicates"]) != nil)
        #expect(usageMessage(commit + ["--retry-hidden-duplicates"]) != nil)
        let options = try parse(commit + ["--upload-unmatched", "--retry-hidden-duplicates"])
        #expect(options.retryHiddenDuplicates)
        #expect(!(try parse(commit + ["--upload-unmatched"])).retryHiddenDuplicates)
    }

    @Test func allowContentChangeInBothModes() throws {
        #expect(try parse(["--out", "/tmp/o", "--allow-content-change"]).allowContentChange)
        #expect(!(try parse(["--out", "/tmp/o"])).allowContentChange)
        let commit = try parse([
            "--out", "/tmp/o", "--commit", "--server", "https://journal.test", "--allow-content-change",
        ])
        #expect(commit.allowContentChange)
    }

    @Test func usageListsImport() {
        #expect(ImportOptions.usage.contains("openjournal-migrate import --out <folder>"))
        #expect(ImportOptions.usage.contains("--accept-restored-server"))
        #expect(MatchOptions.usage.contains("openjournal-migrate import --out <folder>"))
    }
}

private func dumped(_ value: Any) -> String {
    var text = ""
    dump(value, to: &text)
    return text
}
