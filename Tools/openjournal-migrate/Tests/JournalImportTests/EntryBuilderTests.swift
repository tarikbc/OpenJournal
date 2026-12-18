import AppleJournalExport
import CryptoKit
import Foundation
import JournalImport
import MediaMatcher
import OpenJournalCore
import Testing

private let e1 = ImportFixtures.entry1
private let e2 = ImportFixtures.entry2
private let e3 = ImportFixtures.entry3
private let saoPaulo = TimeZone(identifier: "America/Sao_Paulo")!

private struct ProbeNotExpected: Error {}

private func journalKey(_ bytes: Data = Data(0..<32)) throws -> JournalKey {
    try JournalKey(rawRepresentation: bytes, keyVersion: 1)
}

private func date(_ iso: String) -> Date? { ISO8601DateFormatter().date(from: iso) }

/// The fixture, its plan (undecided items allowed) and a São Paulo builder with the key 0x00..0x1f.
private struct Setup {
    let f: ImportFixture
    let plan: ImportPlan
    let ids: ImportIDs
    let builder: EntryBuilder

    var root: URL { f.export.root }

    static func make() async throws -> Setup {
        let f = try ImportFixtures.make()
        let plan = try await ImportPlanner.plan(
            export: f.export, matches: f.matches, matchesSHA: f.matchesSHA, decisions: f.decisions,
            allowUndecided: true, lookup: nil, requireLookup: false, probe: { _ in throw ProbeNotExpected() })
        let ids = ImportIDs(key: try journalKey())
        return Setup(
            f: f, plan: plan, ids: ids, builder: EntryBuilder(exportRoot: f.export.root, timeZone: saoPaulo, ids: ids))
    }

    func entry(_ file: String) throws -> ResolvedEntry {
        try #require(plan.entries.first { $0.entry.sourceFile == file })
    }

    func build(_ file: String, uploaded: [String: String] = [:]) throws -> BuiltEntry {
        try builder.build(entry(file), uploaded: uploaded)
    }
}

extension ResolvedEntry {
    /// The same entry with another day, or with other assets.
    func with(day: String? = nil, assets: [ResolvedAsset]? = nil) -> ResolvedEntry {
        ResolvedEntry(entry: entry, day: day ?? self.day, assets: assets ?? self.assets)
    }

    /// The same entry with another action for the asset `id`.
    func replacing(_ id: String, action: AssetAction) -> ResolvedEntry {
        with(assets: assets.map { $0.asset.id == id ? ResolvedAsset(asset: $0.asset, action: action) : $0 })
    }

    /// The same entry with one more asset at the end.
    func appending(_ asset: ExportAsset, _ action: AssetAction = .content) -> ResolvedEntry {
        with(assets: assets + [ResolvedAsset(asset: asset, action: action)])
    }
}

extension BuiltEntry {
    func reasons(_ assetId: String) -> [ReportReason] {
        items.filter { $0.assetId == assetId }.map(\.reason)
    }
}

private func immichIds(_ entry: Entry) -> [String] {
    entry.media.compactMap {
        if case .immich(let id) = $0.link { return id }
        return nil
    }
}

private func map(_ id: String, _ visits: [Visit]) -> ExportAsset {
    ExportAsset(id: id, kind: .multiPinMap, file: nil, sidecar: Sidecar(visits: visits))
}

@Suite struct EntryBuilderTests {
    // MARK: Ids

