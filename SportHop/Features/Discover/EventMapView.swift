import MapKit
import SwiftUI

/// Apple Maps with one marker per event; nearby markers merge into numbered clusters when
/// zoomed out. Reports user pans so Discover can offer "Search this area".
struct EventMapView: UIViewRepresentable {
    let events: [EventSummary]
    let selectedID: String?
    let cityCenter: CLLocationCoordinate2D
    /// Changes when the map should jump back to the city.
    let recenterToken: Int
    let showsUserLocation: Bool
    let onSelect: (String?) -> Void
    let onUserMovedMap: (MapBounds) -> Void
    let onLoadFailure: () -> Void

    static let citySpan = MKCoordinateSpan(latitudeDelta: 0.14, longitudeDelta: 0.14)

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.pointOfInterestFilter = .excludingAll
        map.showsCompass = false
        map.register(EventMarkerView.self, forAnnotationViewWithReuseIdentifier: MKMapViewDefaultAnnotationViewReuseIdentifier)
        map.register(EventClusterView.self, forAnnotationViewWithReuseIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier)
        context.coordinator.recenter(map)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        map.showsUserLocation = showsUserLocation
        if coordinator.recenterToken != recenterToken {
            coordinator.recenter(map)
        }
        coordinator.sync(events, on: map)
        coordinator.syncSelection(selectedID, on: map)
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: EventMapView
        var recenterToken: Int
        private var annotations: [String: EventAnnotation] = [:]
        private var isMovingProgrammatically = false

        init(_ parent: EventMapView) {
            self.parent = parent
            recenterToken = parent.recenterToken
        }

        func recenter(_ map: MKMapView) {
            recenterToken = parent.recenterToken
            isMovingProgrammatically = true
            map.setRegion(MKCoordinateRegion(center: parent.cityCenter, span: EventMapView.citySpan), animated: map.window != nil)
        }

        func sync(_ events: [EventSummary], on map: MKMapView) {
            let ids = Set(events.map(\.id))
            let stale = annotations.filter { !ids.contains($0.key) }
            map.removeAnnotations(Array(stale.values))
            stale.keys.forEach { annotations[$0] = nil }
            let added = events.filter { annotations[$0.id] == nil }.map(EventAnnotation.init)
            added.forEach { annotations[$0.eventID] = $0 }
            map.addAnnotations(added)
        }

        func syncSelection(_ id: String?, on map: MKMapView) {
            let selected = map.selectedAnnotations.compactMap { $0 as? EventAnnotation }.first
            guard selected?.eventID != id else { return }
            if let id, let annotation = annotations[id] {
                map.selectAnnotation(annotation, animated: true)
            } else if let selected {
                map.deselectAnnotation(selected, animated: true)
            }
        }

        func mapView(_ mapView: MKMapView, didSelect annotation: MKAnnotation) {
            if let cluster = annotation as? MKClusterAnnotation {
                mapView.deselectAnnotation(cluster, animated: false)
                mapView.showAnnotations(cluster.memberAnnotations, animated: true)
            } else if let event = annotation as? EventAnnotation {
                parent.onSelect(event.eventID)
            }
        }

        func mapView(_ mapView: MKMapView, didDeselect annotation: MKAnnotation) {
            guard annotation is EventAnnotation, mapView.selectedAnnotations.isEmpty else { return }
            parent.onSelect(nil)
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            defer { isMovingProgrammatically = false }
            guard !isMovingProgrammatically else { return }
            let region = mapView.region
            parent.onUserMovedMap(MapBounds(
                centerLat: region.center.latitude, centerLng: region.center.longitude,
                latSpan: region.span.latitudeDelta, lngSpan: region.span.longitudeDelta))
        }

        func mapViewDidFailLoadingMap(_ mapView: MKMapView, withError error: Error) {
            parent.onLoadFailure()
        }
    }
}

final class EventAnnotation: NSObject, MKAnnotation {
    let eventID: String
    let sportID: String
    let coordinate: CLLocationCoordinate2D
    let title: String?

    init(_ event: EventSummary) {
        eventID = event.id
        sportID = event.sportID
        coordinate = event.location.coordinate
        title = event.title
    }
}

/// Primary-blue pin with the sport's symbol, as in the Discover reference.
final class EventMarkerView: MKMarkerAnnotationView {
    override var annotation: MKAnnotation? {
        didSet {
            clusteringIdentifier = "event"
            markerTintColor = UIColor(Theme.Colors.primary)
            glyphTintColor = UIColor(Theme.Colors.onPrimary)
            titleVisibility = .hidden
            if let event = annotation as? EventAnnotation {
                glyphImage = UIImage(systemName: SportSymbol.name(for: event.sportID))
            }
        }
    }
}

final class EventClusterView: MKMarkerAnnotationView {
    override var annotation: MKAnnotation? {
        didSet {
            markerTintColor = UIColor(Theme.Colors.primary)
            glyphTintColor = UIColor(Theme.Colors.onPrimary)
            titleVisibility = .hidden
            subtitleVisibility = .hidden
            displayPriority = .defaultHigh
        }
    }
}
