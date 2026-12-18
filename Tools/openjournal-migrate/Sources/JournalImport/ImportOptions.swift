import Foundation
import MediaMatcher

/// `openjournal-migrate import --out <folder> [--export <folder>] [--time-zone <IANA id>]
/// [--allow-undecided] [--immich <url>] [--commit --server <url> [--invite <code>]
/// [--accept-restored-server]] [--upload-unmatched [--upload-key-item <Keychain service>]]`.
///
/// A dry run unless `--commit`. No secret is ever an option: the recovery key and the upload key
/// come from a hidden prompt (or the upload key from a Keychain item), the device token from the
/// Keychain, and the Immich read key from `IMMICH_API_KEY` (as `match` and `review`).
public struct ImportOptions: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The out folder of the match run (`matches.json`, `decisions.json`, `run.json`).
    public var out: URL
    /// The extracted export; nil to use the one the match run recorded in `run.json`.
    public var export: URL?
    /// The time zone of the imported entries (their 21:00 fallback time and the upload dates).
    public var timeZone: TimeZone
    /// Import review items without a choice, without a link.
    public var allowUndecided: Bool
    /// Store the entries on the server. Without it: a dry run, which contacts no OpenJournal server.
    public var commit: Bool
    /// The OpenJournal server (with `--commit` only).
    public var server: URL?
    /// The invite code for the first commit run on this Mac (with `--commit` only).
    public var invite: String?
    /// Continue after the server was restored (with `--commit` only; only after every app has
    /// synced with the restored server).
    public var acceptRestoredServer: Bool
    /// Upload to Immich the media it does not have (a commit uploads; a dry run counts them).
    public var uploadUnmatched: Bool
    /// The Keychain service of the Immich upload key; nil to type it at a hidden prompt.
    public var uploadKeyItem: String?
    /// The Immich address; when given it must be the one `match` recorded in `run.json`.
    public var immich: URL?
    /// From `IMMICH_API_KEY` only (read only: checks the picks from "Show more from Immich").
    public var immichReadKey: String?

    public init(
        out: URL, export: URL? = nil, timeZone: TimeZone = Self.defaultTimeZone, allowUndecided: Bool = false,
        commit: Bool = false, server: URL? = nil, invite: String? = nil, acceptRestoredServer: Bool = false,
        uploadUnmatched: Bool = false, uploadKeyItem: String? = nil, immich: URL? = nil, immichReadKey: String? = nil
    ) {
        self.out = out
        self.export = export
        self.timeZone = timeZone
        self.allowUndecided = allowUndecided
        self.commit = commit
        self.server = server
        self.invite = invite
        self.acceptRestoredServer = acceptRestoredServer
        self.uploadUnmatched = uploadUnmatched
        self.uploadKeyItem = uploadKeyItem
        self.immich = immich
        self.immichReadKey = immichReadKey
    }

    public static let defaultTimeZone = TimeZone(identifier: "America/Sao_Paulo")!

    public static let usage = """
        Usage: openjournal-migrate import --out <folder> [--export <folder>] [--time-zone <IANA id>] [--allow-undecided]
                 [--immich <url>] [--commit --server <url> [--invite <code>] [--accept-restored-server]]
                 [--upload-unmatched [--upload-key-item <Keychain service>]]
        A dry run unless --commit: it sends nothing. --commit stores the entries on the OpenJournal server; the
        recovery key is typed at a hidden prompt. --invite is needed on the first commit run only.
        IMMICH_API_KEY (asset.read) checks the picks from "Show more from Immich"; a commit needs it when there are any.
        --upload-unmatched uploads the media Immich does not have; the upload key needs asset.upload and asset.read.
        --accept-restored-server: use it ONLY after every app has synced with the restored server.
        """

    private static let flags: Set<String> = [
        "--allow-undecided", "--commit", "--accept-restored-server", "--upload-unmatched",
    ]
    private static let valued: Set<String> = [
        "--out", "--export", "--time-zone", "--server", "--invite", "--upload-key-item", "--immich",
    ]

    public static func parse(_ arguments: [String], environment: [String: String]) throws -> ImportOptions {
        guard arguments.first == "import" else { throw UsageError(usage) }
        var values: [String: String] = [:]
        var set: Set<String> = []
        var rest = arguments.dropFirst()
        while let arg = rest.popFirst() {
            // Only a known option name is ever shown: an argument can be a secret typed by mistake.
            var name = arg
            var inline: String?
            if arg.hasPrefix("--"), let eq = arg.firstIndex(of: "=") {
                name = String(arg[..<eq])
                inline = String(arg[arg.index(after: eq)...])
            }
            if name == "--help" || name == "-h" { throw UsageError(usage) }
            if ["--recovery-key", "--upload-key", "--token", "--api-key", "--key"].contains(name) {
                throw UsageError(
                    "No key is ever an option. The import asks for the recovery key at a hidden prompt.\n\(usage)")
            }
            if flags.contains(name) {
                guard inline == nil else { throw UsageError("\(name) takes no value.\n\(usage)") }
                guard set.insert(name).inserted else { throw UsageError("\(name) is given twice.\n\(usage)") }
                continue
            }
            guard valued.contains(name) else {
                throw UsageError("An argument is not an option of import.\n\(usage)")
            }
            guard let value = inline ?? rest.popFirst() else { throw UsageError("\(name) needs a value.\n\(usage)") }
            guard values[name] == nil else { throw UsageError("\(name) is given twice.\n\(usage)") }
            values[name] = value
        }

        guard let out = values["--out"], !out.isEmpty else { throw UsageError(usage) }
        if let export = values["--export"], export.isEmpty { throw UsageError("--export needs a folder.") }

        var timeZone = defaultTimeZone
        if let id = values["--time-zone"] {
            guard !id.isEmpty, let zone = TimeZone(identifier: id) else {
                throw UsageError("--time-zone needs an IANA time zone id, for example America/Sao_Paulo.")
            }
            timeZone = zone
        }

        let commit = set.contains("--commit")
        var server: URL?
        if let text = values["--server"] {
            guard commit else { throw UsageError("--server goes with --commit: a dry run contacts no server.") }
            guard let url = MatchOptions.immichAddress(text) else {
                throw UsageError("The server URL must start with https:// (http:// only for localhost).")
            }
            server = url
        }
        if commit, server == nil { throw UsageError("--commit needs --server <url>: the OpenJournal server.") }
        if let invite = values["--invite"] {
            guard commit else { throw UsageError("--invite goes with --commit.") }
            guard !invite.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw UsageError("--invite needs the code that openjournal invite gave.")
            }
        }
        if set.contains("--accept-restored-server"), !commit {
            throw UsageError("--accept-restored-server goes with --commit.")
        }

        let uploadUnmatched = set.contains("--upload-unmatched")
        if let item = values["--upload-key-item"] {
            guard uploadUnmatched else { throw UsageError("--upload-key-item goes with --upload-unmatched.") }
            guard !item.isEmpty else { throw UsageError("--upload-key-item needs a Keychain service name.") }
        }

        var immich: URL?
        if let text = values["--immich"] {
            guard let url = MatchOptions.immichAddress(text) else {
                throw UsageError("The Immich URL must start with https:// (http:// only for localhost).")
            }
            immich = url
        }

        func folder(_ path: String) -> URL {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        let key = (environment["IMMICH_API_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return ImportOptions(
            out: folder(out), export: values["--export"].map(folder), timeZone: timeZone,
            allowUndecided: set.contains("--allow-undecided"), commit: commit, server: server,
            invite: values["--invite"]?.trimmingCharacters(in: .whitespacesAndNewlines),
            acceptRestoredServer: set.contains("--accept-restored-server"), uploadUnmatched: uploadUnmatched,
            uploadKeyItem: values["--upload-key-item"], immich: immich, immichReadKey: key.isEmpty ? nil : key)
    }

    public var description: String {
        "ImportOptions(out: \(out.path), export: \(export?.path ?? "from run.json"), timeZone: \(timeZone.identifier), "
            + "allowUndecided: \(allowUndecided), commit: \(commit), server: \(server?.absoluteString ?? "none"), "
            + "invite: \(invite == nil ? "none" : "<redacted>"), acceptRestoredServer: \(acceptRestoredServer), "
            + "uploadUnmatched: \(uploadUnmatched), uploadKeyItem: \(uploadKeyItem ?? "none"), "
            + "immich: \(immich?.absoluteString ?? "from run.json"), "
            + "immichReadKey: \(immichReadKey == nil ? "none" : "<redacted>"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "out": out, "export": export as Any, "timeZone": timeZone.identifier, "allowUndecided": allowUndecided,
                "commit": commit, "server": server as Any, "invite": invite == nil ? "none" : "<redacted>",
                "acceptRestoredServer": acceptRestoredServer, "uploadUnmatched": uploadUnmatched,
                "uploadKeyItem": uploadKeyItem as Any, "immich": immich as Any,
                "immichReadKey": immichReadKey == nil ? "none" : "<redacted>",
            ])
    }
}
