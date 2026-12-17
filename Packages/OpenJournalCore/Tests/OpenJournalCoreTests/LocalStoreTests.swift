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

@Test func dirtyEditKeepsBaseBlob() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        try await store.put(id: id, revision: 2, baseRevision: 2, blob: Data([2]), dirty: false)
        #expect(try await store.baseBlob(id) == nil)
        // A local edit of the clean revision 2: that blob becomes the base blob.
        try await store.put(id: id, revision: 3, baseRevision: 2, blob: Data([3]), dirty: true)
        #expect(try await store.baseBlob(id) == Data([2]))
        // A second edit on the same base keeps it; the first edit's file goes.
        try await store.put(id: id, revision: 4, baseRevision: 2, blob: Data([4]), dirty: true)
        #expect(try await store.blob(id) == Data([4]))
        #expect(try await store.baseBlob(id) == Data([2]))
        #expect(try blobFiles(dir).count == 2)
        // Reopening keeps the base file.
        let reopened = try LocalStore(directory: dir)
        #expect(try await reopened.baseBlob(id) == Data([2]))
        #expect(await reopened.record(id) == LocalRecord(revision: 4, baseRevision: 2, dirty: true))
        #expect(try blobFiles(dir).count == 2)
        // A clean version (for example, a pulled one) drops it.
        try await reopened.put(id: id, revision: 5, baseRevision: 5, blob: Data([5]), dirty: false)
        #expect(try await reopened.baseBlob(id) == nil)
        #expect(try blobFiles(dir).count == 1)

        // A new entry and a dirty version on another base have none.
        let new = UUID()
        try await reopened.put(id: new, revision: 1, baseRevision: 0, blob: Data([1]), dirty: true)
        #expect(try await reopened.baseBlob(new) == nil)
        try await reopened.put(id: id, revision: 7, baseRevision: 6, blob: Data([7]), dirty: true)
        #expect(try await reopened.baseBlob(id) == nil)
        #expect(try await reopened.baseBlob(UUID()) == nil)
        #expect(try blobFiles(dir).count == 2)
    }
}

@Test func markCleanDropsBaseBlob() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        try await store.put(id: id, revision: 1, baseRevision: 1, blob: Data([1]), dirty: false)
        try await store.put(id: id, revision: 2, baseRevision: 1, blob: Data([2]), dirty: true)
        // A push of other bytes changes nothing.
        try await store.markClean(id: id, revision: 2, pushedBlob: Data([9]))
        #expect(try await store.baseBlob(id) == Data([1]))
        try await store.markClean(id: id, revision: 2, pushedBlob: Data([2]))
        #expect(await store.record(id) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
        #expect(try await store.baseBlob(id) == nil)
        #expect(try await store.blob(id) == Data([2]))
        #expect(try blobFiles(dir).count == 1)

        // A sync re-push mark (`markDirty`) leaves no base blob either.
        try await store.put(id: id, revision: 3, baseRevision: 2, blob: Data([3]), dirty: true)
        #expect(try await store.baseBlob(id) == Data([2]))
        try await store.markDirty(id: id, baseRevision: 0)
        #expect(await store.record(id) == LocalRecord(revision: 3, baseRevision: 0, dirty: true))
        #expect(try await store.baseBlob(id) == nil)
        #expect(try await store.blob(id) == Data([3]))
        #expect(try blobFiles(dir).count == 1)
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
