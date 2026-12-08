import AppKit
import CodexBarCore
import Testing
import XCTest
@testable import AgentMeter

@MainActor
@Suite(.serialized)
struct StatusItemControllerShutdownTests {
    @Test
    func `app shutdown closes tracked menus and removes status items`() {
        StatusItemController.menuCardRenderingEnabled = false
        StatusItemController.setMenuRefreshEnabledForTesting(true)
        defer {
            StatusItemController.menuCardRenderingEnabled = !SettingsStore.isRunningTests
            StatusItemController.resetMenuRefreshEnabledForTesting()
        }

        let settings = self.makeSettings()
        settings.statusChecksEnabled = false
        settings.refreshFrequency = .manual
        settings.mergeIcons = true
        let registry = ProviderRegistry.shared
        if let codexMetadata = registry.metadata[.codex] {
            settings.setProviderEnabled(provider: .codex, metadata: codexMetadata, enabled: true)
        }
        if let claudeMetadata = registry.metadata[.claude] {
            settings.setProviderEnabled(provider: .claude, metadata: claudeMetadata, enabled: true)
        }

        let fetcher = UsageFetcher()
        let store = UsageStore(
            fetcher: fetcher, browserDetection: BrowserDetection(cacheTTL: 0), settings: settings,
            startupBehavior: .testing, environmentBase: [:])
        let statusBar = TestStatusBar()
        let controller = StatusItemController(
            store: store,
            settings: settings,
            account: AccountInfo(email: nil, plan: nil),
            updater: DisabledUpdaterController(),
            preferencesSelection: PreferencesSelection(),
            statusBar: statusBar)
        controller.menuRefreshEnabledOverrideForTesting = true

        let menu = controller.makeMenu()
        controller.menuWillOpen(menu)
        let key = ObjectIdentifier(menu)
        controller.menuRefreshTasks[key] = Task { try? await Task.sleep(for: .seconds(30)) }

        #expect(controller.openMenus[key] === menu)
        #expect(controller.mergedMenu != nil)
        #expect(controller.statusItem.menu == nil)
        #expect(statusBar.removedItems.isEmpty)

        controller.prepareForAppShutdown()
        controller.prepareForAppShutdown()

        #expect(controller.hasPreparedForAppShutdown)
        #expect(controller.openMenus.isEmpty)
        #expect(controller.menuRefreshTasks.isEmpty)
        #expect(controller.providerSwitcherShortcutEventMonitor == nil)
        #expect(controller.statusItem.menu == nil)
        #expect(statusBar.removedItems.contains { $0 === controller.statusItem })
        #expect(controller.statusItems.isEmpty)
        #expect(controller.providerMenus.isEmpty)
        #expect(controller.mergedMenu == nil)
    }

    @Test
    func storeChangesCoalesceWithoutRefreshingThePoolForMenuOnlyChanges() async throws {
        let controller = self.makeController()
        defer {
            controller.prepareForAppShutdown()
            StatusItemController.menuCardRenderingEnabled = !SettingsStore.isRunningTests
            StatusItemController.resetMenuRefreshEnabledForTesting()
        }
        let baseline = controller.menuContentVersion
        let poolTime = controller.usagePoolPresentation.model.now
        let scheduled = XCTestExpectation(description: "Store observation scheduled")
        controller.onStoreMenuChangeScheduledForTesting = { scheduled.fulfill() }
        controller.store.isRefreshing = true
        let result = await XCTWaiter.fulfillment(of: [scheduled], timeout: 2)
        #expect(result == .completed)
        controller.onStoreMenuChangeScheduledForTesting = nil
        let pending = try #require(controller.storeMenuChangeTask)
        controller.store.isRefreshing = false
        controller.store.isRefreshing = true
        #expect(controller.menuContentVersion == baseline)
        await pending.value
        #expect(controller.menuContentVersion == baseline + 1)
        #expect(controller.usagePoolPresentation.model.now == poolTime)
        #expect(controller.usagePoolPresentation.refreshing)
    }

    @Test
    func openingAMenuFlushesThePendingClosedMenuObservation() async throws {
        let controller = self.makeController()
        defer {
            controller.prepareForAppShutdown()
            StatusItemController.menuCardRenderingEnabled = !SettingsStore.isRunningTests
            StatusItemController.resetMenuRefreshEnabledForTesting()
        }
        let baseline = controller.menuContentVersion
        let scheduled = XCTestExpectation(description: "Store observation scheduled")
        controller.onStoreMenuChangeScheduledForTesting = { scheduled.fulfill() }
        controller.store.isRefreshing = true
        let result = await XCTWaiter.fulfillment(of: [scheduled], timeout: 2)
        #expect(result == .completed)
        controller.onStoreMenuChangeScheduledForTesting = nil
        let pending = try #require(controller.storeMenuChangeTask)
        #expect(controller.menuContentVersion == baseline)

        let menu = controller.makeMenu()
        controller.menuWillOpen(menu)
        defer { controller.menuDidClose(menu) }
        #expect(pending.isCancelled)
        #expect(controller.storeMenuChangeTask == nil)
        #expect(controller.menuContentVersion > baseline)
        #expect(controller.usagePoolPresentation.refreshing)
    }

