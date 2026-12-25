import SwiftUI
import Testing
@testable import AgentMeter

/// Pins the behaviour of the hand-written EnvironmentKey entries that replaced `@Entry`
/// (which needs Xcode's SwiftUIMacros plugin and broke Command Line Tools builds).
@MainActor
struct MenuHighlightEnvironmentTests {
    @Test func `menu item highlight defaults to false and round-trips`() {
        var values = EnvironmentValues()
        #expect(values.menuItemHighlighted == false)

        values.menuItemHighlighted = true
        #expect(values.menuItemHighlighted == true)
    }

    @Test func `menu card refresh monitor defaults to nil`() {
        let values = EnvironmentValues()
        #expect(values.menuCardRefreshMonitor == nil)
    }
}
