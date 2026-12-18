import CryptoKit
import Foundation
import OpenJournalCore
import Photos
import Testing
import UIKit
@testable import OpenJournal

@MainActor
struct LibraryPhotosTests {
    /// 2026-12-16T10:54:22Z.
    static let noon = Date(timeIntervalSince1970: 1_797_418_462)

    static func asset(
        _ id: String, at date: Date = noon, type: MediaType = .photo, width: Int = 4032, height: Int = 3024,
        modified: Date? = nil
    ) -> LibraryAsset {
        LibraryAsset(
            localIdentifier: id, type: type, capturedAt: date, modifiedAt: modified, pixelWidth: width,
            pixelHeight: height, duration: type == .video ? 12 : 0)
    }

    static func sha1(_ data: Data) -> String {
        Data(Insecure.SHA1.hash(data: data)).base64EncodedString()
    }

    private func photos(_ library: FakePhotoLibrary, folder: TemporaryFolder, capacity: Int = 20_000)
        -> LibraryPhotos
    {
        LibraryPhotos(
            library: library, cacheFile: folder.url.appendingPathComponent("checksums.json"), cacheCapacity: capacity)
    }

    @Test func sha1MatchesImmichFormat() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        // 3 MB in 64 KB chunks, as PhotoKit streams an original.
        let big = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let chunks = stride(from: 0, to: big.count, by: 65_536).map { big[$0..<min($0 + 65_536, big.count)] }
        let library = FakePhotoLibrary(items: [
            .init(asset: Self.asset("abc"), original: [Data("a".utf8), Data("bc".utf8)]),
            .init(asset: Self.asset("empty"), original: []),
            .init(asset: Self.asset("big", type: .video), original: chunks.map { Data($0) }),
        ])
        let photos = photos(library, folder: folder)

        // Known SHA-1 vectors, in base64 with padding like Immich's `checksum`.
        #expect(try await photos.sha1(of: Self.asset("abc")) == "qZk+NkcGgWq6PiVxeFDCbJzQ2J0=")
        #expect(try await photos.sha1(of: Self.asset("empty")) == "2jmj7l5rSw0yVb/vlWAYkK/YBwk=")
        // Chunk by chunk gives the hash of the whole file.
        let streamed = try await photos.sha1(of: Self.asset("big", type: .video))
        #expect(streamed == Self.sha1(big))
        // The form Immich sends: 28 characters, 20 bytes (a checksum from the Immich fixture too).
        #expect(streamed.count == 28)
        #expect(ImmichMatch.isChecksum(streamed))
        #expect(ImmichMatch.isChecksum("jyaUAg4MAaCWN2MXmK+Z6g+APd4="))
        #expect(!ImmichMatch.isChecksum("a9993e364706816aba3e25717850c26c9cd0d89d"))
        #expect(!ImmichMatch.isChecksum(""))
        // The day lists never download from iCloud.
        #expect(library.reads.allSatisfy { !$0.allowsNetwork })

