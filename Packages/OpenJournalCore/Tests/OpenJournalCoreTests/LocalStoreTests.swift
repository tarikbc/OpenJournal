import Foundation
import Testing

@testable import OpenJournalCore

private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try await body(dir)
}

private func blobFiles(_ dir: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("entries").path)
        .filter { $0.hasSuffix(".blob") }
}

@Test func putThenRead() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        let blob = Data([1, 2, 3, 4])
        try await store.put(id: id, revision: 3, baseRevision: 2, blob: blob, dirty: true)
        #expect(try await store.blob(id) == blob)
        #expect(await store.record(id) == LocalRecord(revision: 3, baseRevision: 2, dirty: true))
        #expect(await store.ids() == [id])
        #expect(await store.record(UUID()) == nil)
        #expect(try await store.blob(UUID()) == nil)
        #expect(try blobFiles(dir).count == 1)
    }
}

@Test func stateSurvivesReopen() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let a = UUID()
        let b = UUID()
        try await store.put(id: a, revision: 1, baseRevision: 0, blob: Data([1]), dirty: true)
        try await store.put(id: b, revision: 2, baseRevision: 2, blob: Data([2]), dirty: false)
        try await store.setSync(cursor: 17, feedId: "feed-1")

        let reopened = try LocalStore(directory: dir)
        #expect(await reopened.record(a) == LocalRecord(revision: 1, baseRevision: 0, dirty: true))
        #expect(await reopened.record(b) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
        #expect(Set(await reopened.ids()) == [a, b])
        #expect(await reopened.dirtyIDs() == [a])
        #expect(await reopened.cursor == 17)
        #expect(await reopened.feedId == "feed-1")
        #expect(try await reopened.blob(b) == Data([2]))
    }
}

@Test func newStoreIsEmpty() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        #expect(await store.cursor == 0)
        #expect(await store.feedId == nil)
        #expect(await store.ids().isEmpty)
    }
}

@Test func markCleanClearsDirty() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        try await store.put(id: id, revision: 2, baseRevision: 1, blob: Data([9]), dirty: true)
        try await store.markClean(id: id, revision: 2, pushedBlob: Data([9]))
        #expect(await store.record(id) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
        #expect(await store.dirtyIDs().isEmpty)
        let reopened = try LocalStore(directory: dir)
        #expect(await reopened.record(id) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
    }
}

@Test func markCleanKeepsNewerEdit() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        let a = Data([1])
        let b = Data([2])
        try await store.put(id: id, revision: 2, baseRevision: 1, blob: a, dirty: true)
        try await store.put(id: id, revision: 3, baseRevision: 1, blob: b, dirty: true)
        try await store.markClean(id: id, revision: 2, pushedBlob: a)
        #expect(await store.record(id) == LocalRecord(revision: 3, baseRevision: 1, dirty: true))
        #expect(try await store.blob(id) == b)
        // Same revision but different bytes also stays dirty.
        try await store.markClean(id: id, revision: 3, pushedBlob: a)
        #expect(await store.record(id)?.dirty == true)
    }
}

@Test func overwriteIsCrashSafe() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        try await store.put(id: id, revision: 1, baseRevision: 0, blob: Data([1]), dirty: true)
        try await store.put(id: id, revision: 2, baseRevision: 0, blob: Data([2]), dirty: true)
        #expect(try blobFiles(dir).count == 1)
        #expect(try await store.blob(id) == Data([2]))

        let stray = dir.appendingPathComponent("entries/stray-0000000000000000.blob")
        try Data([0]).write(to: stray)
        let reopened = try LocalStore(directory: dir)
        #expect(try blobFiles(dir).count == 1)
        #expect(try await reopened.blob(id) == Data([2]))
    }
}

@Test func markDirtyKeepsBlob() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        try await store.put(id: id, revision: 4, baseRevision: 4, blob: Data([5]), dirty: false)
        try await store.markDirty(id: id, baseRevision: 3)
        #expect(await store.record(id) == LocalRecord(revision: 4, baseRevision: 3, dirty: true))
        #expect(try await store.blob(id) == Data([5]))
        #expect(await store.dirtyIDs() == [id])
    }
}

