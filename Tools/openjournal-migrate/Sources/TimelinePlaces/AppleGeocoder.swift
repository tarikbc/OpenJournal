import CoreLocation
import Foundation
import MapKit

/// Apple's reverse geocoding on the Mac. The point goes to Apple's maps service only; never to the
/// OpenJournal server or Immich. macOS 26 and later: `MKReverseGeocodingRequest` with the app's
/// `MapKitPlaceNaming` rule; before: `CLGeocoder`. Prints and logs nothing.
public struct AppleGeocoder: PlaceGeocoding {
    public init() {}

    public func name(at position: GeoPosition) async throws -> PlaceName? {
        let location = CLLocation(latitude: position.latitude, longitude: position.longitude)
        do {
            if #available(macOS 26, *) {
                return try await Self.mapKitName(at: location)
            }
            return try await Self.coreLocationName(at: location)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if Self.isNoResult(error) { return nil }
            throw error
        }
    }

    /// "Apple has no name there": `CLError.geocodeFoundNoResult` or `MKError.placemarkNotFound`,
    /// also when another error wraps one of them as its `NSUnderlyingErrorKey` (one level).
    static func isNoResult(_ error: any Error) -> Bool {
        let error = error as NSError
        if isNoResultCode(error) { return true }
        guard let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
        return isNoResultCode(underlying)
    }

    private static func isNoResultCode(_ error: NSError) -> Bool {
        switch error.domain {
        case kCLErrorDomain: return error.code == CLError.Code.geocodeFoundNoResult.rawValue
        case MKErrorDomain: return error.code == Int(MKError.Code.placemarkNotFound.rawValue)
        default: return false
        }
    }

    /// The app's rule (`MapKitPlaceNaming`): name = the first non-empty of the item name, the city
    /// name, the city with context; address = the first non-empty of the short address, the city
    /// with context, that is not the name.
    @available(macOS 26, *)
    @MainActor private static func mapKitName(at location: CLLocation) async throws -> PlaceName? {
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        guard let item = try await request.mapItems.first else { return nil }
        let city = item.addressRepresentations?.cityWithContext
        let name = [item.name, item.addressRepresentations?.cityName, city]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let name else { return nil }
        let address = [item.address?.shortAddress, city]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0 != name }
        return PlaceName(name: name, address: address)
    }

    /// Before macOS 26: name = the first non-empty of the placemark name and the locality;
    /// address = the sub-locality and the locality joined with ", ", when not empty and not the name.
    private static func coreLocationName(at location: CLLocation) async throws -> PlaceName? {
        guard let placemark = try await CLGeocoder().reverseGeocodeLocation(location).first else {
            return nil
        }
        let name = [placemark.name, placemark.locality]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let name else { return nil }
        let address = [placemark.subLocality, placemark.locality]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        return PlaceName(name: name, address: address.isEmpty || address == name ? nil : address)
    }
}
