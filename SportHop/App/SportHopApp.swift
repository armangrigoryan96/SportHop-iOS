import SwiftUI

@main
struct SportHopApp: App {
    @State private var session: AuthSession
    @State private var gate: ProtectedActionGate
    @State private var network = NetworkMonitor()
    @State private var configStore = ConfigStore(service: AppEnvironment.current.makeConfigService())
    @State private var analytics = Analytics(sink: AppEnvironment.current.makeAnalyticsSink())
    @Environment(\.scenePhase) private var scenePhase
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
                .environment(analytics)
                .environment(\.locale, language.locale())
                .task {
                    analytics.track(.appOpened)
                    await configStore.load()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                Task { await analytics.flush() }
            }
        }
    }
}
