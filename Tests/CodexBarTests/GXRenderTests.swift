import AppKit
import CodexBarCore
import SwiftUI
import Testing
@testable import AgentMeter

/// Builds the Gemini API (gx) menu card from a ledger. With AGENTMETER_RENDER_DIR=/path it writes
/// light and dark PNGs of the card for visual review; AGENTMETER_GX_LEDGER=/path renders a real ledger.
@MainActor
struct GXRenderTests {
    @Test
    func `gx card shows monthly spend against the cap`() throws {
        let env = ProcessInfo.processInfo.environment
        let metadata = try #require(ProviderDefaults.metadata[.gx])
        let synthetic = """
        {"timestamp": "\(ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600)))", "estimated_usd": 0.56}
        {"timestamp": "\(ISO8601DateFormatter().string(from: Date().addingTimeInterval(-90000)))", "estimated_usd": 0.32}
        """
        let data = try env["AGENTMETER_GX_LEDGER"].map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
            ?? Data(synthetic.utf8)
        let summary = GXSpendLedger.summarize(data: data, monthlyCapUSD: 400)
        let model = UsageMenuCardView.Model.make(.init(
            provider: .gx, metadata: metadata, snapshot: summary.toUsageSnapshot(),
            credits: nil, creditsError: nil, dashboard: nil, dashboardError: nil, tokenSnapshot: nil, tokenError: nil,
            account: AccountInfo(email: nil, plan: nil), isRefreshing: false, lastError: nil,
            usageBarsShowUsed: true, resetTimeDisplayStyle: .countdown, tokenCostUsageEnabled: false,
            showOptionalCreditsAndExtraUsage: true, hidePersonalInfo: false, now: summary.updatedAt))
        #expect(model.metrics.isEmpty == false)
        #expect(model.providerCost == nil)

        guard let dir = env["AGENTMETER_RENDER_DIR"] else { return }
        let view = UsageMenuCardView(model: model, width: 320)
            .frame(width: 320)
        try Self.render(view, in: dir, filename: "gx-card")
    }

