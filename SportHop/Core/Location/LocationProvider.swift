import CoreLocation

/// One-time current location for "Near me". Permission is asked only when the user picks a
/// distance; the coordinate is used for that search and never stored or sent anywhere else.
@MainActor
protocol LocationProvider: AnyObject {
    var isAuthorized: Bool { get }
    /// Asks for permission if needed, then returns one fix.
    func currentLocation() async throws -> CLLocationCoordinate2D
}

enum LocationFailure: Error, Equatable {
    case denied
    case unavailable
}

@MainActor
final class DeviceLocationProvider: NSObject, LocationProvider, @preconcurrency CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var authorizationWaiters: [CheckedContinuation<Void, Never>] = []
    private var locationWaiters: [CheckedContinuation<CLLocationCoordinate2D, Error>] = []

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    var isAuthorized: Bool {
        [.authorizedWhenInUse, .authorizedAlways].contains(manager.authorizationStatus)
    }

    func currentLocation() async throws -> CLLocationCoordinate2D {
        if manager.authorizationStatus == .notDetermined {
            await withCheckedContinuation { continuation in
                authorizationWaiters.append(continuation)
                manager.requestWhenInUseAuthorization()
            }
        }
        guard isAuthorized else { throw LocationFailure.denied }
        return try await withCheckedThrowingContinuation { continuation in
            locationWaiters.append(continuation)
            manager.requestLocation()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager.authorizationStatus != .notDetermined else { return }
        let waiters = authorizationWaiters
        authorizationWaiters = []
        waiters.forEach { $0.resume() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let coordinate = locations.last?.coordinate else { return }
        let waiters = locationWaiters
        locationWaiters = []
        waiters.forEach { $0.resume(returning: coordinate) }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let denied = (error as? CLError)?.code == .denied
        let waiters = locationWaiters
        locationWaiters = []
        waiters.forEach { $0.resume(throwing: denied ? LocationFailure.denied : LocationFailure.unavailable) }
    }
}
