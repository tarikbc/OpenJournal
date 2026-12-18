import Foundation
import JournalImport
import MediaMatcher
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
            ["--out", "/tmp/o", "--commit", "--server", "https://journal.test", "--invite", "INVITE-CODE-9"],
            environment: ["IMMICH_API_KEY": "the-read-key-123"])
        for text in [String(describing: options), String(reflecting: options), dumped(options)] {
            #expect(!text.contains("the-read-key-123"))
            #expect(!text.contains("INVITE-CODE-9"))
            #expect(text.contains("<redacted>"))
        }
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