    @Test func idsAreStableVectors() throws {
        let ids = ImportIDs(key: try JournalKey(rawRepresentation: Data(0..<32), keyVersion: 1))
        #expect(
            ids.entryID(sourceFile: "Entries/2026-03-02_River_walk.html").uuidString.lowercased()
                == "afe12003-a4be-8b53-a81e-9407d30310d9")
        #expect(
            ids.attachmentID(entryFile: "Entries/2026-03-03_Quarta.html", assetId: "AUDIO-0001").uuidString
                .lowercased() == "1a101c33-7ab4-8288-b01c-ebe156b1b69e")
    }

    @Test func idsDependOnKeyAndSource() throws {
        let a = ImportIDs(key: try journalKey())
        let b = ImportIDs(key: try journalKey(Data(repeating: 7, count: 32)))
        #expect(a.entryID(sourceFile: e1) != b.entryID(sourceFile: e1))
        #expect(a.entryID(sourceFile: e1) != a.entryID(sourceFile: e2))
        #expect(a.entryID(sourceFile: e1) == a.entryID(sourceFile: e1))
        #expect(a.attachmentID(entryFile: e2, assetId: "A1") != b.attachmentID(entryFile: e2, assetId: "A1"))
        #expect(a.attachmentID(entryFile: e2, assetId: "A1") != a.attachmentID(entryFile: e2, assetId: "A2"))
        #expect(a.attachmentID(entryFile: e2, assetId: "A1") != a.attachmentID(entryFile: e3, assetId: "A1"))
        // The two kinds of id never share an input: "entry|x" is not "attachment|...".
        #expect(a.entryID(sourceFile: "\(e2)|A1") != a.attachmentID(entryFile: e2, assetId: "A1"))
        // A key with another version but the same bytes gives the same ids (the bytes are the key).
        let v3 = ImportIDs(key: try JournalKey(rawRepresentation: Data(0..<32), keyVersion: 3))
        #expect(v3.entryID(sourceFile: e1) == a.entryID(sourceFile: e1))

        for id in [
            a.entryID(sourceFile: e1), a.entryID(sourceFile: e2), b.entryID(sourceFile: e3),
            a.attachmentID(entryFile: e2, assetId: "A1"), b.attachmentID(entryFile: e1, assetId: "X"),
        ] {
            #expect(id.uuid.6 >> 4 == 8)  // version 8
            #expect(id.uuid.8 >> 6 == 0b10)  // RFC 9562 variant
        }
    }

    @Test func idsNeverPrintTheirKey() throws {
        let ids = ImportIDs(key: try journalKey(Data(repeating: 0xAB, count: 32)))
        #expect(String(describing: ids) == "ImportIDs(redacted)")
        #expect(String(reflecting: ids) == "ImportIDs(redacted)")
        #expect(Mirror(reflecting: ids).children.isEmpty)
        // A dump of the builder shows the ids as a redacted leaf, never the derived key.
        var dumped = ""
        dump(EntryBuilder(exportRoot: URL(fileURLWithPath: "/x"), timeZone: saoPaulo, ids: ids), to: &dumped)
        #expect(dumped.contains("ImportIDs(redacted)"))
        #expect(!dumped.contains("SymmetricKey"))
    }

    /// The real export has NFD file names; a copy or a new extraction can write them as NFC. Swift
    /// says the two spellings are equal (==), but their UTF-8 differs: ids, `source` and the hash
    /// must use one form (NFC), or a rerun would make duplicates.
    @Test func idsSourceAndHashIgnoreTheUnicodeForm() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let nfcFile = "Entries/2026-03-07_Caf\u{E9}_A\u{E7}\u{E3}o.html"
        let nfdFile = "Entries/2026-03-07_Cafe\u{301}_Ac\u{327}a\u{303}o.html"
        let nfcAudio = "Resources/\u{C1}udio.m4a"
        let nfdAudio = "Resources/A\u{301}udio.m4a"
        let nfcId = "\u{C1}1"
        let nfdId = "A\u{301}1"
        #expect(nfcFile == nfdFile)
        #expect(Array(nfcFile.utf8) != Array(nfdFile.utf8))
        #expect(nfdFile.precomposedStringWithCanonicalMapping.utf8.elementsEqual(nfcFile.utf8))

        #expect(s.ids.entryID(sourceFile: nfdFile) == s.ids.entryID(sourceFile: nfcFile))
        #expect(
            s.ids.attachmentID(entryFile: nfdFile, assetId: nfdId)
                == s.ids.attachmentID(entryFile: nfcFile, assetId: nfcId))
        #expect(
            s.ids.attachmentID(entryFile: nfdFile, assetId: nfcId)
                == s.ids.attachmentID(entryFile: nfcFile, assetId: nfdId))
        // ASCII names are their own NFC form: the vectors do not change.
        #expect(
            s.ids.entryID(sourceFile: "Entries/2026-03-02_River_walk.html").uuidString.lowercased()
                == "afe12003-a4be-8b53-a81e-9407d30310d9")

        // The same entry, once with NFD names and once with NFC names (the files hold the same bytes,
        // under either name: the file system may or may not tell the two forms apart).
        let html = try Data(contentsOf: s.root.appendingPathComponent(e3))
        let audio = try Data(contentsOf: s.root.appendingPathComponent("Resources/AUDIO-0001.m4a"))
        for name in [nfcFile, nfdFile] { try html.write(to: s.root.appendingPathComponent(name)) }
        for name in [nfcAudio, nfdAudio] { try audio.write(to: s.root.appendingPathComponent(name)) }
        func built(_ file: String, _ id: String, _ audioFile: String) throws -> Entry {
            let asset = ExportAsset(id: id, kind: .audio, file: audioFile, sidecar: nil)
            let entry = ExportEntry(sourceFile: file, day: "2026-03-07", title: "Notes", assets: [asset])
            let resolved = ResolvedEntry(
                entry: entry, day: "2026-03-07", assets: [ResolvedAsset(asset: asset, action: .attachment)])
            return try s.builder.build(resolved, uploaded: [:]).entry
        }
        let fromNFD = try built(nfdFile, nfdId, nfdAudio)
        let fromNFC = try built(nfcFile, nfcId, nfcAudio)
        #expect(fromNFD.id == fromNFC.id)
        #expect(fromNFD.attachments.map(\.id) == fromNFC.attachments.map(\.id))
        #expect(fromNFD.attachments.count == 1)
        #expect(try ImportHash.of(fromNFD) == ImportHash.of(fromNFC))
        for entry in [fromNFD, fromNFC] {
            #expect(entry.source.map { Array($0.utf8) } == Array(("apple-journal:" + nfcFile).utf8))
            #expect(entry.attachments.map { Array($0.fileName.utf8) } == [Array("\u{C1}udio.m4a".utf8)])
        }
    }

    // MARK: Entry fields and times

    @Test func buildsEntryFields() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let built = try s.build(e1)
        let entry = built.entry
        #expect(entry.id == s.ids.entryID(sourceFile: e1))
        #expect(entry.day == "2026-03-02")
        #expect(entry.timeZone == "America/Sao_Paulo")
        #expect(entry.title == "River walk")
        #expect(entry.body == ImportFixtures.entry1Body)
        #expect(entry.source == "apple-journal:Entries/2026-03-02_River_walk.html")
        #expect(entry.conflictOf == nil)
        #expect(entry.schemaVersion == 1)
        #expect(entry.updatedAt == entry.createdAt)
        #expect(entry.attachments.isEmpty)
        #expect(built.attachments.isEmpty)
        #expect(built.items.isEmpty)

        // Entry 2 is untitled; entry 3 keeps its title.
        #expect(try s.build(e2).entry.title == nil)
        #expect(try s.build(e2).entry.body == "A long day at home.")
        #expect(try s.build(e3).entry.title == "Notes")
        #expect(try s.build(e3).entry.source == "apple-journal:\(e3)")
    }

    @Test func titleIsTrimmedAndEmptyIsNil() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        func titled(_ title: String?) throws -> String? {
            let r = try s.entry(e3)
            let entry = ExportEntry(
                sourceFile: r.entry.sourceFile, day: r.entry.day, fileDay: r.entry.fileDay, title: title,
                assets: r.entry.assets)
            return try s.builder.build(ResolvedEntry(entry: entry, day: r.day, assets: r.assets), uploaded: [:])
                .entry.title
        }
        #expect(try titled("  Notes \n") == "Notes")
        #expect(try titled(" \n ") == nil)
        #expect(try titled("") == nil)
        #expect(try titled(nil) == nil)
    }

    @Test func otherTimeZone() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let lisbon = EntryBuilder(exportRoot: s.root, timeZone: TimeZone(identifier: "Europe/Lisbon")!, ids: s.ids)
        let entry = try lisbon.build(s.entry(e3), uploaded: [:]).entry
        #expect(entry.timeZone == "Europe/Lisbon")
        #expect(entry.createdAt == date("2026-03-05T21:00:00Z"))
    }

    @Test func createdAtIsEarliestMediaDate() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        // P1 18:00, L1 17:30, V1 18:10 (UTC).
        #expect(try s.build(e1).entry.createdAt == date("2026-03-02T17:30:00Z"))
        // P2 (link) 22:00, P3 (undecided) 22:05, P4 (upload) 22:10.
        #expect(try s.build(e2).entry.createdAt == date("2026-03-02T22:00:00Z"))
    }

    @Test func createdAtCountsOnlyCarriedAssets() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let entry2 = try s.entry(e2)
        // An omitted asset does not count; an undecided one does.
        let omitted = entry2.replacing("P2", action: .omit)
        #expect(try s.builder.build(omitted, uploaded: [:]).entry.createdAt == date("2026-03-02T22:05:00Z"))
        // An asset that is not imported does not count; an upload does (uploaded or not).
        let notImported = omitted.replacing("P3", action: .notImported(.duplicateAssetId))
        #expect(try s.builder.build(notImported, uploaded: [:]).entry.createdAt == date("2026-03-02T22:10:00Z"))
        // A content asset with a date does not count.
        let dated = ExportAsset(
            id: "M9", kind: .multiPinMap, file: nil,
            sidecar: Sidecar(date: date("2026-03-01T10:00:00Z"), visits: [Visit(latitude: 1, longitude: 2)]))
        #expect(
            try s.builder.build(notImported.appending(dated), uploaded: [:]).entry.createdAt
                == date("2026-03-02T22:10:00Z"))
        // An attachment with a date counts.
        let audio = ExportAsset(
            id: "A1", kind: .audio, file: "Resources/AUDIO-0001.m4a",
            sidecar: Sidecar(date: date("2026-03-02T21:00:00Z")))
        let withAudio = notImported.with(
            assets: notImported.assets.map {
                $0.asset.id == "A1" ? ResolvedAsset(asset: audio, action: .attachment) : $0
            })
        #expect(try s.builder.build(withAudio, uploaded: [:]).entry.createdAt == date("2026-03-02T21:00:00Z"))
        // Nothing carried with a date: 21:00 of the day.
        let none = entry2.with(assets: entry2.assets.map { ResolvedAsset(asset: $0.asset, action: .omit) })
        #expect(try s.builder.build(none, uploaded: [:]).entry.createdAt == date("2026-03-03T00:00:00Z"))
    }

    @Test func createdAtFallsBackTo21h() async throws {  // entry 3 of the fixture plan, no media
        let s = try await Setup.make()
        defer { s.f.remove() }
        let built = try EntryBuilder(
            exportRoot: s.root, timeZone: TimeZone(identifier: "America/Sao_Paulo")!, ids: s.ids
        )
        .build(s.plan.entries[2], uploaded: [:])
        #expect(built.entry.createdAt == ISO8601DateFormatter().date(from: "2026-03-06T00:00:00Z"))
        #expect(built.entry.updatedAt == built.entry.createdAt)
    }

    @Test func movedEntryUsesNewDayFor21h() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let built = try s.builder.build(s.entry(e3).with(day: "2026-03-04"), uploaded: [:])
        #expect(built.entry.day == "2026-03-04")
        #expect(built.entry.createdAt == date("2026-03-05T00:00:00Z"))
        // The moved fixture entry 2 keeps its new day.
        #expect(try s.build(e2).entry.day == "2026-03-02")
    }

    @Test func uploadDateRule() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let assets = try s.entry(e2).assets.map(\.asset)
        let p4 = try #require(assets.first { $0.id == "P4" })
        let a1 = try #require(assets.first { $0.id == "A1" })
        let mu1 = try #require(assets.first { $0.id == "MU1" })
        // The sidecar date, whatever the day.
        #expect(s.builder.uploadDate(for: p4, day: "2026-03-02") == date("2026-03-02T22:10:00Z"))
        #expect(s.builder.uploadDate(for: p4, day: "2026-01-01") == date("2026-03-02T22:10:00Z"))
        // No sidecar, or a sidecar without a date: 12:00 of the day in the time zone.
        #expect(s.builder.uploadDate(for: a1, day: "2026-03-02") == date("2026-03-02T15:00:00Z"))
        #expect(s.builder.uploadDate(for: mu1, day: "2026-03-04") == date("2026-03-04T15:00:00Z"))
        let utc = EntryBuilder(exportRoot: s.root, timeZone: TimeZone(identifier: "UTC")!, ids: s.ids)
        #expect(utc.uploadDate(for: a1, day: "2026-03-02") == date("2026-03-02T12:00:00Z"))
    }

    @Test func unreadableEntryThrowsAFixedError() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        try FileManager.default.removeItem(at: s.root.appendingPathComponent(e3))
        #expect(throws: EntryBuildError.entryFileUnreadable) { try s.build(e3) }
        #expect(!String(describing: EntryBuildError.entryFileUnreadable).contains("Notes"))
        #expect(throws: EntryBuildError.badDay) {
            try s.builder.build(s.entry(e2).with(day: "2026-02-30"), uploaded: [:])
        }
    }

    // MARK: Media

    @Test func mediaInAssetOrder() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let entry = try s.build(e1).entry
        #expect(
            entry.media == [
                MediaRef(link: .immich(assetId: "im-p1"), type: .photo),
                MediaRef(link: .immich(assetId: "im-l1"), type: .livePhoto),
                MediaRef(link: .immich(assetId: "im-v1"), type: .video),
            ])
        #expect(entry.media.allSatisfy { $0.caption == nil })
    }

    @Test func mediaInAssetOrderAndDeduped() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        // V1 links the Immich asset of P1 too.
        let twice = try s.entry(e1).replacing("V1", action: .link(immichAssetId: "im-p1", type: .video))
        let built = try s.builder.build(twice, uploaded: [:])
        #expect(immichIds(built.entry) == ["im-p1", "im-l1"])
        #expect(built.entry.media.map(\.type) == [.photo, .livePhoto])
        #expect(built.items == [ReportItem(entryFile: e1, assetId: "V1", kind: "video", reason: .duplicateLink)])
    }

    @Test func uploadedAssetLinksUploadedId() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let key = AssetRef(entryFile: e2, assetId: "P4").key
        let built = try s.build(e2, uploaded: [key: "im-up4", "other": "im-x"])
        #expect(
            built.entry.media == [
                MediaRef(link: .immich(assetId: "im-p2b"), type: .photo),
                MediaRef(link: .immich(assetId: "im-up4"), type: .photo),
            ])
        #expect(built.reasons("P4") == [.uploaded])
        #expect(built.items.contains(ReportItem(entryFile: e2, assetId: "P4", kind: "photo", reason: .uploaded)))

        // An upload that Immich answered with an asset the entry already links is linked once.
        let dup = try s.build(e2, uploaded: [key: "im-p2b"])
        #expect(immichIds(dup.entry) == ["im-p2b"])
        #expect(dup.reasons("P4") == [.duplicateLink])
    }

    @Test func notUploadedIsReported() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let built = try s.build(e2)
        #expect(immichIds(built.entry) == ["im-p2b"])
        #expect(built.reasons("P4") == [.notInImmich])
        #expect(built.items.contains(ReportItem(entryFile: e2, assetId: "P4", kind: "photo", reason: .notInImmich)))
    }

    @Test func otherActionsAreItems() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        // Fixture: P3 is undecided in entry 2; X1 is an unknown kind in entry 3.
        #expect(try s.build(e2).reasons("P3") == [.undecided])
        #expect(
            try s.build(e3).items == [
                ReportItem(entryFile: e3, assetId: "G1", kind: "genericMap", reason: .mapWithoutPlaces),
                ReportItem(entryFile: e3, assetId: "X1", kind: "unknown", reason: .unknownKind),
            ])
        let changed = try s.entry(e1).replacing("P1", action: .omit).replacing("L1", action: .notImported(.missingFile))
        let built = try s.builder.build(changed, uploaded: [:])
        #expect(
            built.items == [
                ReportItem(entryFile: e1, assetId: "P1", kind: "photo", reason: .omitted),
                ReportItem(entryFile: e1, assetId: "L1", kind: "livePhoto", reason: .missingFile),
            ])
        #expect(immichIds(built.entry) == ["im-v1"])
        // A content action on a kind that is neither a map nor an extra.
        let odd = try s.builder.build(s.entry(e1).replacing("P1", action: .content), uploaded: [:])
        #expect(odd.reasons("P1") == [.unknownKind])
    }

    // MARK: Places

    @Test func placesFromVisits() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let fixturePlaces = [
            Place(name: "Park", address: "Lisbon", latitude: 38.7, longitude: -9.14, source: .migration),
            Place(name: "Lisbon", address: nil, latitude: 38.71, longitude: -9.15, source: .migration),
        ]
        #expect(try s.build(e1).entry.places == fixturePlaces)

        // A near duplicate of an earlier visit with the same name is dropped, in the same map or another one.
        // A visit at the same point with another name, or a little farther away, is kept.
        let more = map(
            "M2",
            [
                Visit(latitude: 38.700_005, longitude: -9.140_009, city: "Lisbon", placeName: "Park"),
                Visit(latitude: 38.7, longitude: -9.14, city: "Lisbon", placeName: "Cafe"),
                Visit(latitude: 38.71, longitude: -9.15, city: "Porto"),
                Visit(latitude: 38.700_02, longitude: -9.14, city: "Lisbon", placeName: "Park"),
                Visit(latitude: 1, longitude: 2),
                Visit(latitude: 3, longitude: 4, city: "  ", placeName: " "),
                Visit(latitude: 5, longitude: 6, city: "Town", placeName: ""),
            ])
        let built = try s.builder.build(s.entry(e1).appending(more), uploaded: [:])
        #expect(
            built.entry.places == fixturePlaces + [
                Place(name: "Cafe", address: "Lisbon", latitude: 38.7, longitude: -9.14, source: .migration),
                Place(name: "Porto", address: nil, latitude: 38.71, longitude: -9.15, source: .migration),
                Place(name: "Park", address: "Lisbon", latitude: 38.700_02, longitude: -9.14, source: .migration),
                Place(name: "Place", address: nil, latitude: 1, longitude: 2, source: .migration),
                Place(name: "Place", address: nil, latitude: 3, longitude: 4, source: .migration),
                Place(name: "Town", address: nil, latitude: 5, longitude: 6, source: .migration),
            ])
        #expect(built.items.isEmpty)
    }

    @Test func badCoordinatesReported() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let mixed = map(
            "M2",
            [
                Visit(latitude: 91, longitude: 0, city: "North"),
                Visit(latitude: 10, longitude: -180.5, city: "West"),
                Visit(latitude: .nan, longitude: 0, city: "Nowhere"),
                Visit(latitude: 0, longitude: .infinity, city: "Far"),
                Visit(latitude: -90, longitude: 180, city: "Edge"),
            ])
        let built = try s.builder.build(s.entry(e3).appending(mixed), uploaded: [:])
        #expect(built.entry.places == [Place(name: "Edge", latitude: -90, longitude: 180, source: .migration)])
        #expect(built.reasons("M2") == [.badCoordinates, .badCoordinates, .badCoordinates, .badCoordinates])

        // A map with only bad visits has no place either.
        let bad = map("M3", [Visit(latitude: -91, longitude: 0, city: "South")])
        let none = try s.builder.build(s.entry(e3).appending(bad), uploaded: [:])
        #expect(none.entry.places.isEmpty)
        #expect(none.reasons("M3") == [.badCoordinates, .mapWithoutPlaces])
    }

    @Test func mapWithoutPlacesReported() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        // G1: a generic map without a sidecar.
        let built = try s.build(e3)
        #expect(built.entry.places.isEmpty)
        #expect(built.reasons("G1") == [.mapWithoutPlaces])
        // A map whose sidecar has no visits.
        let empty = try s.builder.build(s.entry(e1).appending(map("M2", [])), uploaded: [:])
        #expect(empty.reasons("M2") == [.mapWithoutPlaces])
        #expect(empty.entry.places.count == 2)
        // A map whose visits are all near duplicates is not "without places": its places are already there.
        let again = map("M3", [Visit(latitude: 38.7, longitude: -9.14, city: "Lisbon", placeName: "Park")])
        let dup = try s.builder.build(s.entry(e1).appending(again), uploaded: [:])
        #expect(dup.reasons("M3").isEmpty)
        #expect(dup.entry.places.count == 2)
    }

    // MARK: Extras

    @Test func extraLines() async throws {
        func text(_ kind: AssetKind, _ details: AssetDetails) -> String? {
            ExtraText.extra(kind: kind, details: details)?.text
        }
        #expect(
            ExtraText.extra(
                kind: .workoutRoute, details: AssetDetails(type: "Outdoor Walk", distance: "2.1 km", duration: 2040))
                == Extra(kind: "workout", text: "Outdoor Walk · 2.1 km · 34 min"))
        #expect(text(.workoutIcon, AssetDetails(type: "Outdoor Cycle", duration: 3900)) == "Outdoor Cycle · 1 h 5 min")
        #expect(text(.workoutIcon, AssetDetails(duration: 7200)) == "Workout · 2 h")
        #expect(
            ExtraText.extra(
                kind: .workoutIcon, details: AssetDetails(totalGroupWorkoutDuration: 3600, numberOfWorkouts: 2))
                == Extra(kind: "workout", text: "2 workouts · 1 h"))
        #expect(
            ExtraText.extra(
                kind: .motionActivity,
                details: AssetDetails(activityType: "walking", localizedActivityName: "Walking", steps: "5,120"))
                == Extra(kind: "activity", text: "Walking · 5,120 steps"))
        #expect(
            ExtraText.extra(kind: .music, details: AssetDetails(song: "Song", artistName: "Artist", albumName: "Album"))
                == Extra(kind: "music", text: "Song · Artist · Album"))
        #expect(
            ExtraText.extra(kind: .contact, details: AssetDetails(name: "Ana")) == Extra(kind: "contact", text: "Ana"))
        #expect(
            ExtraText.extra(kind: .stateOfMind, details: AssetDetails(labels: "Calm", associations: "Work"))
                == Extra(kind: "mood", text: "Calm · Work"))

        // The fixture's extras, in asset order, through the builder.
        let s = try await Setup.make()
        defer { s.f.remove() }
        #expect(try s.build(e1).entry.extras == [Extra(kind: "workout", text: "Outdoor Walk · 2.1 km · 34 min")])
        #expect(
            try s.build(e2).entry.extras == [
                Extra(kind: "music", text: "Song · Artist · Album"), Extra(kind: "contact", text: "Ana"),
                Extra(kind: "mood", text: "Calm · Work"),
            ])
        #expect(try s.build(e3).entry.extras == [Extra(kind: "activity", text: "Walking · 5,120 steps")])
    }

    @Test func extraTextParts() {
        func text(_ kind: AssetKind, _ details: AssetDetails) -> String? {
            ExtraText.extra(kind: kind, details: details)?.text
        }
        // Durations: whole minutes, rounded; at least 1 for any positive time; nothing for zero, less or NaN.
        #expect(text(.workoutIcon, AssetDetails(type: "Yoga", duration: 20)) == "Yoga · 1 min")
        #expect(text(.workoutIcon, AssetDetails(type: "Yoga", duration: 89)) == "Yoga · 1 min")
        #expect(text(.workoutIcon, AssetDetails(type: "Yoga", duration: 90)) == "Yoga · 2 min")
        #expect(text(.workoutIcon, AssetDetails(type: "Yoga", duration: 3540)) == "Yoga · 59 min")
        #expect(text(.workoutIcon, AssetDetails(type: "Yoga", duration: 3570)) == "Yoga · 1 h")
        #expect(text(.workoutIcon, AssetDetails(type: "Yoga", duration: 3629)) == "Yoga · 1 h")
        #expect(text(.workoutIcon, AssetDetails(type: "Yoga", duration: 3630)) == "Yoga · 1 h 1 min")
        #expect(text(.workoutIcon, AssetDetails(type: "Yoga", duration: 0)) == "Yoga")
        #expect(text(.workoutIcon, AssetDetails(type: "Yoga", duration: -5)) == "Yoga")
        #expect(text(.workoutIcon, AssetDetails(type: "Yoga", duration: .nan)) == "Yoga")
        #expect(text(.workoutIcon, AssetDetails(type: "Yoga", duration: 1e300)) == "Yoga")
        // Empty parts are skipped (the real export has empty distances); parts are trimmed and one line.
        #expect(text(.workoutRoute, AssetDetails(type: " Run ", distance: "", duration: 600)) == "Run · 10 min")
        #expect(
            text(.music, AssetDetails(song: "Two\nlines", artistName: "  ", albumName: "Album")) == "Two lines · Album")
        // A group workout: the count and the total duration (the single duration when there is no total).
        #expect(
            text(.workoutRoute, AssetDetails(totalGroupWorkoutDuration: 5400, numberOfWorkouts: 3))
                == "3 workouts · 1 h 30 min")
        #expect(text(.workoutRoute, AssetDetails(duration: 600, numberOfWorkouts: 1)) == "1 workout · 10 min")
        #expect(text(.workoutRoute, AssetDetails(numberOfWorkouts: 1200)) == "1,200 workouts")
        #expect(text(.workoutRoute, AssetDetails(type: "Swim", numberOfWorkouts: 0)) == "Swim")
        // The activity type when there is no localized name.
        #expect(text(.motionActivity, AssetDetails(activityType: "running", localizedActivityName: " ")) == "running")
        #expect(text(.motionActivity, AssetDetails(steps: "12")) == "12 steps")
    }

    @Test func noDetailsReported() async throws {
        // Nothing readable: no extra (a default label alone is not a detail).
        #expect(ExtraText.extra(kind: .workoutRoute, details: AssetDetails()) == nil)
        #expect(ExtraText.extra(kind: .workoutRoute, details: AssetDetails(type: " ", distance: "")) == nil)
        #expect(ExtraText.extra(kind: .motionActivity, details: AssetDetails()) == nil)
        #expect(ExtraText.extra(kind: .music, details: AssetDetails(song: "")) == nil)
        #expect(ExtraText.extra(kind: .contact, details: AssetDetails(song: "Song")) == nil)
        #expect(ExtraText.extra(kind: .stateOfMind, details: AssetDetails()) == nil)
        // Kinds that are not extras.
        #expect(ExtraText.extra(kind: .photo, details: AssetDetails(name: "Ana")) == nil)
        #expect(ExtraText.extra(kind: .multiPinMap, details: AssetDetails(name: "Ana")) == nil)

        let s = try await Setup.make()
        defer { s.f.remove() }
        // C1 without its sidecar, and a sidecar that is not a JSON object.
        try FileManager.default.removeItem(at: s.root.appendingPathComponent("Resources/C1.json"))
        try Data("[1, 2]".utf8).write(to: s.root.appendingPathComponent("Resources/S1.json"))
        let built = try s.build(e2)
        #expect(built.entry.extras == [Extra(kind: "music", text: "Song · Artist · Album")])
        #expect(built.reasons("C1") == [.noDetails])
        #expect(built.reasons("S1") == [.noDetails])
        #expect(built.items.contains(ReportItem(entryFile: e2, assetId: "C1", kind: "contact", reason: .noDetails)))
    }

    // MARK: Attachments

    @Test func audioAttachmentRef() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let built = try s.build(e2)
        let ref = AttachmentRef(
            id: s.ids.attachmentID(entryFile: e2, assetId: "A1"), kind: "audio", fileName: "AUDIO-0001.m4a",
            byteCount: 4096)
        #expect(built.entry.attachments == [ref])
        #expect(built.attachments.count == 1)
        #expect(built.attachments.first?.ref == ref)
        #expect(
            built.attachments.first?.file.standardizedFileURL.path
                == s.root.appendingPathComponent("Resources/AUDIO-0001.m4a").standardizedFileURL.path)
        #expect(built.reasons("A1").isEmpty)
    }

    @Test func attachmentTooLargeReported() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let file = s.root.appendingPathComponent("Resources/AUDIO-0001.m4a")
        func resize(_ size: Int) throws {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(size))
        }
        // A sparse file of 50 MiB: sealed, it is 35 bytes over the limit.
        try resize(50 << 20)
        let large = try s.build(e2)
        #expect(large.entry.attachments.isEmpty)
        #expect(large.attachments.isEmpty)
        #expect(large.reasons("A1") == [.attachmentTooLarge])

        // The largest file that fits once sealed.
        try resize(OpenJournalLimits.maxAttachmentBytes - 35)
        let fits = try s.build(e2)
        #expect(fits.entry.attachments.map(\.byteCount) == [OpenJournalLimits.maxAttachmentBytes - 35])
        #expect(fits.reasons("A1").isEmpty)
    }

    @Test func attachmentFileGoneIsMissingFile() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        try FileManager.default.removeItem(at: s.root.appendingPathComponent("Resources/AUDIO-0001.m4a"))
        let built = try s.build(e2)
        #expect(built.entry.attachments.isEmpty)
        #expect(built.reasons("A1") == [.missingFile])
    }

    // MARK: Change hash

    @Test func hashIgnoresIdsAndUpdatedAt() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let other = EntryBuilder(
            exportRoot: s.root, timeZone: saoPaulo, ids: ImportIDs(key: try journalKey(Data(repeating: 9, count: 32))))
        let a = try s.build(e2).entry
        var b = try other.build(s.entry(e2), uploaded: [:]).entry
        #expect(a.id != b.id)
        #expect(a.attachments.map(\.id) != b.attachments.map(\.id))
        b.updatedAt = b.createdAt.addingTimeInterval(3600)
        #expect(try ImportHash.of(a) == ImportHash.of(b))

        // The definition: SHA-256 (lowercase hex) of the canonical JSON with zero ids and updatedAt = createdAt.
        var normal = a
        normal.id = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        normal.attachments = a.attachments.map {
            AttachmentRef(id: normal.id, kind: $0.kind, fileName: $0.fileName, byteCount: $0.byteCount)
        }
        let digest = SHA256.hash(data: try JournalJSON.encode(EntryPayload.entry(normal)))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        #expect(try ImportHash.of(b) == hex)
        #expect(hex.count == 64)
    }

    @Test func hashChangesWithContent() async throws {
        let s = try await Setup.make()
        defer { s.f.remove() }
        let base = try s.build(e2).entry
        let hash = try ImportHash.of(base)
        var changes: [Entry] = []
        var e = base
        e.body += "!"
        changes.append(e)
        e = base
        e.title = "Quarta"
        changes.append(e)
        e = base
        e.day = "2026-03-03"
        changes.append(e)
        e = base
        e.createdAt = e.createdAt.addingTimeInterval(1)
        changes.append(e)
        e = base
        e.media.append(MediaRef(link: .immich(assetId: "im-up4"), type: .photo))
        changes.append(e)
        e = base
        e.media[0].type = .livePhoto
        changes.append(e)
        e = base
        e.places.append(Place(name: "Home", latitude: 1, longitude: 2, source: .migration))
        changes.append(e)
        e = base
        e.extras.removeLast()
        changes.append(e)
        e = base
        e.attachments[0].byteCount += 1
        changes.append(e)
        e = base
        e.source = "apple-journal:\(e3)"
        changes.append(e)
        e = base
        e.timeZone = "UTC"
        changes.append(e)
        for changed in changes { #expect(try ImportHash.of(changed) != hash) }
        // A different upload changes the built entry, so the hash.
        let key = AssetRef(entryFile: e2, assetId: "P4").key
        #expect(try ImportHash.of(s.build(e2, uploaded: [key: "im-up4"]).entry) != hash)
        #expect(try ImportHash.of(s.build(e2).entry) == hash)
    }
}