@Test func unknownIdThrows() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        await #expect(throws: LocalStoreError.unknownEntry(id)) {
            try await store.markClean(id: id, revision: 1, pushedBlob: Data())
        }
        await #expect(throws: LocalStoreError.unknownEntry(id)) {
            try await store.markDirty(id: id, baseRevision: 0)
        }
        await #expect(throws: LocalStoreError.unknownEntry(id)) {
            try await store.markUnreadable(id: id, serverRevision: 2)
        }
    }
}

@Test func unreadableKeepsBlob() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        try await store.put(id: id, revision: 2, baseRevision: 2, blob: Data([7, 7]), dirty: false)
        try await store.markUnreadable(id: id, serverRevision: 5)
        #expect(try await store.blob(id) == Data([7, 7]))
        #expect(await store.record(id) == LocalRecord(revision: 2, baseRevision: 2, dirty: false, unreadableRevision: 5))
        let reopened = try LocalStore(directory: dir)
        #expect(await reopened.record(id)?.unreadableRevision == 5)
    }
}

@Test func putKeepsNewerUnreadableRevision() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        try await store.put(id: id, revision: 2, baseRevision: 2, blob: Data([1]), dirty: false)
        try await store.markUnreadable(id: id, serverRevision: 5)
        // A local edit on base 2 does not build on the server's revision 5: the mark stays.
        try await store.put(id: id, revision: 3, baseRevision: 2, blob: Data([2]), dirty: true)
        try await store.put(id: id, revision: 4, baseRevision: 2, blob: Data([3]), dirty: true)
        #expect(await store.record(id) == LocalRecord(revision: 4, baseRevision: 2, dirty: true, unreadableRevision: 5))
        let reopened = try LocalStore(directory: dir)
        #expect(await reopened.record(id)?.unreadableRevision == 5)
        // A version at or past the marked revision clears it.
        try await reopened.put(id: id, revision: 5, baseRevision: 5, blob: Data([4]), dirty: false)
        #expect(await reopened.record(id) == LocalRecord(revision: 5, baseRevision: 5, dirty: false))
        try await reopened.markUnreadable(id: id, serverRevision: 7)
        try await reopened.put(id: id, revision: 8, baseRevision: 7, blob: Data([5]), dirty: true)
        #expect(await reopened.record(id)?.unreadableRevision == nil)
    }
}

@Test func putRemembersContentHashes() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        #expect(await store.knownContent(id).isEmpty)
        try await store.put(id: id, revision: 1, baseRevision: 1, blob: Data([1]), dirty: false, contentHash: "h1")
        try await store.put(id: id, revision: 2, baseRevision: 1, blob: Data([2]), dirty: true, contentHash: "h2")
        // A seal again of the same payload (no hash) and the sync marks keep the list.
        try await store.put(id: id, revision: 3, baseRevision: 1, blob: Data([3]), dirty: true)
        try await store.markClean(id: id, revision: 3, pushedBlob: Data([3]))
        try await store.markDirty(id: id, baseRevision: 0)
        try await store.markUnreadable(id: id, serverRevision: 4)
        #expect(await store.knownContent(id) == ["h1", "h2"])
        // A hash seen again moves to the end; the list survives a reopen.
        try await store.put(id: id, revision: 4, baseRevision: 4, blob: Data([4]), dirty: false, contentHash: "h1")
        let reopened = try LocalStore(directory: dir)
        #expect(await reopened.knownContent(id) == ["h2", "h1"])
        // Only the most recent hashes are kept.
        for n in 0..<LocalStore.knownContentLimit {
            try await reopened.put(
                id: id, revision: UInt64(5 + n), baseRevision: UInt64(5 + n), blob: Data([5]), dirty: false,
                contentHash: "n\(n)")
        }
        let known = await reopened.knownContent(id)
        #expect(known.count == LocalStore.knownContentLimit)
        #expect(known.first == "n0")
        #expect(known.last == "n\(LocalStore.knownContentLimit - 1)")
        #expect(await reopened.knownContent(UUID()).isEmpty)
    }
}