    @Test
    func poolChangesShareOneRefreshWithinAFixedWindow() async throws {
        let controller = self.makeController()
        defer {
            controller.prepareForAppShutdown()
            StatusItemController.menuCardRenderingEnabled = !SettingsStore.isRunningTests
            StatusItemController.resetMenuRefreshEnabledForTesting()
        }
        let baseline = controller.usagePoolPresentation.model.now
        let hideNames = controller.usagePoolPresentation.hideNames
        let scheduled = XCTestExpectation(description: "Pool observation scheduled")
        controller.onUsagePoolChangeScheduledForTesting = { scheduled.fulfill() }
        controller.settings.hidePersonalInfo = !hideNames
        let result = await XCTWaiter.fulfillment(of: [scheduled], timeout: 2)
        #expect(result == .completed)
        let duplicate = XCTestExpectation(description: "Pool observation scheduled twice for the same burst")
        duplicate.isInverted = true
        controller.onUsagePoolChangeScheduledForTesting = { duplicate.fulfill() }
        let pending = try #require(controller.usagePoolChangeTask)
        #expect(controller.usagePoolPresentation.model.now == baseline)
        controller.store.claudeSwapModeRevision &+= 1
        #expect(controller.usagePoolPresentation.model.now == baseline)

        await pending.value
        #expect(!pending.isCancelled)
        #expect(controller.usagePoolChangeTask == nil)
        #expect(controller.usagePoolPresentation.hideNames == !hideNames)
        let refreshTime = controller.usagePoolPresentation.model.now
        #expect(refreshTime > baseline)
        let coalesced = await XCTWaiter.fulfillment(of: [duplicate], timeout: 0.3)
        #expect(coalesced == .completed)
        #expect(controller.usagePoolPresentation.model.now == refreshTime)

        let rearmed = XCTestExpectation(description: "Pool observation scheduled for the next change")
        controller.onUsagePoolChangeScheduledForTesting = { rearmed.fulfill() }
        controller.store.claudeSwapModeRevision &+= 1
        let rearmResult = await XCTWaiter.fulfillment(of: [rearmed], timeout: 2)
        #expect(rearmResult == .completed)
        controller.onUsagePoolChangeScheduledForTesting = nil
        let next = try #require(controller.usagePoolChangeTask)
        controller.refreshUsagePoolPresentation(includePanelDetails: true)
        #expect(next.isCancelled)
        #expect(controller.usagePoolChangeTask == nil)
    }

    enum RefreshSurface: CaseIterable {
        case closed, popover, menu
    }

    @Test(arguments: RefreshSurface.allCases)
    func manualRefreshPublishesDuringAndAfterTheRead(surface: RefreshSurface) async throws {
        let controller = self.makeController()
        defer {
            controller.prepareForAppShutdown()
            StatusItemController.menuCardRenderingEnabled = !SettingsStore.isRunningTests
            StatusItemController.resetMenuRefreshEnabledForTesting()
        }
        if surface == .popover { controller.usagePoolPanel = ShownPoolPanel() }
        let menu = try #require(controller.mergedMenu)
        var refreshRow: PersistentMenuActionItemView?
        if surface == .menu {
            controller.menuWillOpen(menu)
            refreshRow = try #require(
                menu.items.first { $0.title == "Refresh" }?.view as? PersistentMenuActionItemView)
        }

