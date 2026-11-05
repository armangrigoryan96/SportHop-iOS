import SwiftUI

@main
struct SportHopApp: App {
    @State private var session: AuthSession
    @State private var gate: ProtectedActionGate
    @State private var network = NetworkMonitor()
    @State private var configStore = ConfigStore(service: AppEnvironment.current.makeConfigService())
    @AppStorage(AppLanguage.storageKey) private var language: AppLanguage = .system

    init() {
        let session = AuthSession()
        _session = State(initialValue: session)
        _gate = State(initialValue: ProtectedActionGate(session: session))
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(session)
                .environment(gate)
                .environment(network)
                .environment(configStore)
                .environment(\.locale, language.locale())
                .task { await configStore.load() }
        }
    }
}
