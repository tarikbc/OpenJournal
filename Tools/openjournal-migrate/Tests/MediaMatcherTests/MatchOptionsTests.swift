import Foundation
import Testing

@testable import MediaMatcher

@Suite struct MatchOptionsTests {
    let key = ["IMMICH_API_KEY": "secret"]

    func parse(_ args: String, env: [String: String]? = nil) throws -> MatchOptions {
        try MatchOptions.parse(args.split(separator: " ").map(String.init), environment: env ?? key)
    }

    func message(_ args: String, env: [String: String]? = nil) -> String? {
        do {
            _ = try parse(args, env: env)
            return nil
        } catch let e as UsageError {
            return e.message
        } catch {
            return "\(error)"
        }
    }

    @Test func optionsNeedKeyAndHttps() throws {
        let o = try parse("match --export /e --immich https://photos.example.org --out /o --limit 20")
        #expect(o.export.path == "/e" && o.out.path == "/o" && o.limit == 20)
        #expect(o.immich.absoluteString == "https://photos.example.org")
        #expect(o.apiKey == "secret")
        // The key never shows when the options are printed or dumped.
        var dumped = ""
        dump(o, to: &dumped)
        for text in ["\(o)", String(reflecting: o), dumped] {
            #expect(!text.contains("secret"))
        }
        let eq = try parse("match --export=/e --immich=https://h.example --out=/o")
        #expect(eq.limit == nil && eq.export.path == "/e")
        let home = try parse("match --export=~/e --immich=https://h.example --out=~/o")
        #expect(home.export.path == NSHomeDirectory() + "/e" && home.out.path == NSHomeDirectory() + "/o")

        #expect(message("match --export /e --immich https://h.example --out /o", env: [:]) == "Set IMMICH_API_KEY.")
        #expect(message("match --export /e --immich https://h.example --out /o", env: ["IMMICH_API_KEY": " "]) == "Set IMMICH_API_KEY.")
        #expect(message("match --export /e --immich http://h.example --out /o")?.contains("https") == true)
        #expect(message("match --export /e --immich ftp://h.example --out /o")?.contains("https") == true)
        #expect(message("match --export /e --immich h.example --out /o")?.contains("https") == true)
        // Plain http only to this machine.
        #expect(try parse("match --export /e --immich http://localhost:2283 --out /o").immich.port == 2283)
        #expect(try parse("match --export /e --immich http://127.0.0.1:2283 --out /o").immich.host == "127.0.0.1")

        // Usage problems.
        for bad in [
            "", "export --export /e", "match --immich https://h.example --out /o",
            "match --export /e --out /o", "match --export /e --immich https://h.example",
            "match --export /e --immich https://h.example --out /o --limit 0",
            "match --export /e --immich https://h.example --out /o --limit x",
            "match --export /e --immich https://h.example --out /o --fast",
            "match --export /e --immich https://h.example --out",
        ] {
            #expect(message(bad) != nil, "\(bad)")
        }
    }

    @Test func outFolderIsPrivate() throws {
        let fm = FileManager.default
        let parent = tempFolder("oj-outdir")
        let fresh = parent.appendingPathComponent("new/out")
        try MatchOptions.prepareOut(fresh)
        let mode = try fm.attributesOfItem(atPath: fresh.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)

        // An earlier out folder is fine, and is made private again.
        try Data("[]".utf8).write(to: fresh.appendingPathComponent("matches.json"))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fresh.path)
        try MatchOptions.prepareOut(fresh)
        #expect(try fm.attributesOfItem(atPath: fresh.path)[.posixPermissions] as? Int == 0o700)

        // An unrelated folder with files is refused and left alone.
        let other = tempFolder("oj-outdir")
        try Data("x".utf8).write(to: other.appendingPathComponent("notes.txt"))
        let before = try fm.attributesOfItem(atPath: other.path)[.posixPermissions] as? Int
        #expect(throws: UsageError.self) { try MatchOptions.prepareOut(other) }
        #expect(try fm.attributesOfItem(atPath: other.path)[.posixPermissions] as? Int == before)

