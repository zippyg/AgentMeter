import AppKit
import CodexBarCore
import Foundation
import Testing
@testable import AgentMeter

@MainActor
@Suite(.serialized)
struct MenuBarCountdownRefreshTests {
    @Test
    func `countdown refresh delay follows the next displayed minute boundary`() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let delay = StatusItemController.menuBarCountdownRefreshDelay(
            resetDates: [
                now.addingTimeInterval(2 * 3600 + 15 * 60 + 30),
                now.addingTimeInterval(45),
            ],
            now: now)

        #expect(abs((delay ?? 0) - 30.05) < 0.001)
    }

    @Test
    func `countdown refresh ignores elapsed reset dates`() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let delay = StatusItemController.menuBarCountdownRefreshDelay(
            resetDates: [now.addingTimeInterval(-1)],
            now: now)

        #expect(delay == nil)
    }

    @Test
    func `status item schedules countdown refresh only for countdown reset dates`() {
        let settings = SettingsStore(
            configStore: testConfigStore(suiteName: "MenuBarCountdownRefreshTests-scheduling"),
            zaiTokenStore: NoopZaiTokenStore(),
            syntheticTokenStore: NoopSyntheticTokenStore())
        settings.statusChecksEnabled = false
        settings.refreshFrequency = .manual
        settings.menuBarShowsBrandIconWithPercent = true
        settings.menuBarDisplayMode = .resetTime
        settings.resetTimesShowAbsolute = false
        if let metadata = ProviderRegistry.shared.metadata[.codex] {
            settings.setProviderEnabled(provider: .codex, metadata: metadata, enabled: true)
        }

        let fetcher = UsageFetcher()
        let store = UsageStore(
            fetcher: fetcher,
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings)
        store._setSnapshotForTesting(
            UsageSnapshot(
                primary: RateWindow(
                    usedPercent: 42,
                    windowMinutes: 300,
                    resetsAt: Date().addingTimeInterval(90),
                    resetDescription: nil),
                secondary: nil,
                updatedAt: Date()),
            provider: .codex)

        let controller = StatusItemController(
            store: store,
            settings: settings,
            account: fetcher.loadAccountInfo(),
            updater: DisabledUpdaterController(),
            preferencesSelection: PreferencesSelection(),
            statusBar: .system)
        defer { controller.releaseStatusItemsForTesting() }

        #expect(controller._test_isMenuBarCountdownRefreshScheduled())

        settings.resetTimesShowAbsolute = true
        controller.updateIcons()
        #expect(!controller._test_isMenuBarCountdownRefreshScheduled())

        settings.resetTimesShowAbsolute = false
        store._setSnapshotForTesting(nil, provider: .codex)
        controller.updateIcons()
        #expect(!controller._test_isMenuBarCountdownRefreshScheduled())

        store._setSnapshotForTesting(
            UsageSnapshot(
                primary: RateWindow(
                    usedPercent: 42,
                    windowMinutes: 300,
                    resetsAt: Date().addingTimeInterval(90),
                    resetDescription: nil),
                secondary: nil,
                updatedAt: Date()),
            provider: .codex)
        controller.updateIcons()
        #expect(controller._test_isMenuBarCountdownRefreshScheduled())

        controller.prepareForAppShutdown()
        #expect(!controller._test_isMenuBarCountdownRefreshScheduled())
    }

    @Test
    func `closed pool refresh sleeps up to ceiling when no reset or credit boundary is near`() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let farAccount = UsagePoolForecast.Account(
            id: "claude:cswap:1",
            displayName: "Work-1",
            weekly: RateWindow(usedPercent: 40, windowMinutes: 10080, resetsAt: now.addingTimeInterval(48 * 3600), resetDescription: nil),
            session: RateWindow(usedPercent: 10, windowMinutes: 300, resetsAt: now.addingTimeInterval(3 * 3600), resetDescription: nil),
            measuredAt: now)
        let idleDelay = StatusItemController.closedUsagePoolRefreshDelay(
            accounts: [farAccount], resetCredits: nil, now: now)
        #expect(idleDelay == StatusItemController.closedPoolRefreshCeiling)

        let soonAccount = UsagePoolForecast.Account(
            id: "claude:cswap:1",
            displayName: "Work-1",
            weekly: RateWindow(usedPercent: 40, windowMinutes: 10080, resetsAt: now.addingTimeInterval(48 * 3600), resetDescription: nil),
            session: RateWindow(usedPercent: 100, windowMinutes: 300, resetsAt: now.addingTimeInterval(42), resetDescription: nil),
            measuredAt: now)
        let resetDelay = StatusItemController.closedUsagePoolRefreshDelay(
            accounts: [soonAccount], resetCredits: nil, now: now)
        #expect(abs(resetDelay - 42.05) < 0.001)

        // Credit hitting its 24h warning threshold in 120s wakes up on time.
        let expiry = now.addingTimeInterval(86400 + 120)
        let iso = ISO8601DateFormatter().string(from: expiry)
        let credits = try JSONDecoder().decode(
            CodexResetCredits.self,
            from: Data(#"{"available_count":1,"credits":[{"id":"c1","status":"available","expires_at":"\#(iso)"}]}"#.utf8))
        let creditDelay = StatusItemController.closedUsagePoolRefreshDelay(
            accounts: [farAccount], resetCredits: credits, now: now)
        #expect(abs(creditDelay - 120.05) < 0.01)
    }
}
