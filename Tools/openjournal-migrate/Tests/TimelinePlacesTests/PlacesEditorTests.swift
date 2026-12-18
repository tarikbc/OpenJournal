import Foundation
import OpenJournalCore
import Testing

@testable import TimelinePlaces

private let spot = GeoPosition(latitude: -23.5617, longitude: -46.6917)

/// A kept visit from 12:00 to 13:00 on `day` in São Paulo (UTC-3).
private func noonVisit(_ day: String, at position: GeoPosition = spot) -> TimelineVisit {
    visit("\(day)T15:00:00Z", minutes: 60, at: position)
}

/// The edits of a commit run over what `repository` shows: the plan from its entries and `visits`,
/// named by a geocoder that answers "Café" everywhere.
@MainActor
private func plannedEdits(_ repository: JournalRepository, visits: [TimelineVisit]) async throws
    -> [EntryEdit]
{
    let plan = PlacePlanner.plan(
        entries: repository.entries, unreadable: repository.unreadableCount, visits: visits)
    let geocoder = FakeGeocoder(defaultName: PlaceName(name: "Café", address: "Rua Augusta"))
    return try await PlaceNamer(geocoder: geocoder, clock: FakeClock().clock).name(plan).edits
}

/// `entry` with its `updatedAt` a minute later, as the app's next save.
private func later(_ entry: Entry) -> Entry {
    var next = entry
    next.updatedAt = entry.updatedAt.addingTimeInterval(60)
    return next
}

private func counts(
    changed: Int = 0, changedDuringRun: Int = 0, conflict: Int = 0, refused: Int = 0, notSent: Int = 0
) -> EditCounts {
    EditCounts(
        changed: changed, changedDuringRun: changedDuringRun, conflict: conflict, refused: refused,
        notSent: notSent)
}

@MainActor @Test func onlyPlacesChange() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let a = entry(day: "2026-03-01", places: [Place(name: "Padaria", latitude: -23.5617, longitude: -46.6917, source: .search)])
    let b = entry(day: "2026-03-02", body: "Walked.")
    try await rig.seed([a, b])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edit = EntryEdit(entryId: b.id, day: b.day, timeZone: b.timeZone,
        places: [Place(name: "Home", latitude: -23.6, longitude: -46.7, source: .migration)])
    let outcome = try await PlacesEditor.apply([edit], repository: repository)
    #expect(outcome.counts == EditCounts(changed: 1, changedDuringRun: 0, conflict: 0, refused: 0, notSent: 0))
    #expect(outcome.pushError == nil)
    #expect(!outcome.restored)
    let stored = try #require(try await rig.serverEntry(b.id))
    #expect(stored.revision == 2)
    guard case .entry(var after)? = stored.payload else { Issue.record("B does not open"); return }
    #expect(after.places == edit.places)
    after.places = []; after.updatedAt = b.updatedAt
    #expect(after == b)
    #expect(try await rig.serverEntry(a.id)?.revision == 1)
}

@MainActor @Test func everyOtherFieldStays() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    var full = entry(day: "2026-03-02", zone: "Europe/Lisbon", body: "A long day.")
    full.title = "Lisbon"
    full.media = [MediaRef(link: .immich(assetId: "asset-1"), type: .photo, caption: "Tram")]
    full.attachments = [AttachmentRef(id: UUID(), kind: "audio", fileName: "note.m4a", byteCount: 1200)]
    full.extras = [Extra(kind: "weather", text: "Sunny")]
    full.source = "apple-journal"
    full.createdAt = full.createdAt.addingTimeInterval(-86_400)
    try await rig.seed([full])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edit = EntryEdit(entryId: full.id, day: full.day, timeZone: full.timeZone,
        places: [Place(name: "Visited place", latitude: 38.71, longitude: -9.14, source: .migration)])

    #expect(try await PlacesEditor.apply([edit], repository: repository).counts == counts(changed: 1))
    let stored = try #require(try await rig.serverEntry(full.id))
    #expect(stored.revision == 2)
    guard case .entry(var after)? = stored.payload else { Issue.record("The entry does not open"); return }
    #expect(after.places == edit.places)
    #expect(after.updatedAt >= full.updatedAt)
    after.places = []; after.updatedAt = full.updatedAt
    #expect(after == full)
}

