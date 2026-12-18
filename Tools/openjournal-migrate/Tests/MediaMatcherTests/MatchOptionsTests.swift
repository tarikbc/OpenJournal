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

        // A file is refused.
        #expect(throws: UsageError.self) {
            try MatchOptions.prepareOut(other.appendingPathComponent("notes.txt"))
        }
    }
}
