import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The photo places of one journal day: the iPhone's geotagged photos and Immich's photos (05:00 to 05:00, with the
/// after-midnight photos of the next calendar day) become named places in time order. Fakes only.
struct DayPhotoPlacesTests {
    private static let zone = TimeZone(identifier: "America/Sao_Paulo")!
    private static let day = "2026-12-19"
    private static let vila = north(P, 600)

    private static func at(_ dayOfMonth: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard
            let date = calendar.date(
                from: DateComponents(year: 2026, month: 12, day: dayOfMonth, hour: hour, minute: minute))
        else { preconditionFailure("not a time") }
        return date
    }

    private static func iPhonePhoto(_ id: String, at time: Date, point: GeoPoint?) -> FakePhotoLibrary.Item {
        FakePhotoLibrary.Item(
            asset: LibraryAsset(
                localIdentifier: id, type: .photo, capturedAt: time, modifiedAt: nil, pixelWidth: 4032,
                pixelHeight: 3024, duration: 0, location: point),
            original: nil)
    }

    private static func immichPhoto(_ n: Int, at time: Date, point: GeoPoint?) -> ImmichAsset {
        ImmichFixtures.asset(
            id: aid(n), checksum: ImmichFixtures.checksum(UInt8(n)), takenAt: time, zone: zone, point: point)
    }

    private func finder(
        iPhone: [FakePhotoLibrary.Item]? = [], immich: FakePositionSource?, folder: TemporaryFolder
    ) -> PhotoDayPlaces {
        let library = iPhone.map {
            LibraryPhotos(
                library: FakePhotoLibrary(items: $0), cacheFile: folder.url.appendingPathComponent("checksums.json"))
        }
        let naming = FakePlaceNaming([(P, "Ibirapuera Park"), (Self.vila, "Vila Madalena")])
        return PhotoDayPlaces(
            library: library, immich: immich, placeNames: PlaceNames(naming: naming), timeZone: Self.zone)
    }

    @Test func placesFromIPhoneAndImmich() async {
        let folder = TemporaryFolder()
        let source = FakePositionSource(days: [
            Self.day: [Self.immichPhoto(1, at: Self.at(19, 15), point: Self.vila)]
        ])
        let finder = finder(
            iPhone: [Self.iPhonePhoto("a", at: Self.at(19, 10), point: P)], immich: source, folder: folder)

        let places = await finder.places(onDay: Self.day)

        #expect(places.map(\.place.name) == ["Ibirapuera Park", "Vila Madalena"])
        #expect(places.allSatisfy { $0.place.source == .photo })
        #expect(places.first?.first == Self.at(19, 10))
        // The next day's window is read too, for the photos after midnight.
        #expect(Set(source.dayCalls) == [Self.day, "2026-12-20"])
    }

    @Test func placesKeepAfterMidnightPhotos() async {
        let folder = TemporaryFolder()
        let source = FakePositionSource(days: [
            Self.day: [
                Self.immichPhoto(1, at: Self.at(19, 4, 59), point: P),
                Self.immichPhoto(2, at: Self.at(19, 22), point: P),
            ],
            "2026-12-20": [
                Self.immichPhoto(3, at: Self.at(20, 4, 50), point: Self.vila),
                Self.immichPhoto(4, at: Self.at(20, 5, 10), point: north(P, 1_500)),
            ],
        ])
        let places = await finder(iPhone: nil, immich: source, folder: folder).places(onDay: Self.day)

        // The 04:59 photo of the day before its start and the 05:10 photo of the next morning are out.
        #expect(places.map(\.place.name) == ["Ibirapuera Park", "Vila Madalena"])
        #expect(places.map(\.count) == [1, 1])
        #expect(places.first?.first == Self.at(19, 22))
        #expect(places.last?.first == Self.at(20, 4, 50))
    }

    @Test func placesWithoutImmich() async {
        let folder = TemporaryFolder()
        let phone = [
            Self.iPhonePhoto("a", at: Self.at(19, 10), point: P), Self.iPhonePhoto("b", at: Self.at(19, 11), point: nil),
        ]

        // Immich missing, or failing: the iPhone's points only.
        let none = await finder(iPhone: phone, immich: nil, folder: folder).places(onDay: Self.day)
        #expect(none.map(\.place.name) == ["Ibirapuera Park"])
        let failing = FakePositionSource(failure: URLError(.notConnectedToInternet))
        let offline = await finder(iPhone: phone, immich: failing, folder: folder).places(onDay: Self.day)
        #expect(offline.map(\.place.name) == ["Ibirapuera Park"])

        // No photo library: Immich's points only.
        let source = FakePositionSource(days: [Self.day: [Self.immichPhoto(1, at: Self.at(19, 15), point: Self.vila)]])
        let onlyImmich = await finder(iPhone: nil, immich: source, folder: folder).places(onDay: Self.day)
        #expect(onlyImmich.map(\.place.name) == ["Vila Madalena"])

        // Nothing at all.
        let nothing = await finder(iPhone: nil, immich: nil, folder: folder).places(onDay: Self.day)
        #expect(nothing.isEmpty)
    }
}
