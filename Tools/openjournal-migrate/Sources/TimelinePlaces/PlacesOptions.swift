import Foundation
import JournalImport
import MediaMatcher
import OpenJournalCore

/// `openjournal-migrate places --timeline <file> [--timeline <file>…] --server <url> [--invite <code>]
/// [--commit]`.
///
/// A dry run unless `--commit`. Both modes read the journal (Decision 2), so `--server` is always
/// needed. No secret is ever an option: the recovery key comes from a hidden prompt, the device
/// token from the Keychain.
public struct PlacesOptions: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The Google Maps Timeline exports, in the order given (the first wins a duplicate visit).
    public var timelines: [URL]
    /// The OpenJournal server.
    public var server: URL
    /// The invite code for the first run on this Mac.
    public var invite: String?
    /// Add the places. Without it: a dry run, which changes nothing and sends nothing to Apple.
    public var commit: Bool

    public init(timelines: [URL], server: URL, invite: String? = nil, commit: Bool = false) {
        self.timelines = timelines
        self.server = server
        self.invite = invite
        self.commit = commit
    }

    public static let usage = """
        Usage: openjournal-migrate places --timeline <file> [--timeline <file>…] --server <url> [--invite <code>] [--commit]
        Adds the places of a Google Maps Timeline export to the journal entries that have no places.
        A dry run unless --commit: it reads the journal and shows counts; it changes nothing and sends nothing to
        Apple. --commit adds the places; it asks Apple's reverse geocoder for the names the journal does not have.
        Both modes pair this Mac with the server as "Mac places" on the first run (--invite: the 8-character code of
        openjournal invite) and ask for the recovery key at a hidden prompt. Give the same --server on every run.
        """

    private static let flags: Set<String> = ["--commit"]
    private static let valued: Set<String> = ["--timeline", "--server", "--invite"]

    /// Throws `UsageError`. A message never shows a value: an argument can be a secret typed by
    /// mistake.
    public static func parse(_ arguments: [String]) throws -> PlacesOptions {
        guard arguments.first == "places" else { throw UsageError(usage) }
        var timelines: [String] = []
        var values: [String: String] = [:]
        var set: Set<String> = []
        var rest = arguments.dropFirst()
        while let arg = rest.popFirst() {
            var name = arg
            var inline: String?
            if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
                name = String(arg[..<eq])
                inline = String(arg[arg.index(after: eq)...])
            }
            if name == "--help" || name == "-h" { throw UsageError(usage) }
            if ["--recovery-key", "--token", "--key", "--api-key"].contains(name) {
                throw UsageError(
                    "No key is ever an option. The command asks for the recovery key at a hidden prompt.\n\(usage)")
            }
            if flags.contains(name) {
                guard inline == nil else { throw UsageError("\(name) takes no value.\n\(usage)") }
                guard set.insert(name).inserted else { throw UsageError("\(name) is given twice.\n\(usage)") }
                continue
            }
            guard valued.contains(name) else {
                throw UsageError("An argument is not an option of places.\n\(usage)")
            }
            guard let value = inline ?? rest.popFirst() else { throw UsageError("\(name) needs a value.\n\(usage)") }
            if name == "--timeline" {
                timelines.append(value)
                continue
            }
            guard values[name] == nil else { throw UsageError("\(name) is given twice.\n\(usage)") }
            values[name] = value
        }

        guard !timelines.isEmpty else {
            throw UsageError("--timeline <file> is needed: a Google Maps Timeline export (see README).\n\(usage)")
        }
        guard timelines.allSatisfy({ !$0.isEmpty }) else { throw UsageError("--timeline needs a file.\n\(usage)") }
        guard let text = values["--server"] else {
            throw UsageError("--server <url> is needed: the OpenJournal server.\n\(usage)")
        }
        guard let server = MatchOptions.immichAddress(text) else {
            throw UsageError("The server URL must start with https:// (http:// only for localhost).")
        }
        var invite: String?
        if let value = values["--invite"] {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw UsageError("--invite needs the code that openjournal invite gave.") }
            // Never shown: a secret can be given here by mistake.
            if (try? RecoveryKey(parsing: value)) != nil {
                throw UsageError(
                    "That --invite value is a recovery key. Never put the recovery key in the command line: the command asks for it at a hidden prompt. Remove the command from the shell history, then give the invite code."
                )
            }
            guard ImportOptions.isInviteCode(trimmed) else {
                throw UsageError(
                    "--invite needs the 8-character code that openjournal invite gave (letters and digits; \"-\" and spaces are ignored)."
                )
            }
            invite = trimmed
        }
        return PlacesOptions(
            timelines: timelines.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) },
            server: server, invite: invite, commit: set.contains("--commit"))
    }

    // The Timeline paths are left out too: a folder name can be private.
    public var description: String {
        "PlacesOptions(timelines: \(timelines.count) files, server: \(server.absoluteString), "
            + "invite: \(invite == nil ? "none" : "<redacted>"), commit: \(commit))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "timelines": "\(timelines.count) files", "server": server,
                "invite": invite == nil ? "none" : "<redacted>", "commit": commit,
            ])
    }
}
