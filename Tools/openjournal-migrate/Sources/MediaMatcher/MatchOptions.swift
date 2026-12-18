import Foundation

/// A problem with how the command was called. The CLI prints `message` and exits with 2.
public struct UsageError: Error, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// `openjournal-migrate match --export <folder> --immich <https url> --out <folder> [--limit <n>]`.
public struct MatchOptions: Sendable {
    public var export: URL
    public var immich: URL
    public var out: URL
    /// Match only the first `limit` entries (by day).
    public var limit: Int?
    /// From `IMMICH_API_KEY` only. Never printed, never written to a file.
    public var apiKey: String

    public static let usage = """
        Usage: openjournal-migrate match --export <folder> --immich <https url> --out <folder> [--limit <entries>]
               openjournal-migrate review --out <folder> [--export <folder>] [--immich <url>] [--no-open]
               openjournal-migrate import --out <folder> [--commit --server <url> [--invite <code>]] [...]
               openjournal-migrate places --timeline <file> [--timeline <file>…] --server <url> [--invite <code>] [--commit]
        The Immich API key comes from the IMMICH_API_KEY environment variable.
        Run openjournal-migrate import --help or openjournal-migrate places --help for the options of each.
        """

    public static func parse(_ arguments: [String], environment: [String: String]) throws -> MatchOptions {
        guard arguments.first == "match" else { throw UsageError(usage) }
        var values: [String: String] = [:]
        var rest = arguments.dropFirst()
        while let arg = rest.popFirst() {
            let name: String
            let value: String
            if let eq = arg.firstIndex(of: "="), arg.hasPrefix("--") {
                name = String(arg[..<eq])
                value = String(arg[arg.index(after: eq)...])
            } else {
                guard let next = rest.popFirst() else { throw UsageError("\(arg) needs a value.\n\(usage)") }
                name = arg
                value = next
            }
            guard ["--export", "--immich", "--out", "--limit"].contains(name) else {
                throw UsageError("Unknown option \(name).\n\(usage)")
            }
            values[name] = value
        }
        guard let export = values["--export"], let immich = values["--immich"],
            let out = values["--out"], !export.isEmpty, !out.isEmpty
        else { throw UsageError(usage) }

        var limit: Int?
        if let text = values["--limit"] {
            guard let n = Int(text), n > 0 else {
                throw UsageError("--limit needs a number of entries above 0.")
            }
            limit = n
        }

        let key = (environment["IMMICH_API_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw UsageError("Set IMMICH_API_KEY.") }

        guard let url = immichAddress(immich) else { throw UsageError(badImmich) }

        func folder(_ path: String) -> URL {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        return MatchOptions(
            export: folder(export), immich: url, out: folder(out), limit: limit, apiKey: key)
    }

    static let badImmich = "The Immich URL must start with https:// (http:// only for localhost)."

    /// The address when the API key may be sent to it: https, or plain http only to this Mac
    /// (localhost, 127.0.0.1, ::1). Nil otherwise.
    public static func immichAddress(_ text: String) -> URL? {
        guard let url = URL(string: text), let host = url.host, !host.isEmpty,
            let scheme = url.scheme?.lowercased(),
            scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host))
        else { return nil }
        return url
    }

    /// Creates the out folder with permissions 700, or reuses the out folder of an earlier
    /// run. Refuses a file, and a folder with other things in it, so nothing else is touched.
    public static func prepareOut(_ out: URL) throws {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        if fm.fileExists(atPath: out.path, isDirectory: &isFolder) {
            guard isFolder.boolValue else { throw UsageError("The out path is a file. Give a folder.") }
            let names = ((try? fm.contentsOfDirectory(atPath: out.path)) ?? [])
                .filter { $0 != ".DS_Store" }
            let ours = ["matches.json", "cache", "run.json"].contains(where: names.contains)
            guard names.isEmpty || ours else {
                throw UsageError(
                    "The out folder has other files in it. Give a new folder, or the out folder of an earlier run.")
            }
            do {
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: out.path)
            } catch {
                throw UsageError("Cannot set permissions 700 on the out folder.")
            }
        } else {
            do {
                try fm.createDirectory(
                    at: out, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            } catch {
                throw UsageError("Cannot create the out folder.")
            }
        }
    }

    /// `scheme://host[:port][/path]`, lower-case host, without a trailing `/` or `/api`.
    public static func serverKey(_ url: URL) -> String {
        var path = url.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/api") { path.removeLast(4) }
        let port = url.port.map { ":\($0)" } ?? ""
        return "\(url.scheme?.lowercased() ?? "")://\(url.host?.lowercased() ?? "")\(port)\(path)"
    }

    /// `run.json`. The rules fields are absent in a file from an older version, and `export`
    /// (the export folder of the last match, for the review command) too.
    private struct RunRecord: Codable {
        let immich: String
        var matcherVersion: Int?
        var config: MatcherConfig?
        var export: String?

        init(immich: String, matcherVersion: Int?, config: MatcherConfig?, export: String?) {
            self.immich = immich
            self.matcherVersion = matcherVersion
            self.config = config
            self.export = export
        }

        private enum Keys: String, CodingKey { case immich, matcherVersion, config, export }

        /// Thresholds of another version may not decode; the file is still read.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            immich = try c.decode(String.self, forKey: .immich)
            matcherVersion = try c.decodeIfPresent(Int.self, forKey: .matcherVersion)
            config = (try? c.decodeIfPresent(MatcherConfig.self, forKey: .config)) ?? nil
            export = try c.decodeIfPresent(String.self, forKey: .export)
        }
    }

