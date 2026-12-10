@testable import CodexBarCore
import Foundation
import Testing
@testable import AgentMeter

@Suite(.serialized)
struct PerfBudgetTests {
    private static func elapsedMilliseconds(_ block: () throws -> Void) rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try block()
        let end = DispatchTime.now().uptimeNanoseconds
        return Double(end - start) / 1_000_000.0
    }

    private static func makeTempDir(_ prefix: String) throws -> URL {
        let base: URL = if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty {
            URL(fileURLWithPath: tmp, isDirectory: true)
        } else {
            FileManager.default.temporaryDirectory
        }
        let dir = base.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. Claude JSONL Cost Scanner

    @Test
    func `benchmark claude cost scanner on large synthetic transcript`() throws {
        let dir = try Self.makeTempDir("perf-claude")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("session-large.jsonl")

        let models = [
            "claude-sonnet-4-20250514",
            "claude-opus-4-20250514",
            "claude-haiku-4-5-20251001",
        ]
        var lines: [String] = []
        lines.reserveCapacity(4000)
        // Generate 4000 lines: 2500 assistant usage lines (pairs of streaming chunks + final), 1500 user/tool lines.
        let baseEpoch: TimeInterval = 1_795_000_000 // Nov 2026
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let toolPadding = String(repeating: "x", count: 240)
        for i in 0..<4000 {
            let ts = iso.string(from: Date(timeIntervalSince1970: baseEpoch + Double(i) * 17.345))
            if i % 8 == 0 || i % 8 == 3 || i % 8 == 6 {
                lines.append(#"{"type":"user","timestamp":"\#(ts)","message":{"role":"user","content":"\#(toolPadding)"}}"#)
            } else {
                let msgIdx = i / 2
                let model = models[i % models.count]
                let input = 1200 + (i % 500)
                let cacheRead = 15000 + (i % 4000)
                let cacheCreate = (i % 10 == 0) ? 3000 : 0
                let output = 180 + (i % 300)
                lines.append(
                    #"{"type":"assistant","sessionId":"sess-perf-1","requestId":"req-\#(msgIdx)","timestamp":"\#(ts)","message":{"id":"msg-\#(msgIdx)","model":"\#(model)","usage":{"input_tokens":\#(input),"cache_read_input_tokens":\#(cacheRead),"cache_creation_input_tokens":\#(cacheCreate),"output_tokens":\#(output)}}}"#)
            }
        }
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        try data.write(to: fileURL)

        let since = Date(timeIntervalSince1970: baseEpoch - 86400)
        let until = Date(timeIntervalSince1970: baseEpoch + 100_000)
        let range = CostUsageScanner.CostUsageDayRange(since: since, until: until)
        let pricing = CostUsagePricing.ClaudePricingResolver(catalog: nil, cacheRoot: dir)

        // Warm up
        let warmup = try CostUsageScanner.parseClaudeFileCancellable(
            fileURL: fileURL,
            range: range,
            providerFilter: .all,
            pricingResolver: pricing)
        #expect(warmup.rows.count > 1000)
        #expect(!warmup.days.isEmpty)

        var bestMs = Double.greatestFiniteMagnitude
        var lastCount = 0
        for _ in 0..<3 {
            let ms = try Self.elapsedMilliseconds {
                let res = try CostUsageScanner.parseClaudeFileCancellable(
                    fileURL: fileURL,
                    range: range,
                    providerFilter: .all,
                    pricingResolver: pricing)
                lastCount = res.rows.count
            }
            bestMs = min(bestMs, ms)
        }
        #expect(lastCount == warmup.rows.count)
        print("PERF[claude_jsonl_4000]: best=\(String(format: "%.2f", bestMs))ms rows=\(lastCount) bytes=\(data.count)")
    }

    // MARK: - 2. Codex JSONL Cost Scanner

    @Test
    func `benchmark codex cost scanner on large synthetic rollout`() throws {
        let dir = try Self.makeTempDir("perf-codex")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("rollout-large.jsonl")

        let baseEpoch: TimeInterval = 1_795_000_000
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var lines: [String] = []
        lines.reserveCapacity(4002)
        lines.append(#"{"type":"session_meta","payload":{"id":"perf-codex-session","timestamp":"\#(iso.string(from: Date(timeIntervalSince1970: baseEpoch)))"}}"#)
        lines.append(#"{"type":"turn_context","payload":{"model":"gpt-5.3-codex"}}"#)

        var totalInput = 0
        var totalCached = 0
        var totalOutput = 0
        for i in 0..<4000 {
            let ts = iso.string(from: Date(timeIntervalSince1970: baseEpoch + Double(i) * 12.25))
            if i % 4 == 0 {
                lines.append(#"{"type":"response_item","timestamp":"\#(ts)","payload":{"type":"message","role":"assistant","content":"working step \#(i)"}}"#)
            } else {
                let dIn = 900 + (i % 400)
                let dCached = 600 + (i % 200)
                let dOut = 150 + (i % 250)
                totalInput += dIn
                totalCached += dCached
                totalOutput += dOut
                lines.append(
                    #"{"type":"event_msg","timestamp":"\#(ts)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(totalInput),"cached_input_tokens":\#(totalCached),"output_tokens":\#(totalOutput)},"last_token_usage":{"input_tokens":\#(dIn),"cached_input_tokens":\#(dCached),"output_tokens":\#(dOut)}}}}"#)
            }
        }
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        try data.write(to: fileURL)

        let since = Date(timeIntervalSince1970: baseEpoch - 86400)
        let until = Date(timeIntervalSince1970: baseEpoch + 100_000)
        let range = CostUsageScanner.CostUsageDayRange(since: since, until: until)

        let warmup = try CostUsageScanner.parseCodexFileCancellable(fileURL: fileURL, range: range)
        #expect(warmup.lastTotals?.input == totalInput)
        #expect(warmup.lastTotals?.output == totalOutput)

        var bestMs = Double.greatestFiniteMagnitude
        for _ in 0..<3 {
            let ms = try Self.elapsedMilliseconds {
                let res = try CostUsageScanner.parseCodexFileCancellable(fileURL: fileURL, range: range)
                #expect(res.lastTotals?.input == totalInput)
            }
            bestMs = min(bestMs, ms)
        }
        print("PERF[codex_jsonl_4000]: best=\(String(format: "%.2f", bestMs))ms totalInput=\(totalInput) bytes=\(data.count)")
    }

    // MARK: - 3. Timestamp Parsing

    @Test
    func `benchmark timestamp parsing hot path`() throws {
        let baseEpoch: TimeInterval = 1_795_000_000
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var samples: [String] = []
        samples.reserveCapacity(10_000)
        for i in 0..<10_000 {
            if i % 3 == 0 {
                samples.append("2026-11-\(String(format: "%02d", 1 + (i % 28)))T\(String(format: "%02d:%02d:%02d", (i / 3600) % 24, (i / 60) % 60, i % 60)).123Z")
            } else if i % 3 == 1 {
                samples.append("2026-11-\(String(format: "%02d", 1 + (i % 28)))T\(String(format: "%02d:%02d:%02d", (i / 3600) % 24, (i / 60) % 60, i % 60))+00:00")
            } else {
                samples.append(iso.string(from: Date(timeIntervalSince1970: baseEpoch + Double(i) * 5.5)))
            }
        }

        // Warm up
        var validCount = 0
        for s in samples {
            if CostUsageScanner.dateFromTimestamp(s) != nil, CostUsageScanner.dayKeyFromTimestamp(s) != nil {
                validCount += 1
            }
        }
        #expect(validCount == samples.count)

        let ms = Self.elapsedMilliseconds {
            var count = 0
            for s in samples {
                if CostUsageScanner.dateFromTimestamp(s) != nil, CostUsageScanner.dayKeyFromTimestamp(s) != nil {
                    count += 1
                }
            }
            #expect(count == samples.count)
        }
        print("PERF[timestamp_10000]: elapsed=\(String(format: "%.2f", ms))ms")
    }

    // MARK: - 4. GXSpendLedger & AgyUsage

    @Test
    func `benchmark gx spend ledger full load and append`() throws {
        let dir = try Self.makeTempDir("perf-gx")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledgerURL = dir.appendingPathComponent("gx-spend.jsonl")

        let now = Date(timeIntervalSince1970: 1_796_558_400) // 2026-12-06T12:00:00Z
        var lines: [String] = []
        lines.reserveCapacity(8000)
        for i in 0..<8000 {
            let day = 1 + (i % 6)
            let hour = (i / 60) % 24
            let minute = i % 60
            let second = (i * 7) % 60
            let source = i % 3 == 0 ? "t3" : "gx"
            let engine = i % 4 == 0 ? "agy" : "api"
            let model = i % 2 == 0 ? "gemini-4-neon" : "gemini-2.5-pro"
            lines.append(
                #"{"timestamp":"2026-12-\#(String(format: "%02d", day))T\#(String(format: "%02d:%02d:%02d", hour, minute, second)).123456+00:00","model":"\#(model)","source":"\#(source)","engine":"\#(engine)","input_tokens":4500,"cached_tokens":1200,"output_tokens":350,"estimated_usd":0.025,"unpriced_models":[]}"#)
        }
        let initialData = Data((lines.joined(separator: "\n") + "\n").utf8)
        try initialData.write(to: ledgerURL)

        var coldSummary: GXUsageSnapshot?
        let coldMs = try Self.elapsedMilliseconds {
            coldSummary = try GXSpendLedger.summarize(ledgerURL: ledgerURL, monthlyCapUSD: 400, now: now)
        }
        let coldAnalyticsMs = try Self.elapsedMilliseconds {
            let analytics = try GXSpendLedger.analytics(ledgerURL: ledgerURL, now: now)
            #expect(analytics.history.daily.count >= 6)
        }
        let warmMs = try Self.elapsedMilliseconds {
            for _ in 0..<20 {
                _ = try GXSpendLedger.summarize(ledgerURL: ledgerURL, monthlyCapUSD: 400, now: now)
            }
        }

        // Append 10 new lines and measure incremental update
        var appendedLines: [String] = []
        for i in 0..<10 {
            appendedLines.append(
                #"{"timestamp":"2026-12-06T11:59:\#(String(format: "%02d", i)).000000+00:00","model":"gemini-4-neon","source":"gx","engine":"api","input_tokens":5000,"cached_tokens":1000,"output_tokens":400,"estimated_usd":0.05,"unpriced_models":[]}"#)
        }
        let handle = try FileHandle(forWritingTo: ledgerURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((appendedLines.joined(separator: "\n") + "\n").utf8))
        try handle.close()

        var appendedSummary: GXUsageSnapshot?
        let appendMs = try Self.elapsedMilliseconds {
            appendedSummary = try GXSpendLedger.summarize(ledgerURL: ledgerURL, monthlyCapUSD: 400, now: now)
        }
        let expectedColdCalls = 6000 // 3/4 of 8000 are non-ultra
        #expect(coldSummary?.monthCalls == expectedColdCalls)
        #expect(appendedSummary?.monthCalls == expectedColdCalls + 10)
        #expect(abs((appendedSummary?.monthToDateUSD ?? 0) - (Double(expectedColdCalls) * 0.025 + 0.5)) < 1e-6)
        print(
            "PERF[gx_ledger_8000]: cold_summarize=\(String(format: "%.2f", coldMs))ms " +
                "cold_analytics=\(String(format: "%.2f", coldAnalyticsMs))ms " +
                "warm_20x=\(String(format: "%.2f", warmMs))ms " +
                "append_10_summarize=\(String(format: "%.2f", appendMs))ms bytes=\(initialData.count)")
    }

    @Test
    func `benchmark agy usage decode`() throws {
        let json = Data("""
        {"read_at":"2026-12-10T12:05:00.123456+00:00","state":"ok","windows":{
          "five_hour":{"used":0.42,"resets_at":"2026-12-10T17:00:00+00:00"},
          "weekly":{"used":0.18,"resets_at":"2026-12-17T12:00:00.123456+00:00"}
        }}
        """.utf8)
        let warmup = AgyUsage.decode(json)
        #expect(warmup.state == .ok)

        let ms = Self.elapsedMilliseconds {
            for _ in 0..<2000 {
                let decoded = AgyUsage.decode(json)
                #expect(decoded.state == .ok)
            }
        }
        print("PERF[agy_decode_2000x]: elapsed=\(String(format: "%.2f", ms))ms")
    }

    // MARK: - 5. UsagePoolForecast

    @Test
    func `benchmark usage pool forecast recomputation`() throws {
        let now = Date(timeIntervalSince1970: 1_793_958_600) // 2026-11-06T09:50:00Z
        func window(_ used: Double, offsetHours: Double, minutes: Int = 10080) -> RateWindow {
            RateWindow(
                usedPercent: used,
                windowMinutes: minutes,
                resetsAt: now.addingTimeInterval(offsetHours * 3600),
                resetDescription: nil)
        }
        let claudeAccounts: [UsagePoolForecast.Account] = [
            .init(id: "claude:cswap:1", displayName: "Work-1",
                  weekly: window(65, offsetHours: 81), session: window(14, offsetHours: 4.3, minutes: 300),
                  measuredAt: now, isActive: true),
            .init(id: "claude:cswap:2", displayName: "Work-2",
                  weekly: window(42, offsetHours: 112), session: window(0, offsetHours: 5, minutes: 300),
                  measuredAt: now),
            .init(id: "claude:cswap:3", displayName: "Work-3",
                  weekly: window(78, offsetHours: 38), session: window(30, offsetHours: 2.5, minutes: 300),
                  measuredAt: now),
            .init(id: "claude:cswap:4", displayName: "Work-4",
                  weekly: window(25, offsetHours: 145), session: window(0, offsetHours: 5, minutes: 300),
                  measuredAt: now),
            .init(id: "claude:cswap:5", displayName: "Personal",
                  weekly: window(69, offsetHours: 112), measuredAt: now, isPersonal: true),
        ]
        let codexCredits = try JSONDecoder().decode(CodexResetCredits.self, from: Data("""
        {"available_count":3,"credits":[
          {"id":"reset-1","status":"available","expires_at":"2026-11-06T23:21:00Z"},
          {"id":"reset-2","status":"available","expires_at":"2026-11-30T19:54:00Z"},
          {"id":"reset-3","status":"available","expires_at":"2026-12-01T22:28:00Z"}
        ]}
        """.utf8))
        let codexAccount = try UsagePoolForecast.codexAccount(snapshot: UsageSnapshot(
            primary: nil,
            secondary: window(33, offsetHours: 143),
            codexResetCredits: codexCredits,
            updatedAt: now))
        let claudePace = try UsagePoolForecast.Pace(unitsPerDay: 68, assumption: "bench")
        let codexPace = try UsagePoolForecast.Pace(unitsPerDay: 32, assumption: "bench")

        // Warm up
        let cWarm = try UsagePoolForecast.forecast(provider: .claude, accounts: claudeAccounts, now: now, pace: claudePace)
        let xWarm = try UsagePoolForecast.forecast(provider: .codex, accounts: [codexAccount], now: now, pace: codexPace, credits: codexCredits)
        #expect(!cWarm.comingUp.isEmpty)
        #expect(xWarm.redemptions.count == 3)

        let ms = try Self.elapsedMilliseconds {
            for _ in 0..<50 {
                _ = try UsagePoolForecast.forecast(provider: .claude, accounts: claudeAccounts, now: now, pace: claudePace)
                _ = try UsagePoolForecast.forecast(provider: .codex, accounts: [codexAccount], now: now, pace: codexPace, credits: codexCredits)
            }
        }
        print("PERF[forecast_50x]: elapsed=\(String(format: "%.2f", ms))ms per_pair=\(String(format: "%.2f", ms / 50.0))ms")
    }

    // MARK: - 6. Analytics Aggregation (AllAccountsDashboardModel)

    private static func makeSyntheticSources(now: Date) -> [SharedCostUsage.Source] {
        let cal = Calendar.current
        let dayKeys: [String] = (0..<30).reversed().map { offset in
            let d = cal.date(byAdding: .day, value: -offset, to: now) ?? now
            return AllAccountsDashboardModel.dayKey(from: d)
        }
        let providers: [UsageProvider] = [.claude, .codex, .gx]
        let users = [NSUserName(), "colleague"]
        var result: [SharedCostUsage.Source] = []
        for user in users {
            for provider in providers {
                let entries: [CostUsageDailyReport.Entry] = dayKeys.enumerated().map { idx, day in
                    let base = 50_000 + idx * 1200
                    let models: [CostUsageDailyReport.ModelBreakdown] = [
                        .init(modelName: "\(provider.rawValue)-model-a", costUSD: 2.5, totalTokens: base / 2),
                        .init(modelName: "\(provider.rawValue)-model-b", costUSD: 1.5, totalTokens: base / 4),
                        .init(modelName: "\(provider.rawValue)-model-c", costUSD: 0.75, totalTokens: base / 4),
                    ]
                    let accounts: [CostUsageDailyReport.ModelBreakdown]? = provider == .claude
                        ? [
                            .init(modelName: "slot:1", costUSD: 2.0, totalTokens: base / 2),
                            .init(modelName: "slot:2", costUSD: 1.5, totalTokens: base / 4),
                            .init(modelName: "acct:abcdef123456", costUSD: 1.25, totalTokens: base / 4),
                        ]
                        : nil
                    return CostUsageDailyReport.Entry(
                        date: day,
                        inputTokens: base / 5,
                        outputTokens: base / 5,
                        cacheReadTokens: base / 2,
                        cacheCreationTokens: base / 10,
                        totalTokens: base,
                        requestCount: 40 + idx,
                        costUSD: 4.75,
                        modelsUsed: models.map(\.modelName),
                        modelBreakdowns: models,
                        accountBreakdowns: accounts)
                }
                let snapshot = CostUsageTokenSnapshot(
                    sessionTokens: entries.last?.totalTokens,
                    sessionCostUSD: entries.last?.costUSD,
                    last30DaysTokens: entries.reduce(0) { $0 + ($1.totalTokens ?? 0) },
                    last30DaysCostUSD: entries.reduce(0) { $0 + ($1.costUSD ?? 0) },
                    daily: entries,
                    updatedAt: now)
                result.append(.init(user: user, usage: .init(provider: provider, snapshot: snapshot), stale: false))
            }
        }
        return result
    }

    @Test
    func `benchmark analytics aggregation across all scopes`() throws {
        let now = Date(timeIntervalSince1970: 1_796_558_400)
        let sources = Self.makeSyntheticSources(now: now)
        let labels = ["slot:1": "Work-1", "slot:2": "Work-2", "acct:abcdef123456": "Work-3"]
        let groups = [["slot:1"], ["slot:2"], ["slot:3", "acct:abcdef123456"]]

        let warmup = try #require(AllAccountsDashboardModel.make(
            sources: sources, scope: .overview, accountLabels: labels, accountKeyGroups: groups, now: now))
        #expect(warmup.days.count == 30)
        #expect(warmup.tokens > 0)

        let ms = Self.elapsedMilliseconds {
            for _ in 0..<50 {
                for scope in AllAccountsDashboardModel.Scope.allCases {
                    _ = AllAccountsDashboardModel.make(
                        sources: sources, scope: scope, accountLabels: labels, accountKeyGroups: groups, now: now)
                }
            }
        }
        print("PERF[analytics_50x_4scopes]: elapsed=\(String(format: "%.2f", ms))ms per_full_pass=\(String(format: "%.2f", ms / 50.0))ms")
    }

    // MARK: - 7. Popover & Menu Model Building (UsagePoolPresentation)

    @Test @MainActor
    func `benchmark usage pool presentation update closed vs open`() throws {
        let now = Date(timeIntervalSince1970: 1_796_558_400)
        let sources = Self.makeSyntheticSources(now: now)
        let labels = ["slot:1": "Work-1", "slot:2": "Work-2", "slot:3": "Work-3"]
        let groups = [["slot:1"], ["slot:2"], ["slot:3", "acct:abcdef123456"]]

        func window(_ used: Double, offsetHours: Double, minutes: Int = 10080) -> RateWindow {
            RateWindow(
                usedPercent: used,
                windowMinutes: minutes,
                resetsAt: now.addingTimeInterval(offsetHours * 3600),
                resetDescription: nil)
        }
        let claudeAccounts: [UsagePoolForecast.Account] = [
            .init(id: "claude:cswap:1", displayName: "Work-1",
                  weekly: window(65, offsetHours: 81), session: window(14, offsetHours: 4.3, minutes: 300),
                  measuredAt: now, isActive: true),
            .init(id: "claude:cswap:2", displayName: "Work-2",
                  weekly: window(42, offsetHours: 112), session: window(0, offsetHours: 5, minutes: 300),
                  measuredAt: now),
            .init(id: "claude:cswap:3", displayName: "Work-3",
                  weekly: window(78, offsetHours: 38), session: window(30, offsetHours: 2.5, minutes: 300),
                  measuredAt: now),
            .init(id: "claude:cswap:4", displayName: "Personal",
                  weekly: window(69, offsetHours: 112), measuredAt: now, isPersonal: true),
        ]
        let codexSnapshot = UsageSnapshot(
            primary: window(25, offsetHours: 3.5, minutes: 300),
            secondary: window(33, offsetHours: 143, minutes: 10080),
            updatedAt: now)

        let state = UsagePoolPresentation(
            overflowConfiguration: { nil },
            creditCapConfiguration: { nil },
            fileExists: { _ in false },
            claudeMode: { nil })

        let closedMs = Self.elapsedMilliseconds {
            for _ in 0..<50 {
                state.update(
                    accounts: claudeAccounts,
                    codex: codexSnapshot,
                    sources: [],
                    labels: labels,
                    accountKeyGroups: groups,
                    now: now,
                    includePanelDetails: false)
            }
        }
        let openMs = Self.elapsedMilliseconds {
            for _ in 0..<50 {
                state.update(
                    accounts: claudeAccounts,
                    codex: codexSnapshot,
                    sources: sources,
                    labels: labels,
                    accountKeyGroups: groups,
                    now: now,
                    includePanelDetails: true)
            }
        }
        #expect(state.accounts.count == 4)
        #expect(state.model.claude != nil)
        print(
            "PERF[presentation_50x]: closed=\(String(format: "%.2f", closedMs))ms (\(String(format: "%.2f", closedMs / 50.0))ms/op) " +
                "open=\(String(format: "%.2f", openMs))ms (\(String(format: "%.2f", openMs / 50.0))ms/op)")
    }

    // MARK: - 8. In-Process Host Process Scan (LiveAgentCount)

    @Test
    func `benchmark in-process host process scan`() throws {
        let warmup = try #require(LiveAgentCount.readHostProcessesInProcess())
        #expect(!warmup.isEmpty)

        let ms = Self.elapsedMilliseconds {
            for _ in 0..<20 {
                let list = LiveAgentCount.readHostProcessesInProcess()
                #expect(list?.isEmpty == false)
            }
        }
        print("PERF[live_agents_sysctl_20x]: elapsed=\(String(format: "%.2f", ms))ms per_scan=\(String(format: "%.2f", ms / 20.0))ms procs=\(warmup.count)")
    }
}
