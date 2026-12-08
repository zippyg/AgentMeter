import AppKit
import Testing
import XCTest
@testable import AgentMeter
@testable import CodexBarCore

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
        #expect(!controller.usagePoolPresentation.refreshing)
        #expect(!controller.usagePoolPresentation.refreshDisabled)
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
        #expect(!controller.usagePoolPresentation.refreshing)
        #expect(!controller.usagePoolPresentation.refreshDisabled)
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
        var startsCount = 0
        controller._test_manualRefreshOperation = {
            startsCount += 1
            signalStart.yield(())
            for await _ in release { break }
        }
        controller.refreshNow()
        let task = try #require(controller.manualRefreshTask)
        controller.refreshNow()
        defer { signalRelease.finish() }
        #expect(controller.usagePoolPresentation.refreshing)
        if let refreshRow { #expect(refreshRow.isInProgressForTesting) }
        var starts = started.makeAsyncIterator()
        await starts.next()
        #expect(pendingMenu.isCancelled)
        #expect(pendingPool.isCancelled)

        let version = controller.menuContentVersion
        controller.store.usagePoolClaudeAccounts = [self.claudeUsage(at: fresh)]
        controller.store.claudeManualRefreshReadings["claude:cswap:1"] = .init(measuredAt: fresh, isCached: false)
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
        #expect(controller.usagePoolPresentation.geminiUsageReading == nil)
        #expect(controller.menuContentVersion > version)
        #expect(controller.storeMenuChangeTask == nil)
        #expect(controller.usagePoolChangeTask == nil)
        #expect(controller.usagePoolPresentation.refreshing)

        signalRelease.finish()
        await task.value
        #expect(startsCount == 1)
        #expect(!controller.usagePoolPresentation.refreshing)
        if let refreshRow { #expect(!refreshRow.isInProgressForTesting) }
        #expect(controller.manualRefreshTask == nil)
        if surface == .menu {
            await controller.openMenuRebuildTasks[ObjectIdentifier(menu)]?.value
        }
        let menuIsFresh = !controller.menuNeedsRefresh(menu)
        #expect(menuIsFresh)
    }

    @Test
    func controllerRefreshRunsTheClaudeCommandAndRereadsCacheDuringCooldown() async throws {
        let controller = self.makeController()
        defer {
            controller.prepareForAppShutdown()
            StatusItemController.menuCardRenderingEnabled = !SettingsStore.isRunningTests
            StatusItemController.resetMenuRefreshEnabledForTesting()
        }
        let store = controller.store
        for provider in store.enabledProvidersForDisplay() where provider != .claude {
            store.settings.setProviderEnabled(provider: provider, metadata: store.metadata(for: provider), enabled: false)
        }
        store.settings.setProviderEnabled(provider: .claude, metadata: store.metadata(for: .claude), enabled: true)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent("app-bin")
        let otherBin = home.appendingPathComponent("login-bin")
        for directory in [bin, otherBin] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        func executable(_ name: String, in directory: URL, script: String) throws {
            let url = directory.appendingPathComponent(name)
            try ("#!/bin/sh\n" + script).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        try executable("cswap", in: otherBin, script: "exit 13")
        try executable("cswap", in: bin, script: """
        [ "$1" = list ] && [ "$2" = --json ] || exit 1
        printf 'list\\n' >> "${0%/*}/calls"
        /bin/cat "${0%/*}/feed"
        """)
        try executable("cswap-pin", in: bin, script: """
        [ "$1" = refresh ] || exit 1
        printf 'pin\\n' >> "${0%/*}/calls"
        /bin/cp "${0%/*}/fresh" "${0%/*}/feed"
        """)
        func feed(_ percent: Int, timing: String) -> String {
            """
            {"schemaVersion":1,"activeAccountNumber":1,"accounts":[{"number":1,"active":true,
             "email":"test@example.invalid","usageStatus":"ok",\(timing),"usage":{"sevenDay":{"pct":\(percent)}}}]}
            """
        }
        let initial = Date(timeIntervalSinceNow: -20 * 60).formatted(.iso8601)
        let feedURL = bin.appendingPathComponent("feed")
        try feed(50, timing: #""usageFetchedAt":"\#(initial)""#).write(to: feedURL, atomically: true, encoding: .utf8)
        try feed(51, timing: #""usageAgeSeconds":0"#)
            .write(to: bin.appendingPathComponent("fresh"), atomically: true, encoding: .utf8)
        store._test_claudeSwapFetch = { live in
            try await ClaudeSwapUsage.fetch(
                forceLive: live, environment: ["PATH": bin.path], home: home, loginPATH: [otherBin.path])
        }
        await store.refreshProvider(.claude, allowDisabled: true)
        #expect(store.usagePoolClaudeAccounts.first?.weekly?.usedPercent == 50)

        controller.refreshNow()
        await (try #require(controller.manualRefreshTask)).value
        let fresh = try #require(controller.usagePoolPresentation.activeClaudeAccount)
        #expect(fresh.weekly?.usedPercent == 51)
        #expect(store.claudeManualRefreshReadings[fresh.id]?.text(for: fresh.measuredAt, now: Date()) == "Updated just now")

        try feed(52, timing: #""usageFetchedAt":"\#(initial)""#).write(to: feedURL, atomically: true, encoding: .utf8)
        controller.refreshNow()
        await (try #require(controller.manualRefreshTask)).value
        let cached = try #require(controller.usagePoolPresentation.activeClaudeAccount)
        #expect(cached.weekly?.usedPercent == 52)
        #expect(store.claudeManualRefreshReadings[cached.id]?.text(for: cached.measuredAt, now: Date()) == "Cached · 20m ago")
        #expect(try String(contentsOf: bin.appendingPathComponent("calls"), encoding: .utf8) == "list\npin\nlist\nlist\n")

        store.lastClaudeSwapLiveRead = ContinuousClock.now - .seconds(60)
        controller.refreshNow()
        await (try #require(controller.manualRefreshTask)).value
        #expect(try String(contentsOf: bin.appendingPathComponent("calls"), encoding: .utf8)
            == "list\npin\nlist\nlist\npin\nlist\n")
    }

    @Test
    func manualRefreshBatchesTenStoreWritesAndPostsEachNotificationOnce() async throws {
        let controller = self.makeController()
        defer {
            controller.prepareForAppShutdown()
            StatusItemController.menuCardRenderingEnabled = !SettingsStore.isRunningTests
            StatusItemController.resetMenuRefreshEnabledForTesting()
        }
        let store = controller.store
        store.settings.setProviderEnabled(provider: .claude, metadata: store.metadata(for: .claude), enabled: true)
        store.claudeSwapAccounts = []
        store.settings.poolAlertsEnabled = true
        let stamp = Date().timeIntervalSince1970
        var mode = UsagePoolPresentation.ClaudeMode(mode: "work", activeAccount: 1, workAccount: 1,
            nextResetAt: nil, updatedAt: stamp)
        controller.usagePoolPresentation.claudeMode = { mode }
        var posts: [String] = []
        controller.poolAlertNotifier.postForTesting = { posts.append($0.kind) }
        controller.refreshUsagePoolPresentation()
        #expect(posts.isEmpty)
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        let entered = XCTestExpectation(description: "Manual refresh started")
        controller._test_manualRefreshOperation = {
            entered.fulfill()
            for await _ in release { break }
        }
        controller.refreshNow()
        let task = try #require(controller.manualRefreshTask)
        defer { signalRelease.finish() }
        let started = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
        try #require(started == .completed)

        let initial = controller.menuContentVersion
        let read = Date()
        store.usagePoolClaudeAccounts = [self.claudeUsage(at: read)]
        store.claudeManualRefreshReadings["claude:cswap:1"] = .init(measuredAt: read, isCached: false)
        for _ in 0..<100 where controller.menuContentVersion == initial { await Task.yield() }
        try #require(controller.menuContentVersion == initial + 1)

        let before = controller.menuContentVersion
        mode = .init(mode: "work", activeAccount: 1, workAccount: 1, nextResetAt: nil, updatedAt: stamp,
            lastSwitch: .init(at: stamp, decision: "return-to-work", from: 2, to: 1, windows: ["fiveHour"],
                trigger: nil, workPct: nil, personalWeekly: nil))
        let reset = Date(timeIntervalSinceNow: 4 * 3600)
        for _ in 0..<10 {
            store.usagePoolClaudeAccounts = [UsagePoolForecast.Account(
                id: "claude:cswap:1", displayName: "Test seat",
                weekly: RateWindow(usedPercent: 100, windowMinutes: 10080, resetsAt: reset, resetDescription: nil),
                measuredAt: Date(), isActive: true, isCurrentLogin: true)]
            await Task.yield()
        }
        #expect(controller.menuContentVersion == before)
        await (try #require(controller.manualRefreshUpdateTask)).value
        #expect(controller.menuContentVersion == before + 1)
        #expect(posts.sorted() == ["claude-all-used-up", "claude-switch"])

        signalRelease.finish()
        await task.value
        #expect(posts.sorted() == ["claude-all-used-up", "claude-switch"])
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

// Drive NSMenu directly without registering an item with the system menu bar.
@MainActor
final class TestStatusBar: NSStatusBar {
    var removedItems: [NSStatusItem] = []

    override func statusItem(withLength length: CGFloat) -> NSStatusItem {
        NSStatusItem()
    }

    override func removeStatusItem(_ item: NSStatusItem) {
        self.removedItems.append(item)
    }
}