    private static func runFile(_ out: URL) -> URL { out.appendingPathComponent("run.json") }

    /// Refuses an out folder made with another Immich server: its ids would mean nothing here.
    public static func checkServer(out: URL, immich: URL) throws {
        guard let record = try record(out) else { return }
        guard record.immich == serverKey(immich) else {
            throw UsageError(
                "This out folder was made with another Immich server. Use a new out folder, or the same server address.")
        }
    }

    /// Writes `run.json`: the server address (never the key; the first one recorded is kept),
    /// the matcher version and thresholds of this run, and the export folder (when given; else
    /// the one recorded before is kept).
    public static func recordRun(
        out: URL, immich: URL, config: MatcherConfig, export: URL? = nil
    ) throws {
        let earlier = (try? Data(contentsOf: runFile(out)))
            .flatMap { try? JSONDecoder().decode(RunRecord.self, from: $0) }
        let record = RunRecord(
            immich: earlier?.immich ?? serverKey(immich), matcherVersion: Matcher.version,
            config: config, export: export?.standardizedFileURL.path ?? earlier?.export)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(record).write(to: runFile(out), options: .atomic)
    }

    private static func record(_ out: URL) throws -> RunRecord? {
        guard let data = try? Data(contentsOf: runFile(out)) else { return nil }
        guard let record = try? JSONDecoder().decode(RunRecord.self, from: data) else {
            throw UsageError("run.json in the out folder is damaged. Use a new out folder.")
        }
        return record
    }

    /// The Immich server recorded in `run.json`, or nil when there is no `run.json` yet.
    public static func recordedServer(out: URL) throws -> URL? {
        try record(out).flatMap { URL(string: $0.immich) }
    }

    /// The export folder of the last match, or nil when none is recorded.
    public static func recordedExport(out: URL) throws -> URL? {
        try record(out)?.export.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// True when the folder looks synced (iCloud Drive, a cloud storage provider, Dropbox).
    public static func looksSynced(_ folder: URL) -> Bool {
        let path = folder.standardizedFileURL.path
        if ["/Library/Mobile Documents/", "/Library/CloudStorage/", "/Dropbox/"].contains(where: {
            path.contains($0)
        }) {
            return true
        }
        let values = try? folder.resourceValues(forKeys: [.isUbiquitousItemKey])
        return values?.isUbiquitousItem == true
    }
}

extension MatchOptions: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "MatchOptions(export: \(export.path), immich: \(immich.absoluteString), out: \(out.path), "
            + "limit: \(limit.map(String.init) ?? "none"), apiKey: <redacted>)"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "export": export, "immich": immich, "out": out, "limit": limit as Any,
                "apiKey": "<redacted>",
            ])
    }
}
