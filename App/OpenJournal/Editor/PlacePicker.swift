import CoreLocation
import Foundation
import MapKit
import Observation
import OpenJournalCore
import SwiftUI
import UIKit

// MARK: Search

/// Finds places by name or address. `MapKitPlaceSearch` is the real one; tests use fakes.
protocol PlaceSearching: Sendable {
    /// Places that match `query`, nearest to `point` first when there is one. Their source is `.search`.
    func places(matching query: String, near point: GeoPoint?) async throws -> [Place]
}

/// Apple's place search (`MKLocalSearch`). The words and the point go to Apple's maps service only; never to the
/// OpenJournal server or Immich.
struct MapKitPlaceSearch: PlaceSearching {
    static let maxResults = 20

    func places(matching query: String, near point: GeoPoint?) async throws -> [Place] {
        try await Self.search(query, near: point)
    }

    @MainActor private static func search(_ query: String, near point: GeoPoint?) async throws -> [Place] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.pointOfInterest, .address]
        if let point {
            request.region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude),
                latitudinalMeters: 50_000, longitudinalMeters: 50_000)
        }
        let response = try await MKLocalSearch(request: request).start()
        return response.mapItems.prefix(maxResults).compactMap { item in
            let coordinate = item.location.coordinate
            guard let point = GeoPoint(latitude: coordinate.latitude as Double?, longitude: coordinate.longitude as Double?) else {
                return nil
            }
            let city = item.addressRepresentations?.cityWithContext
            let name = [item.name, item.address?.shortAddress, city]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            guard let name else { return nil }
            let address = [item.address?.shortAddress, city]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty && $0 != name }
            return Place(
                name: name, address: address, latitude: point.latitude, longitude: point.longitude, source: .search)
        }
    }
}

// MARK: Current location

/// Whether OpenJournal may read this iPhone's location while it is open.
enum LocationAccess: Sendable, Equatable { case notDetermined, allowed, denied }

enum LocationError: Error, Equatable { case denied, unavailable }

/// This iPhone's location, for "Current location". `DeviceLocation` is the real one; tests use fakes.
@MainActor
protocol CurrentLocating: AnyObject, Sendable {
    func access() -> LocationAccess
    /// Shows the While Using the App prompt when it was never answered. Only a tap on "Current location" calls it.
    func requestAccess() async -> LocationAccess
    /// One location fix. Throws without access or when there is no fix.
    func currentPoint() async throws -> GeoPoint
}