@MainActor @Test func rerunChangesNothing() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    let c = entry(day: "2026-03-03")
    try await rig.seed([b, c])
    let visits = [noonVisit("2026-03-02"), noonVisit("2026-03-03", at: spot.moved(northMeters: 5000))]
    let first = try rig.repository()
    #expect(await first.sync() == nil)
    let edits = try await plannedEdits(first, visits: visits)
    #expect(edits.count == 2)
    #expect(try await PlacesEditor.apply(edits, repository: first).counts == counts(changed: 2))
    let puts = await rig.server.putCount

    let rerun = try rig.repository()
    #expect(await rerun.sync() == nil)
    let again = try await plannedEdits(rerun, visits: visits)
    #expect(again.isEmpty)
    let outcome = try await PlacesEditor.apply(again, repository: rerun)
    #expect(outcome.counts == counts())
    #expect(outcome.pushError == nil)
    // The first run's edits again: both entries have places now, so neither is written.
    let stale = try await PlacesEditor.apply(edits, repository: rerun)
    #expect(stale.counts == counts(changedDuringRun: 2))
    #expect(await rig.server.putCount == puts)
    #expect(try await rig.serverEntry(b.id)?.revision == 2)
    #expect(try await rig.serverEntry(c.id)?.revision == 2)
}

@MainActor @Test func appAddedPlacesDuringRunIsLeftAlone() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    try await rig.seed([b])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edits = try await plannedEdits(repository, visits: [noonVisit("2026-03-02")])
    #expect(edits.count == 1)

    var app = later(b)
    app.places = [Place(name: "Bakery", latitude: -23.55, longitude: -46.63, source: .current)]
    try await rig.appStore(.entry(app), id: b.id, revision: 2)
    let outcome = try await PlacesEditor.apply(edits, repository: repository)

    #expect(outcome.counts == counts(changedDuringRun: 1))
    #expect(outcome.pushError == nil)
    let stored = try #require(try await rig.serverEntry(b.id))
    #expect(stored.revision == 2)
    #expect(stored.payload == .entry(app))
    #expect(await rig.server.putCount == 0)
}

@MainActor @Test func appEditedTextDuringRunKeepsTheText() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let c = entry(day: "2026-03-03", body: "Old text.")
    try await rig.seed([c])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edits = try await plannedEdits(repository, visits: [noonVisit("2026-03-03")])
    #expect(edits.count == 1)

    var app = later(c)
    app.body = "New text from the phone."
    try await rig.appStore(.entry(app), id: c.id, revision: 2)
    let outcome = try await PlacesEditor.apply(edits, repository: repository)

    #expect(outcome.counts == counts(changed: 1))
    let stored = try #require(try await rig.serverEntry(c.id))
    #expect(stored.revision == 3)
    guard case .entry(var after)? = stored.payload else { Issue.record("C does not open"); return }
    #expect(after.body == app.body)
    #expect(after.places == edits[0].places)
    after.places = []; after.updatedAt = app.updatedAt
    #expect(after == app)
}

@MainActor @Test func deletedDuringRunIsLeftAlone() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    try await rig.seed([b])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edits = try await plannedEdits(repository, visits: [noonVisit("2026-03-02")])
    #expect(edits.count == 1)

    let deleted = EntryPayload.deleted(id: b.id, deletedAt: later(b).updatedAt)
    try await rig.appStore(deleted, id: b.id, revision: 2)
    let outcome = try await PlacesEditor.apply(edits, repository: repository)

    #expect(outcome.counts == counts(changedDuringRun: 1))
    let stored = try #require(try await rig.serverEntry(b.id))
    #expect(stored.revision == 2)
    #expect(stored.payload == deleted)
    #expect(await rig.server.putCount == 0)
}

@MainActor @Test func dayChangedDuringRunIsLeftAlone() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    let c = entry(day: "2026-03-03")
    try await rig.seed([b, c])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let visits = [noonVisit("2026-03-02"), noonVisit("2026-03-03")]
    let edits = try await plannedEdits(repository, visits: visits)
    #expect(edits.count == 2)

    var movedDay = later(b)
    movedDay.day = "2026-03-04"
    var movedZone = later(c)
    movedZone.timeZone = "Europe/Lisbon"
    try await rig.appStore(.entry(movedDay), id: b.id, revision: 2)
    try await rig.appStore(.entry(movedZone), id: c.id, revision: 2)
    let outcome = try await PlacesEditor.apply(edits, repository: repository)

    #expect(outcome.counts == counts(changedDuringRun: 2))
    #expect(try await rig.serverEntry(b.id)?.payload == .entry(movedDay))
    #expect(try await rig.serverEntry(c.id)?.payload == .entry(movedZone))
    #expect(await rig.server.putCount == 0)
}

