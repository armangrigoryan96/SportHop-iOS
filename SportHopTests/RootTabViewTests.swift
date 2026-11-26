@testable import SportHop
import Testing

struct RootTabViewTests {
    @Test func appHasThreeTabs() {
        #expect(AppTab.allCases == [.discover, .myEvents, .chat])
    }
}