/// Core Location, asked only when the user taps "Current location": When In Use access, then one fix at about 100 m.
/// The point stays in memory and goes into the sealed entry only; nothing logs it.
@MainActor
final class DeviceLocation: NSObject, CurrentLocating, CLLocationManagerDelegate {
    private lazy var manager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        return manager
    }()
    private var accessWaiters: [CheckedContinuation<LocationAccess, Never>] = []
    private var pointWaiters: [CheckedContinuation<GeoPoint, Error>] = []

    func access() -> LocationAccess { Self.access(manager.authorizationStatus) }

    static func access(_ status: CLAuthorizationStatus) -> LocationAccess {
        switch status {
        case .notDetermined: .notDetermined
        case .authorizedWhenInUse, .authorizedAlways: .allowed
        default: .denied
        }
    }

    func requestAccess() async -> LocationAccess {
        guard access() == .notDetermined else { return access() }
        return await withCheckedContinuation { continuation in
            accessWaiters.append(continuation)
            if accessWaiters.count == 1 { manager.requestWhenInUseAuthorization() }
        }
    }

    func currentPoint() async throws -> GeoPoint {
        guard access() == .allowed else { throw LocationError.denied }
        return try await withCheckedThrowingContinuation { continuation in
            pointWaiters.append(continuation)
            if pointWaiters.count == 1 { manager.requestLocation() }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            let access = Self.access(status)
            guard access != .notDetermined else { return }
            let waiters = accessWaiters
            accessWaiters = []
            waiters.forEach { $0.resume(returning: access) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let point = GeoPoint(locations.last)
        MainActor.assumeIsolated { finish(point.map { .success($0) } ?? .failure(LocationError.unavailable)) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated { finish(.failure(LocationError.unavailable)) }
    }

    private func finish(_ result: Result<GeoPoint, Error>) {
        let waiters = pointWaiters
        pointWaiters = []
        waiters.forEach { $0.resume(with: result) }
    }
}

// MARK: Photo points

/// One Immich asset by id (its EXIF point and time). The media layer's endpoint is the real one.
protocol ImmichAssetLookup: Sendable {
    func asset(id: String) async throws -> ImmichAsset?
}

extension FailoverEndpoint: ImmichAssetLookup where Client == ImmichClient {
    func asset(id: String) async throws -> ImmichAsset? {
        try await perform { try await $0.asset(id: id) }
    }
}

/// Where and when a photo was taken.
struct PhotoPoint: Sendable, Equatable {
    var point: GeoPoint
    var time: Date
}

/// Reads where an entry's photos were taken: photos still on this iPhone from the library, Immich photos from
/// Immich's asset info (its EXIF). Points stay in memory.
struct PhotoPoints: Sendable {
    /// At most this many photos are asked about.
    static let maxPhotos = 24

    var library: LibraryPhotos?
    var immich: (any ImmichAssetLookup)?

    /// The points of `media`, oldest first. A photo without a point, or that cannot be read now, is left out.
    func points(of media: [MediaRef]) async -> [PhotoPoint] {
        let library = library
        let immich = immich
        let refs = Array(media.prefix(Self.maxPhotos))
        let found = await withTaskGroup(of: PhotoPoint?.self) { group in
            for ref in refs {
                group.addTask {
                    switch ref.link {
                    case .pending(let photo):
                        guard let asset = await library?.asset(localIdentifier: photo.localIdentifier),
                            let point = asset.location
                        else { return nil }
                        return PhotoPoint(point: point, time: asset.capturedAt)
                    case .immich(let id):
                        guard ImmichMedia.isAssetId(id), let asset = try? await immich?.asset(id: id),
                            let point = GeoPoint(latitude: asset.latitude, longitude: asset.longitude)
                        else { return nil }
                        return PhotoPoint(point: point, time: asset.fileCreatedAt)
                    }
                }
            }
            var points: [PhotoPoint] = []
            for await point in group { if let point { points.append(point) } }
            return points
        }
        return found.sorted { $0.time < $1.time }
    }
}

// MARK: Model

/// The Place sheet of the editor: search (Apple Maps), the current location (asked only on tap), and the places where
/// the entry's photos were taken. Nothing here logs place names or coordinates.
@MainActor @Observable
final class PlacePickerModel: Identifiable {
    enum Locating: Equatable { case idle, locating, denied, failed }

    /// How long "Current location" waits for a fix.
    static let locationTimeout: Duration = .seconds(15)

    var query = ""
    private(set) var results: [Place] = []
    private(set) var isSearching = false
    private(set) var searchFailed = false
    private(set) var photoPlaces: [PhotoPlace] = []
    private(set) var isFindingPhotoPlaces = false
    private(set) var locating: Locating = .idle
    /// The entry's places when the sheet opened.
    let chosen: [Place]

    @ObservationIgnored private let media: [MediaRef]
    @ObservationIgnored private let search: any PlaceSearching
    @ObservationIgnored private let location: any CurrentLocating
    @ObservationIgnored private let placeNames: PlaceNames?
    @ObservationIgnored private let photoPoints: PhotoPoints?
    /// The first photo's point: searches look near it first.
    @ObservationIgnored private var nearPoint: GeoPoint?

    init(
        media: [MediaRef], chosen: [Place], search: any PlaceSearching, location: any CurrentLocating,
        placeNames: PlaceNames?, photoPoints: PhotoPoints?
    ) {
        self.media = media
        self.chosen = chosen
        self.search = search
        self.location = location
        self.placeNames = placeNames
        self.photoPoints = photoPoints
    }

    var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    func isChosen(_ place: Place) -> Bool {
        chosen.contains { PhotoPlaces.nameKey($0.name) == PhotoPlaces.nameKey(place.name) }
    }

    /// The places of the entry's photos, named one at a time (`PlaceNames`), each shown as it comes.
    func loadPhotoPlaces() async {
        guard let photoPoints, !media.isEmpty else { return }
        isFindingPhotoPlaces = true
        defer { isFindingPhotoPlaces = false }
        let points = await photoPoints.points(of: media)
        guard !Task.isCancelled else { return }
        nearPoint = points.first?.point
        guard let placeNames else { return }
        let spots = PhotoPlaces.toLookUp(PhotoPlaces.spots(points.map { (point: $0.point, time: $0.time) }))
        var named: [(spot: PhotoPlaces.Spot, name: PlaceName)] = []
        for spot in spots {
            let found = await placeNames.lookUp(spot.point)
            guard !Task.isCancelled else { return }
            if case .named(let name) = found {
                named.append((spot, name))
                photoPlaces = PhotoPlaces.places(named)
            }
        }
    }

    /// Searches for the current query (the view waits for a pause in typing). An empty query clears the results.
    func runSearch() async {
        let query = trimmedQuery
        guard !query.isEmpty else {
            results = []
            searchFailed = false
            isSearching = false
            return
        }
        isSearching = true
        searchFailed = false
        do {
            let found = try await search.places(matching: query, near: nearPoint)
            guard !Task.isCancelled, query == trimmedQuery else { return }
            results = found
        } catch {
            guard !Task.isCancelled, query == trimmedQuery else { return }
            results = []
            searchFailed = true
        }
        isSearching = false
    }

    /// The place where this iPhone is now: asks for When In Use access the first time, then one fix and its name.
    /// Without a name (offline), the place is named by its coordinates. Nil without access or a fix.
    func currentPlace() async -> Place? {
        guard locating != .locating else { return nil }
        locating = .locating
        var access = location.access()
        if access == .notDetermined { access = await location.requestAccess() }
        guard access == .allowed else {
            locating = .denied
            return nil
        }
        let location = location
        let fix = Task { @MainActor in try? await location.currentPoint() }
        guard let point = await Deadline.value(of: fix, within: Self.locationTimeout) ?? nil else {
            locating = .failed
            return nil
        }
        var name: PlaceName?
        if let placeNames, case .named(let found) = await placeNames.lookUp(point) { name = found }
        locating = .idle
        return Place(
            name: name?.name ?? Self.coordinateName(point), address: name?.address, latitude: point.latitude,
            longitude: point.longitude, source: .current)
    }

    /// "23.5617° S, 46.6917° W".
    static func coordinateName(_ point: GeoPoint) -> String {
        func part(_ value: Double, _ positive: String, _ negative: String) -> String {
            String(format: "%.4f° %@", abs(value), value < 0 ? negative : positive)
        }
        return part(point.latitude, "N", "S") + ", " + part(point.longitude, "E", "W")
    }
}

// MARK: View

/// The Place sheet: search, "Current location", and "From this entry's photos". A tap adds the place and closes.
struct PlacePickerView: View {
    @State private var model: PlacePickerModel
    let onPick: (Place) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    init(model: PlacePickerModel, onPick: @escaping (Place) -> Void) {
        _model = State(initialValue: model)
        self.onPick = onPick
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    currentLocationRow
                }
                if !model.trimmedQuery.isEmpty {
                    Section("Results") { resultRows }
                }
                if !model.photoPlaces.isEmpty || model.isFindingPhotoPlaces {
                    Section("From this entry's photos") {
                        ForEach(model.photoPlaces) { photoPlace in
                            placeRow(photoPlace.place, detail: TodayPhotosView.placeDetail(photoPlace))
                        }
                        if model.isFindingPhotoPlaces {
                            HStack(spacing: 12) {
                                ProgressView()
                                Text("Finding places…").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .searchable(
                text: $model.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search places")
            .navigationTitle("Place")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier("placePickerClose")
                }
            }
            .task { await model.loadPhotoPlaces() }
            .task(id: model.trimmedQuery) {
                // Wait for a pause in typing.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                await model.runSearch()
            }
        }
        .presentationDetents([.large])
        .accessibilityIdentifier("placePicker")
    }

    @ViewBuilder private var currentLocationRow: some View {
        Button {
            Task {
                if let place = await model.currentPlace() { pick(place) }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "location.fill")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28)
                Text("Current location")
                    .foregroundStyle(Color.primary)
                Spacer()
                if model.locating == .locating { ProgressView() }
            }
            .contentShape(.rect)
        }
        .accessibilityIdentifier("currentLocationButton")
        switch model.locating {
        case .denied:
            VStack(alignment: .leading, spacing: 4) {
                Text("OpenJournal cannot use your location. You can allow it in Settings.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .font(.footnote.weight(.semibold))
            }
        case .failed:
            Text("Your location could not be found. Try again, or search for the place.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .idle, .locating:
            EmptyView()
        }
    }

    @ViewBuilder private var resultRows: some View {
        if model.isSearching && model.results.isEmpty {
            HStack(spacing: 12) {
                ProgressView()
                Text("Searching…").foregroundStyle(.secondary)
            }
        } else if model.searchFailed {
            Text("Places cannot be searched now. Check the connection and try again.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else if model.results.isEmpty {
            Text("No places found.")
                .foregroundStyle(.secondary)
        } else {
            ForEach(Array(model.results.enumerated()), id: \.offset) { _, place in
                placeRow(place, detail: place.address)
            }
        }
    }

    private func placeRow(_ place: Place, detail: String?) -> some View {
        let chosen = model.isChosen(place)
        return Button { pick(place) } label: {
            HStack(spacing: 12) {
                Image(systemName: "mappin")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(chosen ? Color.white : Color.accentColor)
                    .frame(width: 28, height: 28)
                    .background(chosen ? Color.accentColor : Color(.tertiarySystemFill), in: .circle)
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name)
                        .foregroundStyle(Color.primary)
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                    }
                }
                Spacer(minLength: 0)
                if chosen {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(.rect)
        }
        .disabled(chosen)
        .accessibilityLabel(chosen ? "\(place.name), added" : "Add \(place.name)")
        .accessibilityValue(detail ?? "")
    }

    private func pick(_ place: Place) {
        onPick(place)
        dismiss()
    }
}
