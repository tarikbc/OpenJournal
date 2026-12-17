import Foundation
import Testing

@testable import OpenJournalCore

private func withTempDirectory(_ body: (URL) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    try await body(dir)
}

@Test func putThenRead() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        let blob = Data([1, 2, 3, 4])
        try await store.put(id: id, revision: 3, blob: blob, dirty: true)
        #expect(try await store.blob(id) == blob)
        #expect(await store.record(id) == LocalRecord(revision: 3, dirty: true, unreadableRevision: nil))
        #expect(await store.ids() == [id])
        #expect(await store.record(UUID()) == nil)
        #expect(try await store.blob(UUID()) == nil)
        let file = dir.appendingPathComponent("entries/\(id.uuidString.lowercased()).blob")
        #expect(try Data(contentsOf: file) == blob)
    }
}

@Test func stateSurvivesReopen() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let a = UUID()
        let b = UUID()
        try await store.put(id: a, revision: 1, blob: Data([1]), dirty: true)
        try await store.put(id: b, revision: 2, blob: Data([2]), dirty: false)
        try await store.setSync(cursor: 17, feedId: "feed-1")

        let reopened = try LocalStore(directory: dir)
        #expect(await reopened.record(a) == LocalRecord(revision: 1, dirty: true, unreadableRevision: nil))
        #expect(await reopened.record(b) == LocalRecord(revision: 2, dirty: false, unreadableRevision: nil))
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
        try await store.put(id: id, revision: 1, blob: Data([9]), dirty: true)
        try await store.markClean(id: id, revision: 1)
        #expect(await store.record(id)?.dirty == false)
        #expect(await store.dirtyIDs().isEmpty)
    }
}

@Test func unreadableKeepsBlob() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        try await store.put(id: id, revision: 2, blob: Data([7, 7]), dirty: false)
        try await store.markUnreadable(id: id, serverRevision: 5)
        #expect(try await store.blob(id) == Data([7, 7]))
        #expect(await store.record(id) == LocalRecord(revision: 2, dirty: false, unreadableRevision: 5))
        let reopened = try LocalStore(directory: dir)
        #expect(await reopened.record(id)?.unreadableRevision == 5)
    }
}

@Test func resetCursorKeepsEntries() async throws {
    try await withTempDirectory { dir in
        let store = try LocalStore(directory: dir)
        let id = UUID()
        try await store.put(id: id, revision: 1, blob: Data([1]), dirty: false)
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
        try await store.put(id: UUID(), revision: 1, blob: Data([1]), dirty: false)
        let state = dir.appendingPathComponent("state.json")
        let full = try Data(contentsOf: state)
        try full.prefix(full.count / 2).write(to: state)
        #expect(throws: (any Error).self) { try LocalStore(directory: dir) }
    }
}
