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

    @Test
    func `closed pool refresh catches midnight rollover and refreshes on wake clock and timezone changes`() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let nearMidnight = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 10, hour: 23, minute: 58, second: 0)))
        let farAccount = UsagePoolForecast.Account(
            id: "claude:cswap:1",
            displayName: "Work-1",
            weekly: RateWindow(usedPercent: 40, windowMinutes: 10080, resetsAt: nearMidnight.addingTimeInterval(48 * 3600), resetDescription: nil),
            session: RateWindow(usedPercent: 10, windowMinutes: 300, resetsAt: nearMidnight.addingTimeInterval(3 * 3600), resetDescription: nil),
            measuredAt: nearMidnight)

        let midnightDelay = StatusItemController.closedUsagePoolRefreshDelay(
            accounts: [farAccount], resetCredits: nil, now: nearMidnight, calendar: calendar)
        #expect(abs(midnightDelay - 120.05) < 1.0)

        // Inactive Codex seat credit and Claude grant 24h alert thresholds both wake on time.
        let midday = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 10, hour: 12, minute: 0, second: 0)))
        let inactiveCodexExpiry = midday.addingTimeInterval(86400 + 180)
        let inactiveCodexISO = ISO8601DateFormatter().string(from: inactiveCodexExpiry)
        let inactiveCodexCredits = try JSONDecoder().decode(
            CodexResetCredits.self,
            from: Data(#"{"available_count":1,"credits":[{"id":"inactive-c1","status":"available","expires_at":"\#(inactiveCodexISO)"}]}"#.utf8))
        let claudeGrantExpiry = midday.addingTimeInterval(86400 + 150)
        let claudeGrantISO = ISO8601DateFormatter().string(from: claudeGrantExpiry)
        let claudeResets = try JSONDecoder().decode(
            ClaudeLimitResets.self,
            from: Data(#"{"grants":[{"label":"Grant-1","resets_left":1,"ends_at":"\#(claudeGrantISO)"}]}"#.utf8))
        var claudeAccount = UsagePoolForecast.Account(
            id: "claude:cswap:1",
            displayName: "Work-1",
            weekly: RateWindow(usedPercent: 40, windowMinutes: 10080, resetsAt: midday.addingTimeInterval(48 * 3600), resetDescription: nil),
            measuredAt: midday,
            isActive: true)
        claudeAccount.claudeLimitResets = claudeResets
        let activeCodexSnapshot = UsageSnapshot(
            primary: nil,
            secondary: RateWindow(usedPercent: 30, windowMinutes: 10080, resetsAt: midday.addingTimeInterval(72 * 3600), resetDescription: nil),
            updatedAt: midday)
        let inactiveCodexSnapshot = UsageSnapshot(
            primary: nil,
            secondary: RateWindow(usedPercent: 50, windowMinutes: 10080, resetsAt: midday.addingTimeInterval(72 * 3600), resetDescription: nil),
            codexResetCredits: inactiveCodexCredits,
            updatedAt: midday)
        let activeCodexVisible = CodexVisibleAccount(
            id: "codex-active",
            email: "active@example.invalid",
            workspaceLabel: nil,
            workspaceAccountID: nil,
            authFingerprint: nil,
            storedAccountID: nil,
            selectionSource: .liveSystem,
            isActive: true,
            isLive: true,
            canReauthenticate: false,
            canRemove: false)
        let inactiveCodexVisible = CodexVisibleAccount(
            id: "codex-inactive",
            email: "inactive@example.invalid",
            workspaceLabel: nil,
            workspaceAccountID: nil,
            authFingerprint: nil,
            storedAccountID: nil,
            selectionSource: .liveSystem,
            isActive: false,
            isLive: false,
            canReauthenticate: false,
            canRemove: false)
        let codexAccounts: [CodexAccountUsageSnapshot] = [
            CodexAccountUsageSnapshot(account: activeCodexVisible, snapshot: activeCodexSnapshot, error: nil, sourceLabel: "test"),
            CodexAccountUsageSnapshot(account: inactiveCodexVisible, snapshot: inactiveCodexSnapshot, error: nil, sourceLabel: "test"),
        ]
        let presentation = UsagePoolPresentation()
        presentation.update(
            accounts: [claudeAccount],
            codex: activeCodexSnapshot,
            sources: [],
            now: midday,
            codexAccounts: codexAccounts)
        let grantDelay = StatusItemController.closedUsagePoolRefreshDelay(
            presentation: presentation, now: midday, calendar: calendar)
        #expect(abs(grantDelay - 150.05) < 1.0)

        // Without the earlier Claude grant, the inactive Codex seat's 24h boundary still wakes on time.
        presentation.update(
            accounts: [],
            codex: activeCodexSnapshot,
            sources: [],
            now: midday,
            codexAccounts: codexAccounts)
        let inactiveDelay = StatusItemController.closedUsagePoolRefreshDelay(
            presentation: presentation, now: midday, calendar: calendar)
        #expect(abs(inactiveDelay - 180.05) < 1.0)

        let settings = SettingsStore(
            configStore: testConfigStore(suiteName: "MenuBarCountdownRefreshTests-wake-clock"),
            zaiTokenStore: NoopZaiTokenStore(),
            syntheticTokenStore: NoopSyntheticTokenStore())
        settings.statusChecksEnabled = false
        settings.refreshFrequency = .manual
        let fetcher = UsageFetcher()
        let store = UsageStore(
            fetcher: fetcher,
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings)
        let controller = StatusItemController(
            store: store,
            settings: settings,
            account: fetcher.loadAccountInfo(),
            updater: DisabledUpdaterController(),
            preferencesSelection: PreferencesSelection(),
            statusBar: .system)
        defer { controller.releaseStatusItemsForTesting() }

        let past = Date(timeIntervalSince1970: 1_700_000_000)
        controller.refreshUsagePoolPresentation(now: past)
        #expect(controller.usagePoolPresentation.model.now == past)

        NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        #expect(controller.usagePoolPresentation.model.now > past)

        controller.refreshUsagePoolPresentation(now: past)
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        #expect(controller.usagePoolPresentation.model.now > past)

        controller.refreshUsagePoolPresentation(now: past)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(controller.usagePoolPresentation.model.now > past)
    }
}
