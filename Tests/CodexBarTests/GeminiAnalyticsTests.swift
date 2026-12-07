import CodexBarCore
import Foundation
import Testing
@testable import AgentMeter

@MainActor
struct GeminiAnalyticsTests {
    @Test func ledgerContributesToEveryWindowAndLocalExportOnlyWhenEnabled() async throws {
        let suite = "GeminiAnalyticsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(
            userDefaults: defaults, configStore: testConfigStore(suiteName: suite),
            zaiTokenStore: NoopZaiTokenStore(), syntheticTokenStore: NoopSyntheticTokenStore())
        settings.costUsageEnabled = true
        let providers = ProviderDefaults.metadata
        for provider in [UsageProvider.claude, .codex, .gx] {
            try settings.setProviderEnabled(provider: provider, metadata: #require(providers[provider]), enabled: true)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = directory.appendingPathComponent("fixture.jsonl")
        let environment = ["AGENTMETER_GX_LEDGER": ledger.path]
        let exportURL = directory.appendingPathComponent(AgentMeterUsageExport.filename)
        func readExport() async throws -> AgentMeterUsageExport {
            await withCheckedContinuation { continuation in
                AgentMeterUsageExportWriter.enqueue { continuation.resume() }
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(AgentMeterUsageExport.self, from: Data(contentsOf: exportURL))
        }
        #expect(GXSpendLedger.ledgerURL(environment: environment).path == ledger.path)
        let store = UsageStore(
            fetcher: UsageFetcher(environment: [:]), browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings, startupBehavior: .testing, environmentBase: environment)
        let calendar = Calendar.current
        let now = try #require(calendar.date(from: .init(year: 2026, month: 12, day: 31, hour: 12)))
        let today = AllAccountsDashboardModel.dayKey(from: now)
        func stamp(_ offset: Int) throws -> String {
            let date = try #require(calendar.date(byAdding: .day, value: offset, to: now))
            return ISO8601DateFormatter().string(from: date)
        }
        let data = try """
        {"timestamp":"\(stamp(0))","model":"gemini-pro","input_tokens":100,"cached_tokens":50,"output_tokens":25,"estimated_usd":1.25,"exit_code":0}
        {"timestamp":"\(stamp(0))","model":"gemini-pro","input_tokens":20,"cached_tokens":10,"output_tokens":5,"estimated_usd":0.25,"unpriced_models":["gemini-utility"],"source":"t3"}
        {"timestamp":"\(stamp(0))","model":"gemini-pro","input_tokens":10,"cached_tokens":4,"output_tokens":1,"estimated_usd":null}
        {"timestamp":"\(stamp(-1))","model":"gemini-flash","input_tokens":30,"cached_tokens":12,"output_tokens":8,"estimated_usd":0.5}
        {"timestamp":"\(stamp(-9))","model":"gemini-flash","input_tokens":30,"cached_tokens":12,"output_tokens":8,"estimated_usd":0.5}
        {"timestamp":"\(stamp(-30))","model":"gemini-flash","input_tokens":30,"cached_tokens":12,"output_tokens":8,"estimated_usd":0.5}
        {"timestamp":"\(stamp(-30))","model":"gemini-failed","input_tokens":null,"cached_tokens":null,"output_tokens":null,"estimated_usd":null,"exit_code":1}
        {"timestamp":"\(stamp(-31))","model":"gemini-flash","input_tokens":30,"cached_tokens":12,"output_tokens":8,"estimated_usd":0.5}
        {"timestamp":"\(stamp(1))","model":"gemini-flash","input_tokens":30,"cached_tokens":12,"output_tokens":8,"estimated_usd":0.5}
        {"timestamp":"\(stamp(0))","model":"invalid","input_tokens":"bad","cached_tokens":0,"output_tokens":0,"estimated_usd":99}
        {"timestamp":"\(stamp(0))","model":"invalid","input_tokens":-5,"cached_tokens":0,"output_tokens":0,"estimated_usd":99}
        {"timestamp":"bad date","model":"invalid","input_tokens":900,"cached_tokens":0,"output_tokens":0,"estimated_usd":99}
        {broken json}
        """
        try Data(data.utf8).write(to: ledger)
        let peers: [(UsageProvider, Int, Int, Int)] = [(.claude, 20, 10, 35), (.codex, 30, 10, 35)]
        for (provider, input, cached, tokens) in peers {
            store.overviewTokenSnapshots[provider] = .init(
                sessionTokens: nil, sessionCostUSD: nil, last30DaysTokens: nil, last30DaysCostUSD: nil,
                daily: [.init(date: today, inputTokens: input, outputTokens: 5, cacheReadTokens: cached,
                              totalTokens: tokens, costUSD: 1, modelsUsed: nil, modelBreakdowns: nil)], updatedAt: now)
        }
        let previous = store.makeUsageExport(now: now)
        await store.refreshGeminiUsage(now: now, exportURL: exportURL)

        let sources = store.allAccountsUsageSources(now: now)
        for (window, tokens, cost) in [
            (AllAccountsDashboardModel.Window.today, 225, 1.5), (.week, 275, 2), (.thirtyDays, 325, 2.5), (.month, 375, 3),
        ] {
            let gemini = try #require(AllAccountsDashboardModel.make(
                sources: sources, scope: .gemini, accountLabels: ["slot:1": "Fixture"], window: window, now: now))
            let all = try #require(AllAccountsDashboardModel.make(sources: sources, window: window, now: now))
            #expect(gemini.tokens == tokens && gemini.cost == cost)
            #expect(gemini.todayTokens == 225 && gemini.todayCost == 1.5)
            #expect(gemini.engines.map(\.id) == ["gemini"])
            #expect(gemini.sources.map(\.label) == ["\(NSUserName()) Gemini"])
            #expect(gemini.subscriptions.isEmpty)
            let callers = gemini.providers.first?.users.first?.accounts ?? []
            #expect(callers.map(\.label) == ["gx", "T3 Code (Neon)"])
            #expect(callers.last?.tokens == 35 && callers.last?.cost == 0.25)
            #expect(callers.reduce(0) { $0 + $1.tokens } == tokens)
            #expect(gemini.unpricedTokens == 50)
            #expect(gemini.unpriced.contains { $0.label == "gemini-failed" } == (window == .month))
            #expect(gemini.models.first { $0.label == "gemini-pro" }?.cost == 1.5)
            #expect(gemini.models.first { $0.label == "gemini-pro" }?.tokens == 225)
            #expect(all.engines.map(\.id) == ["claude", "codex", "gemini"])
            #expect(all.tokens == tokens + 70 && all.cost == cost + 2)
            #expect(all.todayTokens == 295 && all.todayCost == 3.5)
            #expect(all.days.last?.id == today)
            #expect(all.days.last?.values == [35, 35, 225])
            #expect(all.days.last?.costs == [1, 1, 1.5])
            if window == .today {
                #expect(gemini.tokenTypes.map(\.tokens) == [130, 31, 64, 0])
                #expect(gemini.cacheHitRate == 64.0 / 194)
                #expect(all.tokenTypes.map(\.tokens) == [170, 41, 84, 0])
                #expect(all.cacheHitRate == 84.0 / 254)
            }
        }
        let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: now))
        let week = try #require(AllAccountsDashboardModel.make(sources: sources, window: .week, now: now))
        let day = week.days.first { $0.id == AllAccountsDashboardModel.dayKey(from: yesterday) }
        #expect(day?.values == [0, 0, 50] && day?.costs == [0, 0, 0.5])

        let decoded = try await readExport()
        #expect(decoded.gemini?.tokens == 325 && decoded.gemini?.costUSD == 2.5)
        #expect(decoded.gemini?.dailyTokens.last == 225)
        #expect(decoded.all?.tokens == 395)
        #expect(decoded.claude == previous.claude && decoded.codex == previous.codex)

        try settings.setProviderEnabled(provider: .gx, metadata: #require(providers[.gx]), enabled: false)
        #expect(store.makeUsageExport(now: now) == previous)
        #expect(store.allAccountsUsageSources(now: now).map(\.usage.engine) == ["claude", "codex"])
        await store.refreshGeminiUsage(now: now, exportURL: exportURL)
        #expect(store.overviewTokenSnapshots[.gx] == nil)
        #expect(try await readExport() == previous)
    }
}