        let stream = SHA1Stream()
        stream.update(Data("The quick brown fox ".utf8))
        stream.update(Data("jumps over the lazy dog".utf8))
        #expect(stream.base64() == "L9ThxnotKPzthJ7hu3bnORuT6xI=")
    }

    @Test func originalResourceIsThePhotoOrTheVideo() {
        let pick = PhotoKitLibrary.originalResourceType
        // A Live Photo: the still, as Immich's checksum is of the still.
        #expect(pick(.image, [.pairedVideo, .photo]) == .photo)
        // An edited photo: the original, not the edit.
        #expect(pick(.image, [.fullSizePhoto, .adjustmentData, .photo]) == .photo)
        #expect(pick(.image, [.fullSizePhoto]) == .fullSizePhoto)
        #expect(pick(.video, [.fullSizeVideo, .video]) == .video)
        #expect(pick(.image, [.pairedVideo]) == nil)
        #expect(pick(.audio, [.audio]) == nil)
        #expect(PhotoKitLibrary.access(.authorized) == .full)
        #expect(PhotoKitLibrary.access(.limited) == .limited)
        #expect(PhotoKitLibrary.access(.denied) == .denied)
        #expect(PhotoKitLibrary.access(.restricted) == .denied)
        #expect(PhotoKitLibrary.access(.notDetermined) == .notDetermined)
    }

    @Test func checksumCachedPerIdentifierAndModification() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let edited = Date(timeIntervalSince1970: 1_797_420_000)
        let library = FakePhotoLibrary(items: [
            .init(asset: Self.asset("ID-1/L0/001"), original: [Data("abc".utf8)]),
            .init(asset: Self.asset("ID-2/L0/001"), original: [Data("xyz".utf8)]),
        ])
        let photos = photos(library, folder: folder)
        let first = try await photos.sha1(of: Self.asset("ID-1/L0/001"))
        #expect(library.reads.count == 1)
        // Again: from the cache.
        #expect(try await photos.sha1(of: Self.asset("ID-1/L0/001")) == first)
        #expect(library.reads.count == 1)

        // A new launch reads the cache file.
        let relaunched = self.photos(library, folder: folder)
        #expect(try await relaunched.sha1(of: Self.asset("ID-1/L0/001")) == first)
        #expect(library.reads.count == 1)
        // A new modification date hashes again.
        _ = try await relaunched.sha1(of: Self.asset("ID-1/L0/001", modified: edited))
        #expect(library.reads.count == 2)

        // The file names no asset and holds no entry content: hashed keys and checksums only.
        let file = try String(contentsOf: folder.url.appendingPathComponent("checksums.json"), encoding: .utf8)
        #expect(!file.contains("ID-1"))
        #expect(!file.contains("L0"))
        #expect(LibraryPhotos.cacheKey(Self.asset("ID-1/L0/001")).count == 64)
        #expect(LibraryPhotos.cacheKey(Self.asset("ID-1/L0/001"))
            != LibraryPhotos.cacheKey(Self.asset("ID-1/L0/001", modified: edited)))
        #expect(LibraryPhotos.writeOptions.contains(.completeFileProtectionUnlessOpen))
        #if !targetEnvironment(simulator)
        let attributes = try FileManager.default.attributesOfItem(
            atPath: folder.url.appendingPathComponent("checksums.json").path)
        #expect(attributes[.protectionKey] as? FileProtectionType == .completeUnlessOpen)
        #endif

        // Above the capacity, the least recently used go first.
        let small = FakePhotoLibrary(
            items: (0..<11).map { .init(asset: Self.asset("S\($0)"), original: [Data([UInt8($0)])]) })
        let capped = TemporaryFolder()
        defer { capped.cleanUp() }
        let cache = self.photos(small, folder: capped, capacity: 10)
        for index in 0..<11 { _ = try await cache.sha1(of: Self.asset("S\(index)")) }
        let reread = self.photos(small, folder: capped, capacity: 10)
        let before = small.reads.count
        _ = try await reread.sha1(of: Self.asset("S10"))
        #expect(small.reads.count == before)
        _ = try await reread.sha1(of: Self.asset("S0"))
        #expect(small.reads.count == before + 1)
    }

    @Test func accessRulesAndLimitedSelection() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let items: [FakePhotoLibrary.Item] = [.init(asset: Self.asset("SELECTED"), original: [Data("abc".utf8)])]
        let utc = TimeZone.gmt

        // Limited access: what the user selected is readable.
        let limited = FakePhotoLibrary(access: .limited, items: items, picture: TestPictures.image())
        let shown = photos(limited, folder: folder)
        #expect(await shown.assets(onDay: "2026-12-16", timeZone: utc).map(\.localIdentifier) == ["SELECTED"])
        #expect(await shown.asset(localIdentifier: "SELECTED") != nil)
        let photo = try await shown.pendingPhoto(for: Self.asset("SELECTED"))
        #expect(await shown.image(for: photo, size: .thumbnail) != nil)
        #expect(await shown.image(for: photo, size: .preview) != nil)
        #expect(await shown.image(localIdentifier: "SELECTED", size: .thumbnail) != nil)
        #expect(limited.imageSizes == [500, 1600, 500])

        // No access: nothing is read and nothing is asked.
        for access in [LibraryAccess.denied, .notDetermined] {
            let closed = FakePhotoLibrary(access: access, items: items, picture: TestPictures.image())
            let none = photos(closed, folder: folder)
            #expect(await none.assets(onDay: "2026-12-16", timeZone: utc).isEmpty)
            #expect(await none.asset(localIdentifier: "SELECTED") == nil)
            #expect(await none.image(for: photo, size: .thumbnail) == nil)
            #expect(await none.image(localIdentifier: "SELECTED", size: .thumbnail) == nil)
            #expect(await none.countSimilar(to: photo, type: .photo) == nil)
            #expect(closed.listCalls == 0)
            #expect(closed.imageSizes.isEmpty)
        }
        // Asking: the answer comes from the library.
        let asking = FakePhotoLibrary(access: .notDetermined, granted: .limited, items: items)
        #expect(await photos(asking, folder: folder).requestAccess() == .limited)
        #expect(LibraryAccess.limited.canRead && LibraryAccess.full.canRead)
        #expect(!LibraryAccess.denied.canRead && !LibraryAccess.notDetermined.canRead)

        // A link made on another device (or a deleted photo): no picture, "On iPhone".
        let elsewhere = PendingPhoto(
            localIdentifier: "OTHER", sha1Base64: photo.sha1Base64, capturedAt: Self.noon, pixelWidth: 1,
            pixelHeight: 1)
        #expect(await shown.image(for: elsewhere, size: .thumbnail) == nil)
        let model = MediaImageModel(
            ref: MediaRef(link: .pending(elsewhere), type: .photo), size: .thumbnail, media: nil, library: shown)
        await model.load()
        #expect(model.state == .onIPhone)
    }

    @Test func dayRangeIsTheLocalDay() throws {
        let utc = try #require(LibraryPhotos.range(ofDay: "2026-12-16", in: .gmt))
        #expect(utc.start == Date(timeIntervalSince1970: 1_797_379_200))
        #expect(utc.end.timeIntervalSince(utc.start) == 86_400)
        let saoPaulo = try #require(TimeZone(identifier: "America/Sao_Paulo"))
        let local = try #require(LibraryPhotos.range(ofDay: "2026-12-16", in: saoPaulo))
        #expect(local.start == utc.start.addingTimeInterval(3 * 3600))
        #expect(LibraryPhotos.range(ofDay: "2026-02-31", in: .gmt) == nil)
        #expect(LibraryPhotos.range(ofDay: "16/12/2026", in: .gmt) == nil)
    }

    @Test func pendingPhotoAndMediaRef() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let inImmich = Self.asset("IN-IMMICH", type: .livePhoto, width: 3024, height: 4032)
        let onlyHere = Self.asset("ONLY-HERE", type: .video, width: 1920, height: 1080)
        let library = FakePhotoLibrary(items: [
            .init(asset: inImmich, original: [Data("abc".utf8)]),
            .init(asset: onlyHere, original: [Data("xyz".utf8)]),
        ])
        let photos = photos(library, folder: folder)
        let immichId = UUID().uuidString.lowercased()
        let immich = FakeImmichSearch(assets: [
            ImmichFixtures.asset(id: immichId, checksum: "qZk+NkcGgWq6PiVxeFDCbJzQ2J0=", takenAt: Self.noon)
        ])

        // Immich has the same file: an Immich link, with the iPhone's type.
        #expect(
            try await photos.mediaRef(for: inImmich, immich: immich)
                == MediaRef(link: .immich(assetId: immichId), type: .livePhoto))
        // Not in Immich: a pending link with the SHA-1, the capture time and the size. Adding may download from
        // iCloud to hash.
        let pending = try await photos.mediaRef(for: onlyHere, immich: immich)
        let expected = PendingPhoto(
            localIdentifier: "ONLY-HERE", sha1Base64: Self.sha1(Data("xyz".utf8)), capturedAt: Self.noon,
            pixelWidth: 1920, pixelHeight: 1080)
        #expect(pending == MediaRef(link: .pending(expected), type: .video))
        #expect(library.reads.allSatisfy { $0.allowsNetwork })
        // Immich offline or not set: pending.
        let offline = FakeImmichSearch(failure: .notConnectedToInternet)
        #expect(try await photos.mediaRef(for: inImmich, immich: offline).link.isPending)
        #expect(try await photos.mediaRef(for: inImmich, immich: nil).link.isPending)
    }

    @Test func dayPhotosMarksPhotosNotInImmich() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let t = Self.noon
        let ids = (0..<6).map { _ in UUID().uuidString.lowercased() }
        // On the iPhone:
        let backedUp = Self.asset("BACKED-UP", at: t)  // in Immich, same file
        let notYet = Self.asset("NOT-YET", at: t.addingTimeInterval(60))  // not in Immich
        let editedCopy = Self.asset("EDITED", at: t.addingTimeInterval(120))  // Immich has a converted copy
        let otherDay = Self.asset("OTHER-DAY", at: t.addingTimeInterval(180))  // Immich files it under another day
        let inICloud = Self.asset("ICLOUD", at: t.addingTimeInterval(240))  // original not on the iPhone
        let library = FakePhotoLibrary(items: [
            .init(asset: backedUp, original: [Data("backed".utf8)]),
            .init(asset: notYet, original: [Data("not yet".utf8)]),
            .init(asset: editedCopy, original: [Data("edited".utf8)]),
            .init(asset: otherDay, original: [Data("other".utf8)]),
            .init(asset: inICloud, original: nil),
        ])
        // In Immich:
        // UTC+14: Immich's local day of this photo is the 17th.
        let kiritimati = try #require(TimeZone(identifier: "Pacific/Kiritimati"))
        let immichAssets = [
            ImmichFixtures.asset(id: ids[0], checksum: Self.sha1(Data("backed".utf8)), takenAt: t),
            ImmichFixtures.asset(
                id: ids[1], checksum: ImmichFixtures.checksum(1), takenAt: t.addingTimeInterval(120.4), width: 3024,
                height: 4032),
            ImmichFixtures.asset(
                id: ids[2], checksum: Self.sha1(Data("other".utf8)), takenAt: t.addingTimeInterval(180),
                zone: kiritimati),
            ImmichFixtures.asset(id: ids[3], checksum: ImmichFixtures.checksum(2), takenAt: t.addingTimeInterval(300)),
        ]
        let immich = FakeImmichSearch(assets: immichAssets)
        let photos = photos(library, folder: folder)

        let day = await photos.dayPhotos("2026-12-16", timeZone: .gmt, immich: immich)
        #expect(!day.immichOffline)
        #expect(day.access == .full)
        #expect(day.items.map(\.id) == [
            "immich/\(ids[0])", "library/NOT-YET", "immich/\(ids[1])", "immich/\(ids[2])", "library/ICLOUD",
            "immich/\(ids[3])",
        ])
        #expect(immich.dayCalls == ["2026-12-16"])
        #expect(library.reads.allSatisfy { !$0.allowsNetwork })

        // Immich offline: the iPhone's photos only, with the note.
        let offline = await photos.dayPhotos(
            "2026-12-16", timeZone: .gmt, immich: FakeImmichSearch(assets: immichAssets, failure: .timedOut))
        #expect(offline.immichOffline)
        #expect(offline.items.map(\.id) == [backedUp, notYet, editedCopy, otherDay, inICloud].map { "library/" + $0.id })
        let unset = await photos.dayPhotos("2026-12-16", timeZone: .gmt, immich: nil)
        #expect(unset.immichOffline && unset.items.count == 5)

        // No library access: Immich's photos only.
        let closed = await self.photos(FakePhotoLibrary(access: .denied), folder: folder)
            .dayPhotos("2026-12-16", timeZone: .gmt, immich: immich)
        #expect(closed.access == .denied)
        #expect(closed.items.map(\.id) == ["immich/\(ids[0])", "immich/\(ids[1])", "immich/\(ids[3])"])

        // Two iPhone photos in the same second (a burst) and one Immich copy: both stay "On iPhone".
        let burst = FakePhotoLibrary(items: [
            .init(asset: Self.asset("B1", at: t), original: nil),
            .init(asset: Self.asset("B2", at: t.addingTimeInterval(0.5)), original: nil),
        ])
        let one = FakeImmichSearch(assets: [
            ImmichFixtures.asset(id: ids[4], checksum: ImmichFixtures.checksum(3), takenAt: t)
        ])
        let burstDay = await self.photos(burst, folder: folder).dayPhotos("2026-12-16", timeZone: .gmt, immich: one)
        #expect(burstDay.items.map(\.id) == ["immich/\(ids[4])", "library/B1", "library/B2"])
    }
}

extension MediaLink {
    var isPending: Bool {
        if case .pending = self { return true }
        return false
    }
}