@Test func clearUnreadableKeepsBlobAndState() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        try await store.put(id: id, revision: 3, baseRevision: 1, blob: Data([9]), dirty: true)
        try await store.markUnreadable(id: id, serverRevision: 4)
        try await store.clearUnreadable(id: id)
        #expect(await store.record(id) == LocalRecord(revision: 3, baseRevision: 1, dirty: true))
        #expect(try await store.blob(id) == Data([9]))
        let reopened = try LocalStore(directory: dir)
        #expect(await reopened.record(id)?.unreadableRevision == nil)
        let unknown = UUID()
        await #expect(throws: LocalStoreError.unknownEntry(unknown)) { try await store.clearUnreadable(id: unknown) }
    }
}

@Test func resetCursorKeepsEntries() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        try await store.put(id: id, revision: 1, baseRevision: 1, blob: Data([1]), dirty: false)
        try await store.setSync(cursor: 40, feedId: "feed-1")
        try await store.resetCursor()
        #expect(await store.cursor == 0)
        #expect(await store.ids() == [id])
        #expect(try await store.blob(id) == Data([1]))
        let reopened = try LocalStore(directory: dir)
        #expect(await reopened.cursor == 0)
    }
}

@Test func corruptStateFileThrows() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        try await store.put(id: UUID(), revision: 1, baseRevision: 1, blob: Data([1]), dirty: false)
        let state = dir.appendingPathComponent("state.json")
        let full = try Data(contentsOf: state)
        try full.prefix(full.count / 2).write(to: state)
        #expect(throws: (any Error).self) { try LocalStore(directory: dir) }
    }
}

@Test func newerSchemaIsRefused() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        try await store.put(id: UUID(), revision: 1, baseRevision: 1, blob: Data([1]), dirty: false)
        let state = dir.appendingPathComponent("state.json")
        // A later app version wrote schema 2 (here with an unknown field too).
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        object["schema"] = 2
        object["newField"] = true
        let newer = try JSONSerialization.data(withJSONObject: object)
        try newer.write(to: state)
        // A blob file no record points at: a store that does not open must not clean it up.
        let stray = dir.appendingPathComponent("entries/stray.blob")
        try Data([9]).write(to: stray)

        #expect(throws: LocalStoreError.unsupportedSchema(2)) { try LocalStore(directory: dir) }
        // Nothing was rewritten or deleted.
        #expect(try Data(contentsOf: state) == newer)
        #expect(FileManager.default.fileExists(atPath: stray.path))
        #expect(try blobFiles(dir).count == 2)

        // A state with no schema at all is refused too, as schema 0.
        object.removeValue(forKey: "schema")
        try JSONSerialization.data(withJSONObject: object).write(to: state)
        #expect(throws: LocalStoreError.unsupportedSchema(0)) { try LocalStore(directory: dir) }
    }
}

@Test func holdsDataSeesStateOrBlobs() async throws {
    try await withTempDirectory { dir in
        // No folder, or a store that was only opened: nothing is held.
        #expect(!LocalStore.holdsData(in: dir))
        let store = try LocalStore(directory: dir)
        #expect(!LocalStore.holdsData(in: dir))
        // A state.json counts, even with no records (a first sync of an empty journal).
        try await store.setSync(cursor: 0, feedId: "feed-1")
        #expect(LocalStore.holdsData(in: dir))
    }
    try await withTempDirectory { dir in
        // A blob file counts too.
        let entries = dir.appendingPathComponent("entries", isDirectory: true)
        try FileManager.default.createDirectory(at: entries, withIntermediateDirectories: true)
        try Data([1]).write(to: entries.appendingPathComponent("x.blob"))
        #expect(LocalStore.holdsData(in: dir))
    }
}

// MARK: Batches