@MainActor @Test func appEditDuringPushMakesConflictCopy() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02", body: "Walked.")
    try await rig.seed([b])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edits = try await plannedEdits(repository, visits: [noonVisit("2026-03-02")])
    #expect(edits.count == 1)

    var edited = later(b)
    edited.body = "Walked to the park."
    let app = edited
    let server = rig.server
    let key = rig.key
    await server.setPutHook { id in
        guard id == b.id, await server.current(id)?.revision == 1 else { return }
        try? await server.appStore(.entry(app), id: id, revision: 2, key: key)
    }
    let outcome = try await PlacesEditor.apply(edits, repository: repository)

    #expect(outcome.counts == counts(conflict: 1))
    #expect(outcome.pushError == nil)
    let stored = try #require(try await rig.serverEntry(b.id))
    #expect(stored.revision == 2)
    #expect(stored.payload == .entry(app))
    let copies = try await rig.serverEntries().filter { $0.conflictOf == b.id }
    #expect(copies.count == 1)
    let copy = try #require(copies.first)
    #expect(copy.places == edits[0].places)
    #expect(copy.body == b.body)
    #expect(copy.id != b.id)
}

@MainActor @Test func conflictCopyNotSentIsNotSent() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02", body: "Walked.")
    try await rig.seed([b])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edits = try await plannedEdits(repository, visits: [noonVisit("2026-03-02")])
    #expect(edits.count == 1)

    var edited = later(b)
    edited.body = "Walked to the park."
    let app = edited
    let server = rig.server
    let key = rig.key
    await server.setPutHook { id in
        guard id == b.id, await server.current(id)?.revision == 1 else { return }
        try? await server.appStore(.entry(app), id: id, revision: 2, key: key)
    }
    // Put 1 (B) meets the app's edit; put 2 (the conflict copy) does not reach the server.
    await server.failPutsAfter(1)
    let outcome = try await PlacesEditor.apply(edits, repository: repository)

    #expect(outcome.counts == counts(notSent: 1))
    #expect(outcome.pushError is URLError)
    #expect(await server.putCount == 2)
    #expect(try await rig.serverEntry(b.id)?.payload == .entry(app))
    #expect(try await rig.serverEntries().filter { $0.conflictOf == b.id }.isEmpty)
    // The copy waits in the local store only.
    let copy = try #require(repository.entries.first { $0.conflictOf == b.id })
    #expect(repository.unsyncedIDs.contains(copy.id))
}

@MainActor @Test func newerUnreadableRevisionBeforeTheEditIsLeftAlone() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    try await rig.seed([b])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edits = try await plannedEdits(repository, visits: [noonVisit("2026-03-02")])
    #expect(edits.count == 1)

    // Between the plan and the edit, the app stores B at revision 2 with a key this run does not
    // have: the pull keeps the older B, which `replace` then refuses.
    try await rig.server.appStore(.entry(later(b)), id: b.id, revision: 2, key: JournalKey.generate())
    let outcome = try await PlacesEditor.apply(edits, repository: repository)

    #expect(outcome.counts == counts(changedDuringRun: 1))
    #expect(outcome.pushError == nil)
    #expect(await repository.hasUnreadableRevision(b.id))
    #expect(await rig.server.putCount == 0)
    #expect(try await rig.serverEntry(b.id)?.revision == 2)
}

