import CodexBarCore
import Foundation
import Testing
@testable import AgentMeter

private actor TokenRefreshGate {
    private var didStart = false
    private var didFinish = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var calls: [(provider: UsageProvider, force: Bool)] = []

    func start(provider: UsageProvider, force: Bool) {
        self.didStart = true
        self.calls.append((provider, force))
        let waiters = self.startWaiters
        self.startWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitForStart() async {
        if self.didStart { return }
        await withCheckedContinuation { continuation in
            self.startWaiters.append(continuation)
        }
    }

    func waitForRelease() async {
        if self.released { return }
        await withCheckedContinuation { continuation in
            self.releaseWaiters.append(continuation)
        }
    }

    func release() {
        self.released = true
        let waiters = self.releaseWaiters
        self.releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func finish() {
        self.didFinish = true
    }

    func hasFinished() -> Bool {
        self.didFinish
    }
}

private actor TokenRefreshRecorder {
    private(set) var calls: [(provider: UsageProvider, force: Bool)] = []

    func record(provider: UsageProvider, force: Bool) {
        self.calls.append((provider, force))
    }
}

@MainActor
@Suite(.serialized)
struct UsageStoreManualTokenRefreshTests {
    @Test
    func `cost timer slows when closed and catches up on opening`() async throws {
        let store = Self.makeStore()
        var scans = 0
        store._test_tokenSnapshotLoad = { _ in
            scans += 1
            throw CancellationError()
        }
        store.startTokenTimer()
        defer { store.tokenTimerTask?.cancel() }

        let closedTimer = try #require(store.tokenTimerTask)
        #expect(store.tokenCostRefreshInterval == 600)
        store.lastTokenFetchScope[.codex] =
            "\(store.tokenCostScope(for: .codex))|historyDays=\(store.settings.costUsageHistoryDays)"
        store.lastTokenFetchAt[.codex] = Date().addingTimeInterval(-360)
        await store.refreshTokenUsage(.codex, force: false, scheduled: true)
        #expect(scans == 0)

        store.lastTokenFetchAt[.codex] = Date().addingTimeInterval(-120)
        store.updateTokenCostVisibility(true, opened: true)
        let openTimer = try #require(store.tokenTimerTask)
        #expect(closedTimer.isCancelled)
        #expect(store.tokenCostRefreshInterval == 300)
        let catchUp = try #require(store.tokenRefreshSequenceTask)
        await catchUp.value
        #expect(scans == 1)

        store.updateTokenCostVisibility(true, opened: true)
        await store.tokenRefreshSequenceTask?.value
        #expect(!openTimer.isCancelled)
        #expect(scans == 1)

        store.lastTokenFetchAt[.codex] = Date().addingTimeInterval(-360)
        await store.refreshTokenUsage(.codex, force: false, scheduled: true)
        #expect(scans == 2)
        store.updateTokenCostVisibility(false)
        #expect(openTimer.isCancelled)
        #expect(store.tokenCostRefreshInterval == 600)
    }

    @Test
    func `manual seat refresh completes while a new cost scan is running`() async throws {
        let store = Self.makeStore()
        let gate = TokenRefreshGate()
        var refreshedSeat = false
        store._test_providerRefreshOverride = { _ in
            refreshedSeat = ManualUsageRefreshContext.active
        }
        store._test_tokenUsageRefreshOverride = { provider, force in
            await gate.start(provider: provider, force: force)
            await gate.waitForRelease()
            await gate.finish()
        }

        await store.withManualUsageRefresh { await store.refresh(forceTokenUsage: true) }
        let costTask = try #require(store.tokenRefreshSequenceTask)
        await gate.waitForStart()
        #expect(refreshedSeat)
        #expect(!store.isManualUsageRefreshInProgress)
        #expect(await gate.hasFinished() == false)
        await gate.release()
        await costTask.value
        #expect(await gate.calls.map(\.provider) == [.codex])
        #expect(await gate.calls.map(\.force) == [true])
    }

    @Test
    func `manual seat refresh leaves the current cost scan running`() async throws {
        let store = Self.makeStore()
        let gate = TokenRefreshGate()
        var manualSeatReadings = 0
        let recorder = TokenRefreshRecorder()
        store._test_providerRefreshOverride = { _ in
            if ManualUsageRefreshContext.active { manualSeatReadings += 1 }
        }
        store._test_tokenUsageRefreshOverride = { provider, force in
            await recorder.record(provider: provider, force: force)
            guard !force else { return }
            await gate.start(provider: provider, force: force)
            await gate.waitForRelease()
            await gate.finish()
        }

        await store.refresh()
        let costTask = try #require(store.tokenRefreshSequenceTask)
        await gate.waitForStart()
        await store.withManualUsageRefresh { await store.refresh(forceTokenUsage: true) }

        #expect(manualSeatReadings == 1)
        #expect(!store.isManualUsageRefreshInProgress)
        #expect(!costTask.isCancelled)
        #expect(await gate.hasFinished() == false)
        await gate.release()
        await costTask.value
        #expect(await gate.hasFinished())
        #expect(await recorder.calls.map(\.provider) == [.codex])
        #expect(await recorder.calls.map(\.force) == [false])
    }

    @Test
    func `regular refresh schedules token-cost refresh without waiting`() async {
        let store = Self.makeStore()
        let gate = TokenRefreshGate()
        store._test_providerRefreshOverride = { _ in }
        store._test_tokenUsageRefreshOverride = { provider, force in
            await gate.start(provider: provider, force: force)
            await gate.waitForRelease()
            await gate.finish()
        }

        await store.refresh(forceTokenUsage: false)
        #expect(await gate.hasFinished() == false)

        await gate.release()
        try? await Task.sleep(for: .milliseconds(50))
        let calls = await gate.calls
        if !calls.isEmpty {
            #expect(calls.map(\.provider) == [.codex])
            #expect(calls.map(\.force) == [false])
            #expect(await gate.hasFinished())
        }
    }

    @Test
    func `disabled cost usage skips token scans`() async {
        let defaults = UserDefaults.standard
        let prior = defaults.volatileDomain(forName: UserDefaults.registrationDomain)
        defaults.register(defaults: ["tokenCostUsageEnabled": false])
        defer { defaults.setVolatileDomain(prior, forName: UserDefaults.registrationDomain) }
        let store = Self.makeStore(costUsageEnabled: false)
        let recorder = TokenRefreshRecorder()
        store._test_providerRefreshOverride = { _ in }
        store._test_tokenUsageRefreshOverride = { provider, force in
            await recorder.record(provider: provider, force: force)
        }
        await store.refresh(forceTokenUsage: true)
        await store.tokenRefreshSequenceTask?.value
        #expect(await recorder.calls.isEmpty)
        #expect(store.overviewTokenSnapshots.isEmpty)
    }

    private static func makeStore(costUsageEnabled: Bool = true) -> UsageStore {
        let suite = "UsageStoreManualTokenRefreshTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = SettingsStore(
            userDefaults: defaults,
            configStore: testConfigStore(suiteName: suite),
            zaiTokenStore: NoopZaiTokenStore(),
            syntheticTokenStore: NoopSyntheticTokenStore())
        settings.refreshFrequency = .manual
        settings.statusChecksEnabled = false
        settings.costUsageEnabled = costUsageEnabled
        settings.openAIWebAccessEnabled = false
        settings.codexCookieSource = .off
        settings.providerDetectionCompleted = true

        let registry = ProviderRegistry.shared
        for provider in UsageProvider.allCases {
            guard let metadata = registry.metadata[provider] else { continue }
            settings.setProviderEnabled(provider: provider, metadata: metadata, enabled: provider == .codex)
        }

        return UsageStore(
            fetcher: UsageFetcher(),
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings,
            startupBehavior: .testing,
            environmentBase: [:])
    }
}
