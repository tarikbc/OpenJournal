import MapKit
import OpenJournalCore
import SwiftUI
import UIKit

/// One pin on the Places map. The pin's name and point stay in memory. (`OpenJournalCore.MapPin`: SwiftUI's MapKit has
/// a `MapPin` too.)
final class EntryPinAnnotation: NSObject, MKAnnotation {
    let pin: OpenJournalCore.MapPin
    let coordinate: CLLocationCoordinate2D
    let title: String?

    init(pin: OpenJournalCore.MapPin) {
        self.pin = pin
        coordinate = CLLocationCoordinate2D(latitude: pin.point.latitude, longitude: pin.point.longitude)
        title = pin.name ?? EntryMapContent.photoTitle
    }
}

/// The Places page's map: a marker per pin (a place, or a spot where photos were taken), grouped by MapKit when they
/// are close; a group shows how many pins it holds. A tap on a pin or a group gives its entries to `select`.
///
/// The map changes only the pins that changed (`diff`): a pin whose entry was edited, or whose photo spot moved, is
/// removed and added again; the others stay. It frames the first pins it gets, or the focus, once.
struct PlacesMapView: UIViewRepresentable {
    let pins: [OpenJournalCore.MapPin]
    let focus: GeoPoint?
    let select: ([UUID]) -> Void

    /// VoiceOver's hints: what a tap on a pin or a group does.
    static let pinHint = "Shows its entries."
    static let groupHint = "Shows their entries."

    /// VoiceOver's name for a group of pins: "3 places", "2 photo locations", "2 places and 1 photo location".
    static func groupLabel(_ kinds: [MapPinKind]) -> String {
        let places = kinds.count { $0 == .place }
        let photos = kinds.count { $0 == .photo }
        let parts = [
            places > 0 ? (places == 1 ? "1 place" : "\(places) places") : nil,
            photos > 0 ? (photos == 1 ? "1 photo location" : "\(photos) photo locations") : nil,
        ]
        return parts.compactMap { $0 }.joined(separator: " and ")
    }

    static let pinReuseIdentifier = "placePin"
    static let clusteringIdentifier = "entry"

    /// What to add and what to remove so the map shows `pins`, from `shown` (the pins on the map by id). A pin is kept
    /// only when the shown pin with its id is equal in full (name, point, kind, photos); else the old one goes and the
    /// new one comes.
    static func diff(
        shown: [String: OpenJournalCore.MapPin], pins: [OpenJournalCore.MapPin]
    ) -> (add: [OpenJournalCore.MapPin], remove: Set<String>) {
        var add: [OpenJournalCore.MapPin] = []
        var remove: Set<String> = []
        var wanted: Set<String> = []
        for pin in pins {
            wanted.insert(pin.id)
            guard let old = shown[pin.id] else {
                add.append(pin)
                continue
            }
            if old != pin {
                remove.insert(pin.id)
                add.append(pin)
            }
        }
        for id in shown.keys where !wanted.contains(id) {
            remove.insert(id)
        }
        return (add, remove)
    }

    /// The entries of these pins, each once, in pin order.
    static func entryIDs(of pins: [OpenJournalCore.MapPin]) -> [UUID] {
        var seen: Set<UUID> = []
        return pins.map(\.entryID).filter { seen.insert($0).inserted }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(select: select)
    }

