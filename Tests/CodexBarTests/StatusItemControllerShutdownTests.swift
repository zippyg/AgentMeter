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
        let controller = StatusItemController(
            store: store,
            settings: settings,
            account: AccountInfo(email: nil, plan: nil),
            updater: DisabledUpdaterController(),
            preferencesSelection: PreferencesSelection(),
            statusBar: .system)
        controller.menuRefreshEnabledOverrideForTesting = true

        let menu = controller.makeMenu()
        controller.menuWillOpen(menu)
        let key = ObjectIdentifier(menu)
        controller.menuRefreshTasks[key] = Task { try? await Task.sleep(for: .seconds(30)) }

        #expect(controller.openMenus[key] === menu)
        #expect(controller.mergedMenu != nil)
        #expect(controller.statusItem.menu == nil)
        #expect(controller.statusItem.button?.target === controller)

        controller.prepareForAppShutdown()
        controller.prepareForAppShutdown()

        #expect(controller.hasPreparedForAppShutdown)
        #expect(controller.openMenus.isEmpty)
        #expect(controller.menuRefreshTasks.isEmpty)
        #expect(controller.providerSwitcherShortcutEventMonitor == nil)
        #expect(controller.statusItem.menu == nil)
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
        override func statusItem(withLength length: CGFloat) -> NSStatusItem {
            NSStatusItem()
        }

        override func removeStatusItem(_ item: NSStatusItem) {}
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
