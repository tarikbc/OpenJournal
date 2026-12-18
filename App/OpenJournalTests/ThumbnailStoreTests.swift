import Foundation
import Testing
import UIKit
import OpenJournalCore
@testable import OpenJournal

struct ThumbnailStoreTests {
    private func key(_ size: ImmichMediaSize = .thumbnail) -> ThumbnailKey {
        ThumbnailKey(assetId: UUID().uuidString.lowercased(), size: size)
    }

    @Test func thumbnailCachedOnDisk() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let id = UUID().uuidString.lowercased()
        let immich = FakeImmichServer(pictures: [id: TestPictures.png(width: 8, height: 6)])

        let media = immich.media(store: ThumbnailStore(directory: folder.url))
        let first = try await media.thumbnail(id: id)
        #expect(first.size == CGSize(width: 8, height: 6))
        #expect(immich.requests.count == 1)
        let sent = try #require(immich.requests.first)
        #expect(sent.url?.path == "/api/assets/\(id)/thumbnail")
        #expect(sent.url?.query == "size=thumbnail")
        #expect(sent.value(forHTTPHeaderField: "x-api-key") == "test-key")

        // One file, named by a hash of the size and the id: no asset id in the folder.
        let name = ThumbnailKey(assetId: id, size: .thumbnail).fileName
        #expect(folder.files == [name])
        #expect(!name.contains(id))
        #expect(ThumbnailDisk.writeOptions.contains(.completeFileProtectionUnlessOpen))
        #expect(ThumbnailDisk.protection == .completeUnlessOpen)
        #if !targetEnvironment(simulator)
        // The simulator does not report file protection; an iPhone does.
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.url.appendingPathComponent(name).path)
        #expect(attributes[.protectionKey] as? FileProtectionType == .completeUnlessOpen)
        #endif

        // The next launch: memory is empty, the picture comes from disk, Immich is not asked.
        let relaunched = immich.media(store: ThumbnailStore(directory: folder.url))
        #expect(relaunched.cachedImage(id: id, size: .thumbnail) == nil)
        let second = try await relaunched.thumbnail(id: id)
        #expect(second.size == first.size)
        #expect(immich.requests.count == 1)
        // Now it is in memory too.
        #expect(relaunched.cachedImage(id: id, size: .thumbnail) != nil)

        // The preview is another key: it is asked for.
        _ = try await relaunched.preview(id: id)
        #expect(immich.requests.count == 2)
        #expect(immich.requests.last?.url?.query == "size=preview")
        #expect(folder.files.count == 2)
    }

    @Test func notAPictureIsNotKept() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let id = UUID().uuidString.lowercased()
        let immich = FakeImmichServer(pictures: [id: Data("<html>login</html>".utf8)])
        let store = ThumbnailStore(directory: folder.url)
        let media = immich.media(store: store)
        await #expect(throws: ImmichError.invalidResponse) { _ = try await media.thumbnail(id: id) }
        #expect(folder.files.isEmpty)
        #expect(store.memoryCount == 0)
    }

    @Test func lruEvictsOverCap() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let disk = ThumbnailDisk(directory: folder.url, capacity: 1000)
        let a = key(), b = key(), c = key(), d = key()
        await disk.write(Data(count: 300), for: a)
        await disk.write(Data(count: 300), for: b)
        await disk.write(Data(count: 300), for: c)
        #expect(await disk.usage == 900)
        // a is used again, so b is now the least recently used.
        #expect(await disk.data(for: a)?.count == 300)
        await disk.write(Data(count: 300), for: d)
        #expect(await disk.usage == 900)
        #expect(await disk.fileNames == [a.fileName, c.fileName, d.fileName])
        #expect(Set(folder.files) == [a.fileName, c.fileName, d.fileName])
        #expect(await disk.data(for: b) == nil)

        // Rewriting a file counts its new size once.
        await disk.write(Data(count: 100), for: c)
        #expect(await disk.usage == 700)

        // A file bigger than the whole cache is not kept, and evicts nothing.
        let big = key()
        await disk.write(Data(count: 1001), for: big)
        #expect(await disk.data(for: big) == nil)
        #expect(await disk.usage == 700)

        // The order survives a restart through the modification dates; the cap applies at once. A file that is not
        // a cache file (a write cut short) is removed.
        let dates = [(c, 2020), (a, 2021), (d, 2022)]
        for (key, year) in dates {
            let date = try #require(Calendar(identifier: .gregorian).date(from: DateComponents(year: year)))
            try FileManager.default.setAttributes(
                [.modificationDate: date], ofItemAtPath: folder.url.appendingPathComponent(key.fileName).path)
        }
        try Data(count: 10).write(to: folder.url.appendingPathComponent(".tmp-cut-short"))
        let reopened = ThumbnailDisk(directory: folder.url, capacity: 650)
        #expect(await reopened.usage == 600)
        #expect(await reopened.fileNames == [a.fileName, d.fileName])
        #expect(Set(folder.files) == [a.fileName, d.fileName])
    }

    @Test func memoryLRUEvictsOverCap() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let png = TestPictures.png(width: 10, height: 10)
        let cost = ThumbnailStore.cost(of: try #require(ThumbnailStore.decode(png)))
        #expect(cost > 0)
        let store = ThumbnailStore(directory: folder.url, memoryCapacity: cost * 2)
        let a = key(), b = key(), c = key()
        _ = await store.store(png, for: a, generation: store.generation)
        _ = await store.store(png, for: b, generation: store.generation)
        #expect(store.memoryImage(for: a) != nil)  // a is used again
        _ = await store.store(png, for: c, generation: store.generation)
        #expect(store.memoryCount == 2)
        #expect(store.memoryImage(for: b) == nil)
        #expect(store.memoryImage(for: a) != nil)
        #expect(store.memoryImage(for: c) != nil)
        // b is still on disk.
        #expect(await store.image(for: b) != nil)
    }

    @Test func clearMemoryKeepsDiskAndDropsLateLoads() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let store = ThumbnailStore(directory: folder.url)
        let png = TestPictures.png()
        let early = key(), late = key()
        _ = await store.store(png, for: early, generation: store.generation)
        #expect(store.memoryImage(for: early) != nil)

        // A load starts, the journal locks, then the load ends.
        let started = store.generation
        store.clearMemory()
        #expect(store.memoryCount == 0)
        #expect(await store.store(png, for: late, generation: started) != nil)
        #expect(store.memoryImage(for: late) == nil)
        // Both stay on disk for the next unlock.
        #expect(folder.files.count == 2)
        #expect(await store.image(for: late) != nil)
    }

    @Test func lruIndexOrder() {
        var index = LRUIndex<String>()
        index.insert("a", cost: 1)
        index.insert("b", cost: 1)
        index.insert("c", cost: 1)
        index.touch("a")
        #expect(index.evict(toFit: 1) == ["b", "c"])
        #expect(index.totalCost == 1)
        #expect(index.contains("a"))
        let touched = index.touch("b")
        #expect(!touched)
        index.insert("a", cost: 5)
        #expect(index.totalCost == 5)
        index.remove("a")
        #expect(index.totalCost == 0)
        #expect(index.count == 0)
    }

    @Test func cacheLivesInCachesThumbnailsUpTo300MB() {
        #expect(ThumbnailStore.defaultDiskCapacity == 300 * 1024 * 1024)
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #expect(ThumbnailStore.defaultDirectory == caches.appendingPathComponent("thumbnails", isDirectory: true))
    }

    @Test func fileNameIsAHashOfSizeAndId() {
        let id = "8d3c5e2a-0d6f-4c39-9b5c-1f0f6a2a9e11"
        let thumbnail = ThumbnailKey(assetId: id, size: .thumbnail).fileName
        let preview = ThumbnailKey(assetId: id, size: .preview).fileName
        #expect(thumbnail != preview)
        #expect(ThumbnailKey.isFileName(thumbnail))
        #expect(thumbnail == ThumbnailKey(assetId: id, size: .thumbnail).fileName)
        // Even a hostile id stays one plain name inside the folder.
        #expect(ThumbnailKey.isFileName(ThumbnailKey(assetId: "../../Library/x", size: .thumbnail).fileName))
    }
}
