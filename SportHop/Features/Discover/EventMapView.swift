import MapKit
import SwiftUI

/// A spot the map should move to; a new `id` moves it again, even to the same place.
struct MapFocus: Equatable {
    let id: Int
    let coordinate: CLLocationCoordinate2D

    static func == (lhs: MapFocus, rhs: MapFocus) -> Bool { lhs.id == rhs.id }
}

/// Apple Maps with one bubble per event; nearby bubbles merge into numbered clusters when
/// zoomed out. Reports user pans so Discover can offer "Search this area".
struct EventMapView: UIViewRepresentable {
    let events: [EventSummary]
    let selectedID: String?
    /// First member photo per event ID, shown on the bubble (signed-in members only).
    let avatars: [String: UIImage]
    let cityCenter: CLLocationCoordinate2D
    /// Changes when the map should jump back to the city.
    let recenterToken: Int
    let userFocus: MapFocus?
    let showsUserLocation: Bool
    let onSelect: (String?) -> Void
    let onUserMovedMap: (MapBounds) -> Void
    let onLoadFailure: () -> Void

    static let citySpan = MKCoordinateSpan(latitudeDelta: 0.14, longitudeDelta: 0.14)
    static let userSpan = MKCoordinateSpan(latitudeDelta: 0.03, longitudeDelta: 0.03)

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.pointOfInterestFilter = .excludingAll
        map.showsCompass = false
        // Keeps the Apple Maps logo and legal link above Discover's floating bottom buttons.
        map.layoutMargins = UIEdgeInsets(top: 0, left: 8, bottom: 72, right: 8)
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
        if coordinator.userFocusID != userFocus?.id, let userFocus {
            coordinator.userFocusID = userFocus.id
            // Counts as the user's own move, so "Search this area" can follow.
            map.setRegion(MKCoordinateRegion(center: userFocus.coordinate, span: EventMapView.userSpan), animated: true)
        }
        coordinator.sync(events, on: map)
        coordinator.syncAvatars(on: map)
        coordinator.syncSelection(selectedID, on: map)
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: EventMapView
        var recenterToken: Int
        var userFocusID: Int?
        private var annotations: [String: EventAnnotation] = [:]
        private var isMovingProgrammatically = false

        init(_ parent: EventMapView) {
            self.parent = parent
            recenterToken = parent.recenterToken
            userFocusID = parent.userFocus?.id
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

        func syncAvatars(on map: MKMapView) {
            for (id, annotation) in annotations {
                (map.view(for: annotation) as? EventMarkerView)?.avatar = parent.avatars[id]
            }
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            switch annotation {
            case let event as EventAnnotation:
                let view = mapView.dequeueReusableAnnotationView(
                    withIdentifier: MKMapViewDefaultAnnotationViewReuseIdentifier, for: event)
                (view as? EventMarkerView)?.avatar = parent.avatars[event.eventID]
                return view
            case let cluster as MKClusterAnnotation:
                return mapView.dequeueReusableAnnotationView(
                    withIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier, for: cluster)
            default:
                return nil
            }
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
                keepAboveCard(event.coordinate, on: mapView)
            }
        }

        /// The game card covers the lower half of the map; slide a pin there up into view.
        private func keepAboveCard(_ coordinate: CLLocationCoordinate2D, on map: MKMapView) {
            let point = map.convert(coordinate, toPointTo: map)
            let target = map.bounds.height * 0.35
            guard point.y > map.bounds.height * 0.45 else { return }
            let center = CGPoint(x: map.bounds.midX, y: map.bounds.midY + point.y - target)
            isMovingProgrammatically = true
            map.setCenter(map.convert(center, toCoordinateFrom: map), animated: true)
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

/// Round bubble with the sport's symbol; blue when selected. A member photo sits on its edge
/// when the caller can see who's going.
final class EventMarkerView: MKAnnotationView {
    private static let size: CGFloat = 46
    private static let avatarSize: CGFloat = 24

    private let bubble = UIView()
    private let icon = UIImageView()
    private let avatarView = UIImageView()

    var avatar: UIImage? {
        didSet {
            avatarView.image = avatar
            avatarView.isHidden = avatar == nil
        }
    }

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        let size = Self.size
        frame = CGRect(x: 0, y: 0, width: size, height: size)
        collisionMode = .circle
        displayPriority = .defaultHigh
        bubble.frame = bounds
        bubble.layer.cornerRadius = size / 2
        bubble.layer.shadowColor = UIColor.black.cgColor
        bubble.layer.shadowOpacity = 0.2
        bubble.layer.shadowRadius = 4
        bubble.layer.shadowOffset = CGSize(width: 0, height: 2)
        icon.frame = bounds.insetBy(dx: 11, dy: 11)
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(weight: .semibold)
        let avatarSize = Self.avatarSize
        avatarView.frame = CGRect(x: size - avatarSize + 6, y: size - avatarSize + 4, width: avatarSize, height: avatarSize)
        avatarView.layer.cornerRadius = avatarSize / 2
        avatarView.layer.borderWidth = 2
        avatarView.clipsToBounds = true
        avatarView.contentMode = .scaleAspectFill
        avatarView.isHidden = true
        bubble.addSubview(icon)
        addSubview(bubble)
        addSubview(avatarView)
        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: EventMarkerView, _) in
            view.updateColors()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var annotation: MKAnnotation? {
        didSet {
            clusteringIdentifier = "event"
            if let event = annotation as? EventAnnotation {
                icon.image = UIImage(systemName: SportSymbol.name(for: event.sportID))
            }
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        avatar = nil
    }

    override func setSelected(_ selected: Bool, animated: Bool) {
        super.setSelected(selected, animated: animated)
        UIView.animate(withDuration: animated ? 0.2 : 0) {
            self.updateColors()
            self.transform = selected ? CGAffineTransform(scaleX: 1.2, y: 1.2) : .identity
        }
    }

    private func updateColors() {
        bubble.backgroundColor = UIColor(isSelected ? Theme.Colors.primary : Theme.Colors.background)
        icon.tintColor = UIColor(isSelected ? Theme.Colors.onPrimary : Theme.Colors.primary)
        avatarView.layer.borderColor = UIColor(Theme.Colors.background).resolvedColor(with: traitCollection).cgColor
    }
}

/// Blue bubble with the number of events it holds.
final class EventClusterView: MKAnnotationView {
    private static let size: CGFloat = 46
    private let label = UILabel()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        let size = Self.size
        frame = CGRect(x: 0, y: 0, width: size, height: size)
        collisionMode = .circle
        displayPriority = .defaultHigh
        layer.cornerRadius = size / 2
        layer.borderWidth = 3
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.2
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 2)
        label.frame = bounds
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 17, weight: .bold)
        label.adjustsFontSizeToFitWidth = true
        addSubview(label)
        updateColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: EventClusterView, _) in
            view.updateColors()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var annotation: MKAnnotation? {
        didSet {
            let count = (annotation as? MKClusterAnnotation)?.memberAnnotations.count ?? 0
            label.text = count.formatted()
        }
    }

    private func updateColors() {
        backgroundColor = UIColor(Theme.Colors.primary)
        label.textColor = UIColor(Theme.Colors.onPrimary)
        layer.borderColor = UIColor(Theme.Colors.background).resolvedColor(with: traitCollection).cgColor
    }
}
