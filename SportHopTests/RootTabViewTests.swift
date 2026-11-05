@testable import SportHop
import Testing

struct RootTabViewTests {
    @Test func appHasFourTabs() {
        #expect(AppTab.allCases == [.discover, .myEvents, .chat, .profile])
    }
}
