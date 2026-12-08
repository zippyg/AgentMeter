import Darwin
import Foundation
import Testing
@testable import AgentMeter
@testable import CodexBarCore

@MainActor
struct UsageStoreClaudeSwapTests {
    @Test(.timeLimit(.minutes(1)))
    func cachedRefreshesSkipPinAndJoinAnInFlightLiveRead() async throws {
        let store = try self.makeStore()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, script) in [
            ("cswap", #"""
            #!/bin/sh
            [ "$1" = list ] && [ "$2" = --json ] || exit 1
            printf '%s\n' '{"schemaVersion":1,"accounts":[{"number":1,"usageStatus":"ok"}]}'
            """#),
            ("cswap-pin", #"""
            #!/bin/sh
            [ "$1" = refresh ] || exit 1
            : > "${0%/*}/refreshed"
            """#),
        ] {
            let url = directory.appendingPathComponent(name)
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        store._test_claudeSwapFetch = { forceLive in
            if forceLive {
                signalStart.yield(())
                for await _ in release { break }
                try Task.checkCancellation()
            }
            return try await ClaudeSwapUsage.fetch(
                forceLive: forceLive, environment: ["PATH": directory.path], home: directory)
        }
        let marker = directory.appendingPathComponent("refreshed")
        await store.refreshProvider(.claude)
        await ProviderInteractionContext.$current.withValue(.userInitiated) {
            await store.refreshProvider(.claude)
        }
        try #require(store.claudeSwapAccounts?.count == 1)
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        let live = Task { await store.refreshProvider(.claude, forceClaudeLive: true) }
        var starts = started.makeAsyncIterator()
        await starts.next()
        let generation = store.latestProviderRefreshGenerations[.claude]
        let waiters = store.providerRefreshWaiterGeneration
        let background = Task { await store.refreshProvider(.claude) }
        for _ in 0..<100 {
            if store.providerRefreshWaiterGeneration != waiters { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(store.providerRefreshWaiterGeneration > waiters)
        #expect(store.latestProviderRefreshGenerations[.claude] == generation)
        signalRelease.finish()
        await live.value
        await background.value
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func absentFeedPreservesSingleAccountState() async throws {
        let store = try self.makeStore()
        let original = UsageSnapshot(
            primary: RateWindow(usedPercent: 15, windowMinutes: 300, resetsAt: nil, resetDescription: nil),
            secondary: nil,
            updatedAt: Date())
        store._setSnapshotForTesting(original, provider: .claude)
        store._test_claudeSwapFetch = { _ in nil }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil) == false)
        #expect(store.claudeSwapAccounts == nil)
        #expect(store.snapshot(for: .claude)?.primary == original.primary)
    }

    @Test func utilisationHistoryIsRecordedPerSeatAndNeverMerged() async throws {
        let store = try self.makeStore()
        let accounts = try ClaudeSwapUsage.parse(Data(#"""
        {"schemaVersion":1,"activeAccountNumber":2,"accounts":[
          {"number":1,"usageStatus":"ok","organizationName":"Contoso Work",
           "usage":{"fiveHour":{"pct":85},"sevenDay":{"pct":85}}},
          {"number":2,"active":true,"usageStatus":"ok","organizationName":"a@b.invalid Org",
           "usage":{"fiveHour":{"pct":11},"sevenDay":{"pct":11}}}
        ]}
        """#.utf8))
        store._test_claudeSwapFetch = { _ in accounts }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil))

        let live = try #require(store.claudeSwapAccounts)
        #expect(live.count == 2)

        // Each seat gets its own series. Before this, both wrote into one provider bucket and the
        // chart showed whichever refreshed last, matching neither card.
        let first = store.claudeSwapPlanUtilizationHistories(for: live[0])
        let second = store.claudeSwapPlanUtilizationHistories(for: live[1])
        #expect(!first.isEmpty)
        #expect(!second.isEmpty)

        func latestPercent(_ histories: [PlanUtilizationSeriesHistory]) -> Double? {
            histories.first?.entries.last?.usedPercent
        }
        #expect(latestPercent(first) == 85)
        #expect(latestPercent(second) == 11)
        #expect(latestPercent(first) != latestPercent(second))

        // The menu's default selection follows the seat the CLI is logged into.
        let selection = store.planUtilizationHistorySelection(for: .claude)
        #expect(selection.accountKey == live[1].accountID)
        #expect(latestPercent(selection.histories) == 11)
    }

    @Test func utilisationHistorySurvivesASeatLeavingTheFeed() async throws {
        let store = try self.makeStore()
        let both = try ClaudeSwapUsage.parse(Data(#"""
        {"schemaVersion":1,"activeAccountNumber":1,"accounts":[
          {"number":1,"active":true,"usageStatus":"ok","usage":{"fiveHour":{"pct":40},"sevenDay":{"pct":40}}},
          {"number":2,"usageStatus":"ok","usage":{"fiveHour":{"pct":70},"sevenDay":{"pct":70}}}
        ]}
        """#.utf8))
        store._test_claudeSwapFetch = { _ in both }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil))
        let departing = try #require(store.claudeSwapAccounts?[1])
        #expect(!store.claudeSwapPlanUtilizationHistories(for: departing).isEmpty)

        // Second seat disappears. Its recorded history must not be destroyed.
        let onlyOne = try ClaudeSwapUsage.parse(Data(#"""
        {"schemaVersion":1,"activeAccountNumber":1,"accounts":[
          {"number":1,"active":true,"usageStatus":"ok","usage":{"fiveHour":{"pct":41},"sevenDay":{"pct":41}}}]}
        """#.utf8))
        store._test_claudeSwapFetch = { _ in onlyOne }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil))
        #expect(store.claudeSwapAccounts?.count == 1)
        #expect(!store.claudeSwapPlanUtilizationHistories(for: departing).isEmpty)
    }

    @Test func feedFailureKeepsAccountIsolationAndClearsActiveMarker() async throws {
        let store = try self.makeStore()
        let accounts = try ClaudeSwapUsage.parse(Data(#"""
        {"schemaVersion":1,"activeAccountNumber":2,"accounts":[
          {"number":1,"usageStatus":"ok","usage":{"fiveHour":{"pct":10}}},
          {"number":2,"usageStatus":"ok","usage":{"fiveHour":{"pct":90}}}
        ]}
        """#.utf8))
        store._test_claudeSwapFetch = { _ in accounts }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil))
        #expect(store.claudeSwapAccounts?.count == 2)
        #expect(store.agentMeterLiveSnapshot().providers.count(where: { $0.usageProviderID == "claude" }) == 2)
        #expect(store.snapshot(for: .claude)?.primary?.usedPercent == 90)
        store._test_claudeSwapFetch = { _ in throw ClaudeSwapUsage.FeedError.invalidFeed }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil))
        #expect(store.claudeSwapAccounts?.allSatisfy { $0.status == .stale && $0.isActiveCLI == nil } == true)
        #expect(store.claudeSwapAccounts?.first?.windows.first?.usedPercent == 10)
        #expect(store.snapshot(for: .claude) == nil)
        store._test_claudeSwapFetch = { _ in nil }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil) == false)
        #expect(store.claudeSwapAccounts == nil)
        await store.widgetSnapshotPersistTask?.value
    }

    @Test func bothSnapshotWritersKeepAllAccountsAndCodex() async throws {
        let store = try self.makeStore()
        let now = Date()
        store._setSnapshotForTesting(UsageSnapshot(primary: nil, secondary: nil, updatedAt: now), provider: .codex)
        let accounts = try ClaudeSwapUsage.parse(Data(#"""
        {"schemaVersion":1,"activeAccountNumber":2,"accounts":[
          {"number":1,"usageStatus":"ok","usage":{"fiveHour":{"pct":10}}},
          {"number":2,"usageStatus":"ok","usage":{"fiveHour":{"pct":90}}}
        ]}
        """#.utf8))
        var summary: AgentMeterSnapshot?
        var phone: AgentMeterPhoneSnapshot?
        store._test_agentMeterSnapshotSaveOverride = { summary = $0 }
        store._test_agentMeterPhoneSnapshotSaveOverride = { phone = $0 }
        store._test_claudeSwapFetch = { _ in accounts }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil))
        await store.widgetSnapshotPersistTask?.value
        #expect(summary?.providers.map(\.id) == ["codex", "claude:cswap:1", "claude:cswap:2"])
        #expect(phone?.providers.map(\.id) == summary?.providers.map(\.id))
        #expect(phone?.providers.last?.isActiveCLI == true)
        #expect(phone?.providers.last?.tokenUsage == nil)
    }

    @Test func disabledMidSessionAndEmptyFeedRemoveLegacyOwnership() async throws {
        let store = try self.makeStore()
        for disabled in [false, true] {
            let accounts = try ClaudeSwapUsage.parse(Data("""
            {"schemaVersion":1,"activeAccountNumber":1,"accounts":[{"number":1,
              "disabled":\(disabled),"usageStatus":"ok","usage":{"fiveHour":{"pct":10}}}]}
            """.utf8))
            store._test_claudeSwapFetch = { _ in accounts }
            #expect(await store.refreshClaudeSwapAccounts(generation: nil))
            #expect((store.snapshot(for: .claude) == nil) == disabled)
            #expect(store.claudeSwapAccounts?.first?.status == (disabled ? .unavailable : .ok))
        }
        store._test_claudeSwapFetch = { _ in [] }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil) == false)
        #expect(store.claudeSwapAccounts == nil)
        #expect(store.snapshot(for: .claude) == nil)
        await store.widgetSnapshotPersistTask?.value
    }

    @Test func legacyPaceUsesOnlyFreshActiveFeedWindow() async throws {
        let store = try self.makeStore()
        let accounts = try ClaudeSwapUsage.parse(Data(#"""
        {"schemaVersion":1,"activeAccountNumber":2,"accounts":[
          {"number":1,"usageStatus":"ok","usage":{"sevenDay":{"pct":10,"expectedPct":20,"aheadOfPace":false}}},
          {"number":2,"usageStatus":"ok","usage":{"sevenDay":{"pct":50,"expectedPct":70,"aheadOfPace":false}}}]}
        """#.utf8))
        store._test_claudeSwapFetch = { _ in accounts }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil))
        let active = try #require(accounts[1].claudeSwapUsageSnapshot.secondary)
        let inactive = try #require(accounts[0].claudeSwapUsageSnapshot.secondary)
        #expect(store.weeklyPace(provider: .claude, window: active)?.expectedUsedPercent == 70)
        #expect(store.weeklyPace(provider: .claude, window: inactive) == nil)
        #expect(store.weeklyPace(provider: .claude, window: active, now: Date().addingTimeInterval(1800)) == nil)
        store._test_claudeSwapFetch = { _ in throw ClaudeSwapUsage.FeedError.invalidFeed }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil))
        #expect(store.weeklyPace(provider: .claude, window: active) == nil)
        await store.widgetSnapshotPersistTask?.value
    }

    @Test func grantsRunAfterAccountsPublishWithoutDelayingMainRefresh() async throws {
        let store = try self.makeStore()
        let accounts = try ClaudeSwapUsage.parse(Data(#"""
        {"schemaVersion":1,"activeAccountNumber":1,"accounts":[
          {"number":1,"usageStatus":"ok","usage":{"fiveHour":{"pct":15},"sevenDay":{"pct":20}}}]}
        """#.utf8))
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        store._test_claudeSwapFetch = { _ in accounts }
        store._test_claudeGrantRefresh = { for await _ in stream {} }
        #expect(await store.refreshClaudeSwapAccounts(generation: nil))
        #expect(store.claudeSwapAccounts?.count == 1)
        #expect(store.snapshot(for: .claude)?.primary?.usedPercent == 15)
        let background = try #require(store.claudeGrantRefreshTask)
        #expect(await store.refreshClaudeSwapAccounts(generation: nil))
        continuation.finish()
        await background.value
        #expect(store.claudeGrantRefreshTask == nil)
        await store.widgetSnapshotPersistTask?.value
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTMETER_CHURN_TEST"] == "1"))
    func coalescesSyntheticClaudeWrites() async throws {
        let store = try self.makeStore()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".claude-swap-backup")
        for path in [root.appendingPathComponent("cache"), home.appendingPathComponent(".claude/usage-by-account")] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        let mode = root.appendingPathComponent("umbrella-mode.json")
        try Data("{}".utf8).write(to: mode)
        store.startClaudeSwapStateWatch(home: home)
        try await Task.sleep(for: .milliseconds(100))

        func writeFor(seconds: Int) async throws {
            let writer = Process()
            writer.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            writer.arguments = ["-c", """
            import os, sys, time
            path = sys.argv[1]
            end = time.monotonic() + int(sys.argv[2])
            revision = 0
            while time.monotonic() < end:
                with open(path + ".pending", "w") as stream:
                    stream.write(str(revision))
                os.replace(path + ".pending", path)
                revision += 1
                time.sleep(0.01)
            """, mode.path, String(seconds)]
            let status = try await withCheckedThrowingContinuation { (result: CheckedContinuation<Int32, Error>) in
                writer.terminationHandler = { result.resume(returning: $0.terminationStatus) }
                do { try writer.run() } catch { result.resume(throwing: error) }
            }
            try #require(status == 0)
        }

        let clock = ContinuousClock()
        let start = clock.now
        let cpuStart = Darwin.clock()
        try await writeFor(seconds: 12)
        let closed = store.claudeSwapModeRevision
        #expect((1...2).contains(closed))
        store.setClaudeSwapPopoverVisible(true, home: home)
        try await writeFor(seconds: 4)
        let opened = store.claudeSwapModeRevision - closed
        #expect((3...5).contains(opened))
        let elapsed = start.duration(to: clock.now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let cpu = Double(Darwin.clock() - cpuStart) / Double(CLOCKS_PER_SEC)
        print("Claude watch churn: \(closed) closed and \(opened) open updates, "
            + "\(100 * cpu / seconds)% watcher process CPU (separate writer)")
    }

    private func makeStore() throws -> UsageStore {
        let suite = "UsageStoreClaudeSwapTests-\(UUID().uuidString)"
        // Without its own directory this uses the real Application Support store, so samples
        // recorded by one test are read back by the next, and the suite writes into live data.
        let historyDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("plan-utilization-\(UUID().uuidString)", isDirectory: true)
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsStore(
            userDefaults: defaults,
            configStore: testConfigStore(suiteName: suite),
            zaiTokenStore: NoopZaiTokenStore(),
            syntheticTokenStore: NoopSyntheticTokenStore())
        settings.statusChecksEnabled = false
        settings.setProviderEnabled(provider: .claude, metadata: ProviderDefaults.metadata[.claude]!, enabled: true)
        let store = UsageStore(
            fetcher: UsageFetcher(environment: [:]),
            browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings,
            planUtilizationHistoryStore: PlanUtilizationHistoryStore(directoryURL: historyDirectory))
        store._test_widgetSnapshotSaveOverride = { _ in }
        return store
    }
}
