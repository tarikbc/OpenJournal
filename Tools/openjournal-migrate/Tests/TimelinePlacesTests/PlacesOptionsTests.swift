import Foundation
import MediaMatcher
import OpenJournalCore
import Testing
import TimelinePlaces

private let server = "https://journal.test"
private let file = "/tmp/oj-timeline.json"

private func parse(_ arguments: [String]) throws -> PlacesOptions {
    try PlacesOptions.parse(["places"] + arguments)
}

/// The message of the usage error that `arguments` give, or nil when they parse.
private func usageMessage(_ arguments: [String]) -> String? {
    do {
        _ = try parse(arguments)
        return nil
    } catch let error as UsageError {
        return error.message
    } catch {
        return "not a usage error: \(type(of: error))"
    }
}

@Suite struct PlacesOptionsTests {
    @Test func dryRunIsDefault() throws {
        let options = try parse(["--timeline", file, "--server", server])
        #expect(!options.commit)
        #expect(options.invite == nil)
        #expect(options.server == URL(string: server))
        #expect(options.timelines.map(\.path) == [file])

        let commit = try parse(["--timeline=\(file)", "--server=\(server)", "--commit", "--invite", " ABCD-EFGH "])
        #expect(commit.commit)
        #expect(commit.invite == "ABCD-EFGH")
        #expect(commit.server == URL(string: server))
    }

    @Test func serverIsRequired() {
        #expect(usageMessage(["--timeline", file])?.contains("--server") == true)
        #expect(usageMessage(["--timeline", file, "--commit"])?.contains("--server") == true)
        #expect(usageMessage(["--timeline", file, "--server", ""]) != nil)
        #expect(usageMessage(["--timeline", file, "--server"]) != nil)
    }

    @Test func serverMustBeSecure() throws {
        for bad in ["http://journal.lan", "ftp://journal.test", "journal.test", "https://"] {
            let message = usageMessage(["--timeline", file, "--server", bad])
            #expect(message?.hasPrefix("The server URL must start with https://") == true, "\(bad)")
        }
        for good in ["http://127.0.0.1:8097", "http://localhost:8097", "http://[::1]:8097", "https://journal.test/oj/"] {
            #expect(try parse(["--timeline", file, "--server", good]).server == URL(string: good))
        }
    }

    @Test func timelineIsRequiredAndRepeatable() throws {
        #expect(usageMessage(["--server", server])?.contains("--timeline") == true)
        #expect(usageMessage(["--server", server, "--timeline", ""]) != nil)
        for empty in [["--timeline="], ["--timeline", ""], ["--timeline", file, "--timeline="]] {
            let message = usageMessage(["--server", server] + empty)
            #expect(message?.hasPrefix("--timeline needs a file.\n") == true)
            #expect(message?.hasSuffix(PlacesOptions.usage) == true)
        }
        #expect(usageMessage(["--server", server, "--timeline"]) != nil)
        let options = try parse(["--timeline", "~/Timeline/a.json", "--server", server, "--timeline=/tmp/b.json"])
        #expect(
            options.timelines.map(\.path) == [("~/Timeline/a.json" as NSString).expandingTildeInPath, "/tmp/b.json"])
        #expect(!options.timelines[0].path.contains("~"))
    }

    @Test func inviteMustBeAnInviteCode() throws {
        let base = ["--timeline", file, "--server", server, "--invite"]
        // 8 Crockford Base32 characters in any case; "-" and spaces are ignored, as the server does.
        for good in ["ABCD-1234", "abcd-efgh", "ABCD EFGH", "01234567", "Z9Z9-Z9Z9"] {
            #expect(try parse(base + [good]).invite == good, "\(good.count)")
        }
        let bad = ["INV-1", "ABCDEFGHJ", "ABCD-EFG", "ABCD-EFGO", "ABCD-EFGU", "ABCD_EFGH", "ABCD-EFGÉ"]
        for value in bad {
            let message = usageMessage(base + [value])
            #expect(message?.hasPrefix("--invite needs the 8-character code") == true, "\(value.count)")
            #expect(message?.contains(value) == false)
        }
        #expect(usageMessage(base + ["  "])?.hasPrefix("--invite needs the code") == true)
    }

    @Test func recoveryKeyIsNeverAnOption() {
        let secret = "ABCDE-FGHJK-MNPQR"
        for name in ["--recovery-key", "--token", "--key", "--api-key"] {
            for arguments in [
                ["--timeline", file, "--server", server, name, secret],
                ["--timeline", file, "--server", server, "\(name)=\(secret)"],
            ] {
                let message = usageMessage(arguments)
                #expect(
                    message?.hasPrefix(
                        "No key is ever an option. The command asks for the recovery key at a hidden prompt.") == true,
                    "\(name)")
                #expect(message?.contains(secret) == false)
            }
        }
    }

    @Test func recoveryKeyAsInviteIsRefused() {
        let recovery = RecoveryKey.generate().displayText
        for value in [recovery, recovery.lowercased().replacingOccurrences(of: "-", with: " ")] {
            let message = usageMessage(["--timeline", file, "--server", server, "--invite", value])
            #expect(message?.hasPrefix("That --invite value is a recovery key.") == true)
            #expect(message?.contains(value) == false)
            #expect(message?.contains(String(recovery.prefix(5))) == false)
        }
    }

    @Test func unknownOptionIsRefused() {
        let secret = "s3cret-value-123"
        let base = ["--timeline", file, "--server", server]
        let cases: [[String]] = [
            base + ["--secret", secret],
            base + ["--secret=\(secret)"],
            base + [secret],
            base + ["--server", "https://\(secret).test"],
            base + ["--invite", "ABCD-EFGH", "--invite", secret],
            base + ["--commit", "--commit"],
            base + ["--commit=\(secret)"],
            ["--timeline", file, "--server", server, "--upload-key", secret],
        ]
        for arguments in cases {
            let message = usageMessage(arguments)
            #expect(message != nil, "\(arguments.count)")
            #expect(message?.contains(secret) == false)
        }
        #expect(usageMessage(base + ["--server", server])?.hasPrefix("--server is given twice.") == true)
        #expect(usageMessage(base + ["--commit", "--commit"])?.hasPrefix("--commit is given twice.") == true)
        #expect(usageMessage(base + ["--commit=yes"])?.hasPrefix("--commit takes no value.") == true)
        #expect(throws: UsageError.self) { try PlacesOptions.parse(["import"] + base) }
    }

    @Test func descriptionRedactsTheInvite() throws {
        let options = try parse([
            "--timeline", "/tmp/Private Name/location-history.json", "--server", server, "--invite", "ZXCV-BNM9",
            "--commit",
        ])
        for text in [String(describing: options), String(reflecting: options), dumped(options)] {
            #expect(!text.contains("ZXCV-BNM9"))
            #expect(!text.contains("Private Name"))
            #expect(text.contains("<redacted>"))
        }
    }

    @Test func usageListsPlaces() {
        #expect(MatchOptions.usage.contains("openjournal-migrate places --timeline <file>"))
        #expect(
            MatchOptions.usage.contains(
                "       openjournal-migrate places --timeline <file> [--timeline <file>…] --server <url> [--invite <code>] [--commit]"
            ))
        #expect(PlacesOptions.usage.contains("openjournal-migrate places --timeline <file>"))
        #expect(usageMessage(["--help"]) == PlacesOptions.usage)
        #expect(usageMessage(["-h"]) == PlacesOptions.usage)
    }
}

private func dumped(_ value: Any) -> String {
    var text = ""
    dump(value, to: &text)
    return text
}