        // A folder with only run.json is an earlier out folder too.
        let started = tempFolder("oj-outdir")
        try Data("{}".utf8).write(to: started.appendingPathComponent("run.json"))
        try MatchOptions.prepareOut(started)

        // A file is refused.
        #expect(throws: UsageError.self) {
            try MatchOptions.prepareOut(other.appendingPathComponent("notes.txt"))
        }
    }

    @Test func differentServerRefused() throws {
        let out = tempFolder("oj-outdir")
        let a = URL(string: "https://photos.example.org")!
        // A new out folder takes any server, and remembers it without the key, with the
        // matcher version and thresholds of the run.
        try MatchOptions.checkServer(out: out, immich: a)
        try MatchOptions.recordRun(out: out, immich: a, config: MatcherConfig())
        let saved = try String(contentsOf: out.appendingPathComponent("run.json"), encoding: .utf8)
        #expect(saved.contains("photos.example.org"))
        #expect(!saved.lowercased().contains("key"))
        let record = try #require(
            try JSONSerialization.jsonObject(with: Data(saved.utf8)) as? [String: Any])
        #expect(record["matcherVersion"] as? Int == Matcher.version)
        #expect((record["config"] as? [String: Any])?["acceptDistance"] as? Double == 0.62)
        // The same server, written another way, is fine.
        try MatchOptions.checkServer(out: out, immich: URL(string: "https://PHOTOS.example.org/")!)
        try MatchOptions.checkServer(out: out, immich: URL(string: "https://photos.example.org/api")!)
        // Another server is refused with a clear message.
        do {
            try MatchOptions.checkServer(out: out, immich: URL(string: "https://other.example.org")!)
            Issue.record("another server was accepted")
        } catch let e as UsageError {
            #expect(e.message.contains("another Immich server"))
        }
        // Recording again keeps the first server, and records the new thresholds.
        try MatchOptions.recordRun(out: out, immich: URL(string: "https://photos.example.org/")!, config: MatcherConfig())
        #expect(try String(contentsOf: out.appendingPathComponent("run.json"), encoding: .utf8) == saved)
        try MatchOptions.recordRun(out: out, immich: a, config: MatcherConfig(acceptDistance: 0.5, reviewDistance: 0.8))
        let changed = try String(contentsOf: out.appendingPathComponent("run.json"), encoding: .utf8)
        #expect(changed.contains("photos.example.org") && changed.contains("0.8"))
        try MatchOptions.checkServer(out: out, immich: a)
        // A run.json of matcher version 3 (thresholds without loneTimeAcceptDistance) is read.
        try Data(
            #"{"immich": "https://photos.example.org", "matcherVersion": 3, "config": {"acceptDistance": 0.62, "reviewDistance": 0.85, "pictureReviewAbove": 0.5, "timeTolerance": 2, "aspectTolerance": 0.03, "dayRadius": 1}}"#
                .utf8
        ).write(to: out.appendingPathComponent("run.json"))
        try MatchOptions.checkServer(out: out, immich: a)
        try MatchOptions.recordRun(out: out, immich: a, config: MatcherConfig())
        #expect(try MatchOptions.recordedServer(out: out)?.absoluteString == "https://photos.example.org")
        // The export folder of the last match is recorded, for the review command.
        let export = URL(fileURLWithPath: "/tmp/some export", isDirectory: true)
        try MatchOptions.recordRun(out: out, immich: a, config: MatcherConfig(), export: export)
        #expect(try MatchOptions.recordedExport(out: out)?.path == "/tmp/some export")
        // An older run.json (the server only) is still read.
        try Data(#"{"immich": "https://photos.example.org"}"#.utf8).write(to: out.appendingPathComponent("run.json"))
        try MatchOptions.checkServer(out: out, immich: a)
        #expect(try MatchOptions.recordedExport(out: out) == nil)
        #expect(try MatchOptions.recordedServer(out: out)?.absoluteString == "https://photos.example.org")
        #expect(try MatchOptions.recordedServer(out: tempFolder("oj-outdir")) == nil)
    }
}
