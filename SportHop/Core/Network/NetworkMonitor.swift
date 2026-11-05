import Network
import Observation

/// Publishes whether the device currently has a usable network path.
@MainActor
@Observable
final class NetworkMonitor {
    private(set) var isOnline = true

    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.isOnline = online }
        }
        monitor.start(queue: DispatchQueue(label: "NetworkMonitor"))
    }

    /// For previews and tests.
    init(isOnline: Bool) {
        self.isOnline = isOnline
    }

    deinit {
        monitor.cancel()
    }
}