    func makeUIView(context: Context) -> FramingMapView {
        let map = FramingMapView()
        let configuration = MKStandardMapConfiguration(emphasisStyle: .muted)
        configuration.pointOfInterestFilter = .excludingAll
        map.preferredConfiguration = configuration
        map.pointOfInterestFilter = .excludingAll
        map.showsUserLocation = false
        map.delegate = context.coordinator
        map.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: Self.pinReuseIdentifier)
        map.register(
            MKMarkerAnnotationView.self,
            forAnnotationViewWithReuseIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier)
        map.accessibilityIdentifier = "placesMap"
        map.didLayout = { [weak map, coordinator = context.coordinator] in
            guard let map else { return }
            coordinator.frameIfNeeded(map)
        }
        return map
    }

    func updateUIView(_ map: FramingMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.select = select
        coordinator.focus = focus
        let change = Self.diff(shown: coordinator.annotations.mapValues(\.pin), pins: pins)
        if !change.remove.isEmpty {
            let gone = change.remove.compactMap { coordinator.annotations.removeValue(forKey: $0) }
            map.removeAnnotations(gone)
        }
        if !change.add.isEmpty {
            let new = change.add.map(EntryPinAnnotation.init)
            for annotation in new { coordinator.annotations[annotation.pin.id] = annotation }
            map.addAnnotations(new)
        }
        coordinator.frameIfNeeded(map)
    }

    static func dismantleUIView(_ map: FramingMapView, coordinator: Coordinator) {
        map.didLayout = nil
        map.delegate = nil
        map.removeAnnotations(map.annotations)
        coordinator.annotations = [:]
    }

    /// An `MKMapView` that says when it was laid out: the first framing waits for a size.
    final class FramingMapView: MKMapView {
        var didLayout: (() -> Void)?

        override func layoutSubviews() {
            super.layoutSubviews()
            didLayout?()
        }
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var select: ([UUID]) -> Void
        var focus: GeoPoint?
        /// The pins on the map, by id.
        var annotations: [String: EntryPinAnnotation] = [:]
        /// The map was framed (on the focus or on the first pins): it never moves by itself again.
        private var isFramed = false

        init(select: @escaping ([UUID]) -> Void) {
            self.select = select
        }

        /// Frames the map once it has a size: a region of `PlacesModel.focusMeters` around the focus, or else every
        /// pin of the first set that has any. The pins get room around them (`EntryMapView.region(for:)`), so none sits
        /// at the screen's edge or under the chips and the panel; pins on both sides of the 180° meridian go to
        /// `showAnnotations`.
        func frameIfNeeded(_ map: MKMapView) {
            guard !isFramed, !map.bounds.isEmpty else { return }
            if let focus {
                map.setRegion(
                    MKCoordinateRegion(
                        center: CLLocationCoordinate2D(latitude: focus.latitude, longitude: focus.longitude),
                        latitudinalMeters: PlacesModel.focusMeters, longitudinalMeters: PlacesModel.focusMeters),
                    animated: false)
                isFramed = true
            } else if !annotations.isEmpty {
                if let region = EntryMapView.region(for: annotations.values.map(\.pin.point)) {
                    map.setRegion(region, animated: false)
                } else {
                    map.showAnnotations(Array(annotations.values), animated: false)
                }
                isFramed = true
            }
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
            let accent = UIColor(named: "AccentColor") ?? .systemIndigo
            if let cluster = annotation as? MKClusterAnnotation {
                let view = mapView.dequeueReusableAnnotationView(
                    withIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier, for: cluster)
                if let marker = view as? MKMarkerAnnotationView {
                    let count = cluster.memberAnnotations.count
                    marker.markerTintColor = accent
                    marker.glyphImage = nil
                    marker.glyphText = String(count)
                    marker.clusteringIdentifier = nil
                    marker.accessibilityIdentifier = "placeCluster"
                    marker.accessibilityLabel = PlacesMapView.groupLabel(
                        cluster.memberAnnotations.compactMap { ($0 as? EntryPinAnnotation)?.pin.kind })
                    marker.accessibilityHint = PlacesMapView.groupHint
                }
                return view
            }
            guard let pin = annotation as? EntryPinAnnotation else { return nil }
            let view = mapView.dequeueReusableAnnotationView(
                withIdentifier: PlacesMapView.pinReuseIdentifier, for: pin)
            if let marker = view as? MKMarkerAnnotationView {
                marker.clusteringIdentifier = PlacesMapView.clusteringIdentifier
                marker.markerTintColor = accent
                marker.glyphText = nil
                marker.glyphImage = UIImage(systemName: pin.pin.kind == .place ? "mappin" : "photo")
                marker.accessibilityIdentifier = "placePin"
                marker.accessibilityLabel = pin.title
                marker.accessibilityHint = PlacesMapView.pinHint
            }
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect annotation: any MKAnnotation) {
            let members: [MKAnnotation]
            if let cluster = annotation as? MKClusterAnnotation {
                members = cluster.memberAnnotations
            } else {
                members = [annotation]
            }
            let pins = members.compactMap { ($0 as? EntryPinAnnotation)?.pin }
            mapView.deselectAnnotation(annotation, animated: false)
            guard !pins.isEmpty else { return }
            select(PlacesMapView.entryIDs(of: pins))
        }
    }
}