        let menuScheduled = XCTestExpectation(description: "Background menu change queued")
        let poolScheduled = XCTestExpectation(description: "Background pool change queued")
        controller.onStoreMenuChangeScheduledForTesting = { menuScheduled.fulfill() }
        controller.onUsagePoolChangeScheduledForTesting = { poolScheduled.fulfill() }
        let initial = Date(timeIntervalSinceNow: -600)
        controller.store.usagePoolClaudeAccounts = [self.claudeUsage(at: initial)]
        let scheduled = await XCTWaiter.fulfillment(of: [menuScheduled, poolScheduled], timeout: 2)
        try #require(scheduled == .completed)
        controller.onStoreMenuChangeScheduledForTesting = nil
        controller.onUsagePoolChangeScheduledForTesting = nil
        let pendingMenu = try #require(controller.storeMenuChangeTask)
        let pendingPool = try #require(controller.usagePoolChangeTask)

        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        let fresh = Date()
        controller._test_manualRefreshOperation = {
            signalStart.yield(())
            for await _ in release { break }
        }
        controller.refreshNow()
        let task = try #require(controller.manualRefreshTask)
        defer { signalRelease.finish() }
        #expect(controller.usagePoolPresentation.refreshing)
        if let refreshRow { #expect(refreshRow.isInProgressForTesting) }
        var starts = started.makeAsyncIterator()
        await starts.next()
        #expect(pendingMenu.isCancelled)
        #expect(pendingPool.isCancelled)

        let version = controller.menuContentVersion
        controller.store.usagePoolClaudeAccounts = [self.claudeUsage(at: fresh)]
        controller.store.snapshots[.gx] = UsageSnapshot(
            primary: nil, secondary: nil, tertiary: nil, updatedAt: fresh, identity: nil)
        for _ in 0..<100 {
            if controller.usagePoolPresentation.activeClaudeAccount?.measuredAt == fresh,
               controller.menuContentVersion > version
            {
                break
            }
            await Task.yield()
        }
        #expect(controller.usagePoolPresentation.activeClaudeAccount?.measuredAt == fresh)
        #expect(controller.usagePoolPresentation.geminiUsageReading?.measuredAt == fresh)
        #expect(controller.menuContentVersion > version)
        #expect(controller.storeMenuChangeTask == nil)
        #expect(controller.usagePoolChangeTask == nil)
        #expect(controller.usagePoolPresentation.refreshing)

        signalRelease.finish()
        await task.value
        #expect(!controller.usagePoolPresentation.refreshing)
        if let refreshRow { #expect(!refreshRow.isInProgressForTesting) }
        #expect(controller.manualRefreshTask == nil)
        if surface == .menu {
            await controller.openMenuRebuildTasks[ObjectIdentifier(menu)]?.value
        }
        let menuIsFresh = !controller.menuNeedsRefresh(menu)
        #expect(menuIsFresh)
    }

    private func claudeUsage(at date: Date) -> UsagePoolForecast.Account {
        UsagePoolForecast.Account(
            id: "claude:cswap:1", displayName: "Test seat",
            weekly: RateWindow(usedPercent: 10, windowMinutes: 10080, resetsAt: nil, resetDescription: nil),
            measuredAt: date, isActive: true, isCurrentLogin: true)
    }

    private final class ShownPoolPanel: UsagePoolPanel {
        override var isShown: Bool { true }
    }

    @Test
    func `status menu quit defers shutdown until menu tracking can unwind`() {
        let controller = self.makeController()
        defer {
            StatusItemController.menuCardRenderingEnabled = !SettingsStore.isRunningTests
            StatusItemController.resetMenuRefreshEnabledForTesting()
        }
        let menu = controller.makeMenu()
        controller.menuWillOpen(menu)
        let key = ObjectIdentifier(menu)

        var scheduledTermination: (@MainActor () -> Void)?
        var didTerminate = false
        controller.scheduleQuitTermination = { operation in
            scheduledTermination = operation
        }
        controller.terminateApplicationForQuit = {
            didTerminate = true
        }

        controller.quit()

        #expect(scheduledTermination != nil)
        #expect(!controller.hasPreparedForAppShutdown)
        #expect(!didTerminate)
        #expect(controller.openMenus[key] === menu)

        scheduledTermination?()

        #expect(controller.hasPreparedForAppShutdown)
        #expect(controller.openMenus.isEmpty)
        #expect(controller.statusItem.menu == nil)
        #expect(didTerminate)
    }

    // These tests drive NSMenu directly without registering an item with the system menu bar.
    private final class TestStatusBar: NSStatusBar {
        var removedItems: [NSStatusItem] = []

        override func statusItem(withLength length: CGFloat) -> NSStatusItem {
            NSStatusItem()
        }

        override func removeStatusItem(_ item: NSStatusItem) {
            self.removedItems.append(item)
        }
    }

    private func makeController() -> StatusItemController {
        StatusItemController.menuCardRenderingEnabled = false
        StatusItemController.setMenuRefreshEnabledForTesting(true)

        let settings = self.makeSettings()
        settings.statusChecksEnabled = false
        settings.refreshFrequency = .manual
        settings.mergeIcons = true
        if let codexMetadata = ProviderRegistry.shared.metadata[.codex] {
            settings.setProviderEnabled(provider: .codex, metadata: codexMetadata, enabled: true)
        }

        let fetcher = UsageFetcher()
        let store = UsageStore(
            fetcher: fetcher, browserDetection: BrowserDetection(cacheTTL: 0), settings: settings,
            startupBehavior: .testing, environmentBase: [:])
        let controller = StatusItemController(
            store: store,
            settings: settings,
            account: AccountInfo(email: nil, plan: nil),
            updater: DisabledUpdaterController(),
            preferencesSelection: PreferencesSelection(),
            statusBar: TestStatusBar())
        controller.menuRefreshEnabledOverrideForTesting = true
        return controller
    }

    private func makeSettings() -> SettingsStore {
        let suite = "StatusItemControllerShutdownTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(true, forKey: "providerDetectionCompleted")
        return SettingsStore(
            userDefaults: defaults,
            configStore: testConfigStore(suiteName: suite),
            zaiTokenStore: NoopZaiTokenStore(),
            syntheticTokenStore: NoopSyntheticTokenStore())
    }
}