@MainActor @Test func emptyOrRepeatedEditIsSkipped() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    let c = entry(day: "2026-03-03")
    let d = entry(day: "2026-03-04")
    try await rig.seed([b, c, d])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let home = [Place(name: "Home", latitude: -23.6, longitude: -46.7, source: .migration)]
    let work = [Place(name: "Work", latitude: -23.5, longitude: -46.6, source: .migration)]
    let edits = [
        EntryEdit(entryId: b.id, day: b.day, timeZone: b.timeZone, places: home),
        EntryEdit(entryId: b.id, day: b.day, timeZone: b.timeZone, places: work),
        EntryEdit(entryId: c.id, day: "2026-03-09", timeZone: c.timeZone, places: home),
        EntryEdit(entryId: c.id, day: c.day, timeZone: c.timeZone, places: home),
        EntryEdit(entryId: d.id, day: d.day, timeZone: d.timeZone, places: []),
    ]
    let outcome = try await PlacesEditor.apply(edits, repository: repository)

    #expect(outcome.counts == counts(changed: 1, changedDuringRun: 4))
    #expect(outcome.counts.changed + outcome.counts.left == edits.count)
    #expect(await rig.server.putCount == 1)
    guard case .entry(let after)? = try await rig.serverEntry(b.id)?.payload else {
        Issue.record("B does not open"); return
    }
    #expect(after.places == home)
    #expect(try await rig.serverEntry(c.id)?.revision == 1)
    #expect(try await rig.serverEntry(d.id)?.revision == 1)
}

@MainActor @Test func networkDropDuringPushIsNotSent() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    let c = entry(day: "2026-03-03")
    try await rig.seed([b, c])
    let visits = [noonVisit("2026-03-02"), noonVisit("2026-03-03")]
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edits = try await plannedEdits(repository, visits: visits)
    #expect(edits.count == 2)

    await rig.server.failPutsAfter(1)
    let outcome = try await PlacesEditor.apply(edits, repository: repository)
    #expect(outcome.counts == counts(changed: 1, notSent: 1))
    #expect(outcome.pushError is URLError)
    #expect(await rig.server.putCount == 2)

    await rig.server.stopFailingPuts()
    let rerun = try rig.repository()
    #expect(await rerun.sync() == nil)
    let again = try await plannedEdits(rerun, visits: visits)
    #expect(again.count == 1)
    let second = try await PlacesEditor.apply(again, repository: rerun)
    #expect(second.counts == counts(changed: 1))
    #expect(second.pushError == nil)
    let onServer = try await rig.serverEntries()
    #expect(onServer.count == 2)
    #expect(onServer.allSatisfy { !$0.places.isEmpty })
}

@MainActor @Test func refusedByServerIsCounted() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let places = [Place(name: "Visited place", latitude: -23.6, longitude: -46.7, source: .migration)]
    func sealedSize(_ entry: Entry) throws -> Int {
        try EntryCipher.seal(.entry(entry), id: entry.id, revision: 2, key: rig.key).count
    }
    // The body length that puts the entry with the places one byte over the limit.
    var probe = entry(day: "2026-03-02", body: "")
    probe.places = places
    let length = OpenJournalLimits.maxEntryBlobBytes - (try sealedSize(probe)) + 1
    let big = entry(day: "2026-03-02", body: String(repeating: "a", count: length))
    var bigWithPlaces = big
    bigWithPlaces.places = places
    try #require(try sealedSize(big) <= OpenJournalLimits.maxEntryBlobBytes)
    try #require(try sealedSize(bigWithPlaces) > OpenJournalLimits.maxEntryBlobBytes)

    try await rig.seed([big])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edit = EntryEdit(entryId: big.id, day: big.day, timeZone: big.timeZone, places: places)
    let outcome = try await PlacesEditor.apply([edit], repository: repository)

    #expect(outcome.counts == counts(refused: 1))
    #expect(outcome.pushError == nil)
    #expect(await rig.server.putCount == 1)
    #expect(try await rig.serverEntry(big.id)?.revision == 1)
}

@MainActor @Test func pushErrorIsNeverReadAsRefused() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    try await rig.seed([b])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    // A local edit the server refuses as too large, so the pull of `apply` reports B as rejected.
    var big = b
    big.body = String(repeating: "a", count: OpenJournalLimits.maxEntryBlobBytes)
    _ = try await repository.save(big, original: b)
    let edit = EntryEdit(entryId: b.id, day: b.day, timeZone: b.timeZone,
        places: [Place(name: "Visited place", latitude: -23.6, longitude: -46.7, source: .migration)])

    await rig.server.failPutsAfter(1)
    let outcome = try await PlacesEditor.apply([edit], repository: repository)

    #expect(repository.lastSync?.rejected == [b.id])
    #expect(outcome.pushError is URLError)
    #expect(outcome.counts == counts(notSent: 1))
    #expect(try await rig.serverEntry(b.id)?.revision == 1)
}

