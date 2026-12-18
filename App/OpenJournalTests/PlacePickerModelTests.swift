import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The editor's Place sheet: search, the current location (asked only on tap), and the places of the entry's photos.
@MainActor
struct PlacePickerModelTests {
    static let market = GeoPoint(latitude: -23.5617, longitude: -46.6917)
    static let square = GeoPoint(latitude: -23.5573, longitude: -46.6834)

    /// A fake search that records what it was asked.
    final class FakeSearch: PlaceSearching, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(query: String, near: GeoPoint?)] = []
        let failing = Flag(false)
        let places: [Place]

        init(_ places: [Place]) { self.places = places }

        var calls: [(query: String, near: GeoPoint?)] { lock.withLock { _calls } }

        func places(matching query: String, near point: GeoPoint?) async throws -> [Place] {
            lock.withLock { _calls.append((query, point)) }
            if failing.value { throw URLError(.notConnectedToInternet) }
            return places.filter { $0.name.localizedCaseInsensitiveContains(query) }
        }
    }

    /// A fake location: the access and the answer to the prompt are set; it counts the prompts and fixes.
    @MainActor final class FakeLocation: CurrentLocating {
        var current: LocationAccess
        let answer: LocationAccess
        var point: GeoPoint?
        private(set) var prompts = 0
        private(set) var fixes = 0

        init(_ access: LocationAccess, answer: LocationAccess = .allowed, point: GeoPoint? = PlacePickerModelTests.square) {
            current = access
            self.answer = answer
            self.point = point
        }

        func access() -> LocationAccess { current }

        func requestAccess() async -> LocationAccess {
            prompts += 1
            if current == .notDetermined { current = answer }
            return current
        }

        func currentPoint() async throws -> GeoPoint {
            fixes += 1
            guard current == .allowed, let point else { throw LocationError.unavailable }
            return point
        }
    }

    /// Immich's asset info for the entry's Immich photos.
    final class FakeLookup: ImmichAssetLookup, @unchecked Sendable {
        let assets: [ImmichAsset]
        init(_ assets: [ImmichAsset]) { self.assets = assets }
        func asset(id: String) async throws -> ImmichAsset? { assets.first { $0.id == id } }
    }

    private func model(
        media: [MediaRef] = [], chosen: [Place] = [], search: FakeSearch = FakeSearch([]),
        location: FakeLocation = FakeLocation(.notDetermined), naming: FakePlaceNaming? = nil,
        photoPoints: PhotoPoints? = nil
    ) -> PlacePickerModel {
        PlacePickerModel(
            media: media, chosen: chosen, search: search, location: location,
            placeNames: naming.map { PlaceNames(naming: $0) }, photoPoints: photoPoints)
    }

    @Test func searchFindsPlacesNearThePhotos() async throws {
        let found = Place(
            name: "Pinheiros market", address: "Pinheiros", latitude: Self.market.latitude,
            longitude: Self.market.longitude, source: .search)
        let search = FakeSearch([found])
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        var onIPhone = LibraryPhotosTests.asset("HERE/L0/001")
        onIPhone.location = Self.market
        let library = LibraryPhotos(
            library: FakePhotoLibrary(items: [.init(asset: onIPhone, original: [Data("a".utf8)])]),
            cacheFile: folder.url.appendingPathComponent("c.json"))
        let pending = EditorDraftEditingTests.pending("HERE/L0/001")
        let picker = model(
            media: [pending], chosen: [found], search: search, photoPoints: PhotoPoints(library: library, immich: nil))

        // An empty query asks nothing.
        picker.query = "   "
        await picker.runSearch()
        #expect(search.calls.isEmpty)
        #expect(picker.results.isEmpty)

        // After the photos' places are read, a search looks near the first photo.
        await picker.loadPhotoPlaces()
        picker.query = " market "
        await picker.runSearch()
        #expect(search.calls.map(\.query) == ["market"])
        #expect(search.calls.first?.near == Self.market)
        #expect(picker.results == [found])
        #expect(picker.isChosen(found))
        #expect(!picker.searchFailed)

        // Offline: no results and a note.
        search.failing.value = true
        await picker.runSearch()
        #expect(picker.results.isEmpty)
        #expect(picker.searchFailed)
        #expect(!picker.isSearching)
    }

    @Test func currentLocationIsAskedOnlyOnTap() async throws {
        let location = FakeLocation(.notDetermined, answer: .allowed)
        let naming = FakePlaceNaming([(Self.square, "Praça Benedito Calixto")])
        let picker = model(location: location, naming: naming)

        // Opening the sheet and reading the photos ask nothing.
        await picker.loadPhotoPlaces()
        #expect(location.prompts == 0)
        #expect(location.fixes == 0)

        // The tap asks once, then reads one fix and names it.
        let place = try #require(await picker.currentPlace())
        #expect(location.prompts == 1)
        #expect(location.fixes == 1)
        #expect(place == Place(
            name: "Praça Benedito Calixto", address: "Town", latitude: Self.square.latitude,
            longitude: Self.square.longitude, source: .current))
        #expect(picker.locating == .idle)
        // A second tap does not ask again.
        _ = await picker.currentPlace()
        #expect(location.prompts == 1)

        // Offline names: the place is named by its coordinates.
        naming.failing.value = true
        let unnamed = model(location: FakeLocation(.allowed, point: GeoPoint(latitude: 48.8584, longitude: 2.2945)),
                            naming: naming)
        let point = try #require(await unnamed.currentPlace())
        #expect(point.name == "48.8584° N, 2.2945° E")
        #expect(point.source == .current)
        #expect(PlacePickerModel.coordinateName(Self.square) == "23.5573° S, 46.6834° W")

        // Refused: no place, and the sheet says how to allow it.
        let refused = FakeLocation(.notDetermined, answer: .denied)
        let denied = model(location: refused)
        #expect(await denied.currentPlace() == nil)
        #expect(denied.locating == .denied)
        #expect(refused.fixes == 0)
        // No fix: no place.
        let lost = model(location: FakeLocation(.allowed, point: nil))
        #expect(await lost.currentPlace() == nil)
        #expect(lost.locating == .failed)
    }

    @Test func photoPlacesComeFromTheEntryPhotos() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        // A photo still on the iPhone at the market, an Immich photo at the market, and an Immich photo at the square.
        var onIPhone = LibraryPhotosTests.asset("HERE/L0/001", at: LibraryPhotosTests.noon)
        onIPhone.location = Self.market
        let library = LibraryPhotos(
            library: FakePhotoLibrary(items: [.init(asset: onIPhone, original: [Data("a".utf8)])]),
            cacheFile: folder.url.appendingPathComponent("c.json"))
        let atMarket = UUID().uuidString.lowercased()
        let atSquare = UUID().uuidString.lowercased()
        let noPoint = UUID().uuidString.lowercased()
        let lookup = FakeLookup([
            ImmichFixtures.asset(
                id: atMarket, checksum: ImmichFixtures.checksum(1), takenAt: LibraryPhotosTests.noon.addingTimeInterval(600),
                point: GeoPoint(latitude: -23.5620, longitude: -46.6915)),
            ImmichFixtures.asset(
                id: atSquare, checksum: ImmichFixtures.checksum(2), takenAt: LibraryPhotosTests.noon.addingTimeInterval(7200),
                point: Self.square),
            ImmichFixtures.asset(id: noPoint, checksum: ImmichFixtures.checksum(3), takenAt: LibraryPhotosTests.noon),
        ])
        let media = [
            MediaRef(link: .immich(assetId: atSquare), type: .photo),
            EditorDraftEditingTests.pending("HERE/L0/001"),
            MediaRef(link: .immich(assetId: atMarket), type: .photo),
            MediaRef(link: .immich(assetId: noPoint), type: .photo),
            MediaRef(link: .immich(assetId: "not-a-uuid"), type: .photo),
        ]
        let points = await PhotoPoints(library: library, immich: lookup).points(of: media)
        // Oldest first; photos without a point (or a bad id) are left out.
        #expect(points.map(\.point) == [Self.market, GeoPoint(latitude: -23.5620, longitude: -46.6915), Self.square])

        let naming = FakePlaceNaming([(Self.market, "Pinheiros market"), (Self.square, "Praça Benedito Calixto")])
        let picker = model(media: media, naming: naming, photoPoints: PhotoPoints(library: library, immich: lookup))
        await picker.loadPhotoPlaces()
        #expect(picker.photoPlaces.map(\.place.name) == ["Pinheiros market", "Praça Benedito Calixto"])
        #expect(picker.photoPlaces.map(\.count) == [2, 1])
        #expect(picker.photoPlaces.allSatisfy { $0.place.source == .photo })
        #expect(!picker.isFindingPhotoPlaces)
        // One lookup per spot.
        #expect(naming.calls.count == 2)
    }
}