    @Test func rendersGeminiAnalyticsAndOverview() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-07T12:00:00Z"))
        let ledger = Data("""
        {"timestamp":"2026-12-07T08:00:00Z","model":"gemini-4-neon","input_tokens":30211,"cached_tokens":49180,"output_tokens":14696,"estimated_usd":0.32}
        {"timestamp":"2026-12-07T09:00:00Z","model":"gemini-4-neon","input_tokens":37448,"cached_tokens":0,"output_tokens":147,"estimated_usd":0.11,"source":"t3"}
        {"timestamp":"2026-12-06T08:00:00Z","model":"gemini-4-neon","input_tokens":9158,"cached_tokens":0,"output_tokens":2093,"estimated_usd":0.06}
        """.utf8)
        let session = RateWindow(usedPercent: 42, windowMinutes: 300,
                                 resetsAt: now.addingTimeInterval(261 * 60), resetDescription: nil)
        let weekly = RateWindow(usedPercent: 65, windowMinutes: 10080,
                                resetsAt: now.addingTimeInterval(3 * 86400), resetDescription: nil)
        let state = UsagePoolPresentation(overflowConfiguration: { nil }, creditCapConfiguration: { nil },
                                          claudeMode: { nil })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledgerURL = directory.appendingPathComponent("gx-spend.jsonl")
        let logs = directory.appendingPathComponent(".claude/agent-logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data("""
        {"state":"ok","read_at":"2026-12-07T12:00:00Z","windows":{
          "five_hour":{"used":0.42,"resets_at":"2026-12-07T16:21:00Z"},
          "weekly":{"used":0.65,"resets_at":"2026-12-10T12:00:00Z"}
        }}
        """.utf8).write(to: logs.appendingPathComponent("agy-usage.json"))
        let environment = ["AGENTMETER_GX_LEDGER": ledgerURL.path, "HOME": directory.path]
        state.updateGemini(enabled: true, budget: nil, environment: environment)
        #expect(state.tabs.contains(.gemini))
        #expect(state.geminiBudget == nil)
        #expect(state.geminiBilling == nil)
        try ledger.write(to: ledgerURL)
        let gx = try GXSpendLedger.summarize(ledgerURL: ledgerURL, monthlyCapUSD: 400, now: now).toUsageSnapshot()
        state.updateGemini(enabled: true, budget: gx.providerCost, environment: environment)
        #expect(abs((state.geminiBudget?.used ?? 0) - 0.49) < 0.000001)
        #expect(state.geminiBilling == nil)
        try Data(GXBillingTests.fixture().utf8).write(to: directory.appendingPathComponent("gx-billing.json"))
        state.updateGemini(enabled: true, budget: gx.providerCost, environment: environment)
        #expect(state.geminiBilling?.monthCostUSD == 1.23)

        let snapshot = try GXSpendLedger.analyticsSnapshot(ledgerURL: ledgerURL, now: now)
        let day = AllAccountsDashboardModel.dayKey(from: now)
        let sources: [SharedCostUsage.Source] = [(UsageProvider.claude, 11000, "claude-sonnet"), (.codex, 18000, "gpt-codex")].map {
            provider, tokens, model in
            let snapshot = CostUsageTokenSnapshot(
                sessionTokens: nil, sessionCostUSD: nil, last30DaysTokens: nil, last30DaysCostUSD: nil,
                daily: [.init(date: day, inputTokens: tokens, outputTokens: 0, totalTokens: tokens,
                              costUSD: 1, modelsUsed: [model],
                              modelBreakdowns: [.init(modelName: model, costUSD: 1, totalTokens: tokens)])], updatedAt: now)
            return SharedCostUsage.Source(user: NSUserName(), usage: .init(provider: provider, snapshot: snapshot), stale: false)
        } + [.init(user: NSUserName(), usage: .init(provider: .gx, snapshot: snapshot), stale: false)]
        state.update(
            accounts: [.init(id: "claude:cswap:2", displayName: "Fixture seat", weekly: weekly, session: session,
                             measuredAt: now, isActive: true, isCurrentLogin: true)],
            codex: .init(primary: nil, secondary: weekly, updatedAt: now,
                         identity: .init(providerID: .codex, accountEmail: nil, accountOrganization: nil, loginMethod: "pro")),
            sources: sources, now: now)
        let colabReadings = [(hours: -48.0, balance: 2500.0), (-24, 2486), (-16, 2478), (-0.25, 2471.1)].map { sample in
            ColabReading(timestamp: now.addingTimeInterval(sample.hours * 3600),
                         balance: sample.balance, rate: 9.8, assignments: 1)
        }
        let reading = try #require(colabReadings.last)
        let stateURL = directory.appendingPathComponent("state.json")
        try Data("""
        {"model":"Qwen3.8 Flash Next","gpu":"G4","started":\(reading.timestamp.timeIntervalSince1970 - 42 * 60),
        "balance_start":2478,"cap":40}
        """.utf8).write(to: stateURL)
        try FileManager.default.setAttributes([.modificationDate: reading.timestamp], ofItemAtPath: stateURL.path)
        state.colabUsage = ColabUsage(
            status: .current, reading: reading, session: ColabSession.load(from: stateURL, for: reading, now: now),
            history: colabReadings, now: now)
        state.hideNames = true
        #expect(state.overviewLogin(.claude)?.session == session)
        #expect(state.overviewLogin(.codex)?.account.weekly == weekly)
        #expect(state.providerCosts[.gx]?.tokens == 142_933)
        #expect(state.analytics?.engines.map(\.id) == ["claude", "codex", "gemini"])

        let age = "as of \(UsagePoolViewModel.dateText(reading.timestamp, now: now))"
        let popover = UsagePoolPopoverView(state: state)
        let width = UsagePoolPopoverView.panelWidth - 32
        let geminiTab = VStack(alignment: .leading) { popover.gemini }.font(.system(size: 14)).monospacedDigit()
        let gemini = RefreshTestRendering.text(in: geminiTab, width: width)
        let overview = RefreshTestRendering.text(
            in: popover.geminiQuotaCard(state.agyUsage, colab: state.colabUsage), width: width)
        #expect(gemini.contains("Compute units 1% used"))
        #expect(gemini.contains("2,471.1 left of 2,500 · 1 running · 9.8 units/h · ~252 h left"))
        #expect(gemini.contains("Qwen3.8 Flash Next on G4 · 42 min"))
        #expect(gemini.contains(age))
        #expect(gemini.contains("30 days: 28.9 units"))
        #expect(!gemini.contains("2,471.1 units left"))
        #expect(overview.contains("units left · \(age)"))

        let runningColab = state.colabUsage
        let idleReading = ColabReading(timestamp: now, balance: 2499.56, rate: 0, assignments: 0)
        let idleColab = ColabUsage(status: .current, history: [idleReading], now: now)
        state.colabUsage = idleColab
        let idle = RefreshTestRendering.text(
            in: VStack(alignment: .leading) { popover.gemini }.font(.system(size: 14)).monospacedDigit(), width: width)
        #expect(idle.contains("Compute units 0% used"))
        #expect(idle.contains("2,499.56 left of 2,499.56 · Idle"))
        #expect(idle.hasSuffix(idleReading.asOfLabel(now: now)))
        #expect(!idle.contains("Qwen3.8 Flash Next"))
        #expect(!idle.contains("Units used"))
        state.colabUsage = runningColab

        guard let dir = ProcessInfo.processInfo.environment["AGENTMETER_RENDER_DIR"] else { return }
        let output = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for (tab, filename, height) in [
            (UsagePoolViewModel.Tab.gemini, "gemini-tab", 980.0),
            (.spend, "analytics-with-gemini", 1080.0),
            (.overview, "overview", 850.0),
        ] {
            state.tab = tab
            for dark in [true, false] {
                let view = UsagePoolPopoverView(state: state, maxHeight: height)
                    .environment(\.colorScheme, dark ? .dark : .light)
                try UsagePoolPopoverTests.capture(
                    view, size: NSSize(width: UsagePoolPopoverView.panelWidth, height: height), dark: dark,
                    to: output.appendingPathComponent("\(filename)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    private static func render(_ view: some View, in dir: String, filename: String) throws {
        for scheme in [ColorScheme.dark, .light] {
            let renderer = ImageRenderer(content: view
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, scheme))
            renderer.scale = 2
            let image = try #require(renderer.nsImage)
            let tiff = try #require(image.tiffRepresentation)
            let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(filename)-\(scheme).png"))
        }
    }
}
