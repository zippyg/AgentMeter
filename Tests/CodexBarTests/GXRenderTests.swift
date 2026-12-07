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

    @Test func rendersOverviewWithGemini() throws {
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-07T09:09:00Z"))
        let ledger = Data(#"{"timestamp":"2026-12-07T08:00:00Z","estimated_usd":1.15}"#.utf8)
        let gx = GXSpendLedger.summarize(data: ledger, monthlyCapUSD: 400, now: now).toUsageSnapshot()
        let session = RateWindow(usedPercent: 42, windowMinutes: 300,
                                 resetsAt: now.addingTimeInterval(261 * 60), resetDescription: nil)
        let weekly = RateWindow(usedPercent: 65, windowMinutes: 10080,
                                resetsAt: now.addingTimeInterval(3 * 86400), resetDescription: nil)
        let state = UsagePoolPresentation(overflowConfiguration: { nil }, creditCapConfiguration: { nil },
                                          claudeMode: { nil })
        state.update(
            accounts: [.init(id: "claude:cswap:2", displayName: "work-2", weekly: weekly, session: session,
                             measuredAt: now, isActive: true, isCurrentLogin: true)],
            codex: .init(primary: nil, secondary: weekly, updatedAt: now,
                         identity: .init(providerID: .codex, accountEmail: nil, accountOrganization: nil, loginMethod: "pro")),
            sources: [], now: now)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let environment = ["HOME": home.path]
        let ledgerURL = GXSpendLedger.ledgerURL(environment: environment)
        let logDirectory = ledgerURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        state.updateGX(enabled: true, budget: gx.providerCost, environment: environment)
        #expect(state.gxOverview == nil)
        try ledger.write(to: ledgerURL)
        state.updateGX(enabled: false, budget: gx.providerCost, environment: environment)
        #expect(state.gxOverview == nil)
        state.updateGX(enabled: true, budget: gx.providerCost, environment: environment)
        #expect(state.gxOverview?.budget.used == 1.15)
        #expect(state.gxOverview?.billing == nil)
        try Data(GXBillingTests.fixture().utf8).write(to: logDirectory.appendingPathComponent("gx-billing.json"))
        state.updateGX(enabled: true, budget: gx.providerCost, environment: environment)
        #expect(state.gxOverview?.billing?.monthCostUSD == 1.23)
        #expect(state.overviewLogin(.claude)?.session == session)
        #expect(state.overviewLogin(.codex)?.account.weekly == weekly)

        guard let dir = ProcessInfo.processInfo.environment["AGENTMETER_RENDER_DIR"] else { return }
        let view = VStack(alignment: .leading, spacing: 12) {
            UsagePoolPopoverView(state: state).overview
        }
        .frame(width: UsagePoolPopoverView.panelWidth - 2 * UsagePoolPopoverView.panelMargin, alignment: .leading)
        .padding(.horizontal, UsagePoolPopoverView.panelMargin)
        .padding(.vertical, 12)
        .font(.system(size: 14)).monospacedDigit()
        .foregroundStyle(.primary)
        try Self.render(view, in: dir, filename: "overview-gemini")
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