@MainActor @Test func pullErrorBeforeEditsThrows() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    try await rig.seed([b])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edits = try await plannedEdits(repository, visits: [noonVisit("2026-03-02")])
    #expect(edits.count == 1)

    await rig.server.setUnauthorized(true)
    await #expect(throws: OpenJournalAPIError.unauthorized) {
        _ = try await PlacesEditor.apply(edits, repository: repository)
    }
    #expect(await rig.server.putCount == 0)
    #expect(repository.unsyncedIDs.isEmpty)
    #expect(repository.entries.map(\.places) == [[]])
}

@MainActor @Test func readOnlyAPIRefusesWrites() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    let c = entry(day: "2026-03-03")
    try await rig.seed([b, c])
    let api = ReadOnlyJournalAPI(rig.server)
    await #expect(throws: PlacesWriteError.writeInDryRun) {
        _ = try await api.putEntry(id: b.id, revision: 2, blob: Data([1, 2, 3]))
    }
    #expect(await rig.server.putCount == 0)

    // Two pages: the read-only API forwards the paged pull.
    await rig.server.setPageSize(1)
    let repository = try rig.repository(readOnly: true)
    #expect(await repository.sync() == nil)
    #expect(Set(repository.entries.map(\.id)) == [b.id, c.id])

    // Edits over a read-only repository are never sent.
    let edits = try await plannedEdits(repository, visits: [noonVisit("2026-03-02"), noonVisit("2026-03-03")])
    #expect(edits.count == 2)
    let outcome = try await PlacesEditor.apply(edits, repository: repository)
    #expect(outcome.counts == counts(notSent: 2))
    #expect(outcome.pushError as? PlacesWriteError == .writeInDryRun)
    #expect(await rig.server.putCount == 0)
    #expect(try await rig.serverEntry(b.id)?.revision == 1)
}

@MainActor @Test func restoredServerStopsBeforeEdits() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    try await rig.seed([b])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edits = try await plannedEdits(repository, visits: [noonVisit("2026-03-02")])
    #expect(edits.count == 1)

    // Restored from a backup that holds every row: only the feed id changes.
    await rig.server.restore(toSeq: await rig.server.lastSeq)
    await #expect(throws: PlacesWriteError.serverRestored) {
        _ = try await PlacesEditor.apply(edits, repository: repository)
    }
    #expect(await rig.server.putCount == 0)
    #expect(repository.unsyncedIDs.isEmpty)
    #expect(repository.entries.map(\.places) == [[]])
    #expect(try await rig.serverEntry(b.id)?.revision == 1)
}

@MainActor @Test func restoreDuringPushIsReported() async throws {
    let rig = try JournalRig(); defer { rig.remove() }
    let b = entry(day: "2026-03-02")
    try await rig.seed([b])
    let repository = try rig.repository()
    #expect(await repository.sync() == nil)
    let edits = try await plannedEdits(repository, visits: [noonVisit("2026-03-02")])
    #expect(edits.count == 1)

    // Pulls: 1 above, 2 the pull of `apply`, 3 the pull of its push. The restore lands before 3.
    let server = rig.server
    await server.setPageHook { pull, page in
        guard pull == 3, page == 1 else { return }
        await server.restore(toSeq: await server.lastSeq)
    }
    let outcome = try await PlacesEditor.apply(edits, repository: repository)

    #expect(outcome.restored)
    #expect(outcome.counts == counts(changed: 1))
    #expect(outcome.pushError == nil)
    #expect(try await rig.serverEntry(b.id)?.revision == 2)
}

@Test func lineIsExact() {
    let counts = EditCounts(changed: 3, changedDuringRun: 1, conflict: 2, refused: 4, notSent: 5)
    #expect(
        counts.line
            == "Changed: 3. Left alone: 1 changed in the app during the run, 2 conflict copies, 4 refused by the server, 5 not sent."
    )
    #expect(counts.left == 12)
    #expect(EditCounts(changed: 7, changedDuringRun: 0, conflict: 0, refused: 0, notSent: 0).left == 0)
}