@Test func applyCommitsOnce() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let a = UUID()
        let b = UUID()
        try await store.put(id: a, revision: 1, baseRevision: 1, blob: Data([1]), dirty: false, contentHash: "a1")
        let before = await store.generation

        try await store.apply([
            .put(id: a, revision: 2, baseRevision: 1, blob: Data([2]), dirty: true, contentHash: "a2"),
            .put(id: b, revision: 1, baseRevision: 0, blob: Data([3]), dirty: true),
            .put(id: b, revision: 2, baseRevision: 0, blob: Data([4]), dirty: true),
            .markUnreadable(id: a, serverRevision: 5),
            .setSync(cursor: 9, feedId: "feed-1"),
        ])

        // One state write for the whole batch. Later changes build on earlier ones.
        #expect(await store.generation == before + 1)
        #expect(await store.record(a) == LocalRecord(revision: 2, baseRevision: 1, dirty: true, unreadableRevision: 5))
        #expect(await store.record(b) == LocalRecord(revision: 2, baseRevision: 0, dirty: true))
        #expect(await store.knownContent(a) == ["a1", "a2"])
        // Replaced files are gone, also the one the batch wrote and replaced itself.
        #expect(try blobFiles(dir).count == 2)
        let reopened = try LocalStore(directory: dir)
        #expect(try await reopened.blob(a) == Data([2]))
        #expect(try await reopened.blob(b) == Data([4]))
        #expect(
            await reopened.record(a) == LocalRecord(revision: 2, baseRevision: 1, dirty: true, unreadableRevision: 5))
        #expect(await reopened.cursor == 9)
        #expect(await reopened.feedId == "feed-1")
    }
}

@Test func applyErrorStoresNothing() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let a = UUID()
        try await store.put(id: a, revision: 1, baseRevision: 1, blob: Data([1]), dirty: false)
        try await store.setSync(cursor: 3, feedId: "feed-1")
        let state = dir.appendingPathComponent("state.json")
        let stateBefore = try Data(contentsOf: state)
        let before = await store.generation
        let unknown = UUID()

        // A change in the middle of the batch fails.
        await #expect(throws: LocalStoreError.unknownEntry(unknown)) {
            try await store.apply([
                .put(id: a, revision: 2, baseRevision: 1, blob: Data([2]), dirty: true),
                .put(id: UUID(), revision: 1, baseRevision: 0, blob: Data([3]), dirty: true),
                .markDirty(id: unknown, baseRevision: 0),
                .setSync(cursor: 7, feedId: "feed-2"),
            ])
        }

        // Nothing of it is stored, and the blob files it wrote are gone.
        #expect(await store.generation == before)
        #expect(try Data(contentsOf: state) == stateBefore)
        #expect(await store.ids() == [a])
        #expect(await store.record(a) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
        #expect(try await store.blob(a) == Data([1]))
        #expect(await store.cursor == 3)
        #expect(await store.feedId == "feed-1")
        #expect(try blobFiles(dir).count == 1)
    }
}

@Test func applyStateWriteFailureKeepsPreviousState() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let a = UUID()
        try await store.put(id: a, revision: 1, baseRevision: 1, blob: Data([1]), dirty: false)
        try await store.setSync(cursor: 3, feedId: "feed-1")
        let state = dir.appendingPathComponent("state.json")
        let stateBefore = try Data(contentsOf: state)
        // The blob folder stays writable; the folder of state.json does not, so only the state write fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }

        await #expect(throws: (any Error).self) {
            try await store.apply([
                .put(id: a, revision: 2, baseRevision: 1, blob: Data([2]), dirty: true),
                .put(id: UUID(), revision: 1, baseRevision: 0, blob: Data([3]), dirty: true),
                .setSync(cursor: 7, feedId: "feed-2"),
            ])
        }

        // The previous state and its blob stay; the new blob files are gone.
        #expect(try Data(contentsOf: state) == stateBefore)
        #expect(await store.ids() == [a])
        #expect(await store.record(a) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
        #expect(try await store.blob(a) == Data([1]))
        #expect(await store.cursor == 3)
        #expect(try blobFiles(dir).count == 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        let reopened = try LocalStore(directory: dir)
        #expect(await reopened.record(a) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
        #expect(try await reopened.blob(a) == Data([1]))
        #expect(await reopened.feedId == "feed-1")
        // The open store carries on.
        try await store.apply([.put(id: a, revision: 2, baseRevision: 1, blob: Data([2]), dirty: true)])
        #expect(try await store.blob(a) == Data([2]))
        #expect(try blobFiles(dir).count == 1)
    }
}
