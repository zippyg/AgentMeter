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
        let suite = "GXRenderTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(
            userDefaults: defaults, configStore: testConfigStore(suiteName: suite),
            zaiTokenStore: NoopZaiTokenStore(), syntheticTokenStore: NoopSyntheticTokenStore())
        settings.statusChecksEnabled = false
        settings.refreshFrequency = .manual
        try settings.setProviderEnabled(
            provider: .gx, metadata: #require(ProviderDefaults.metadata[.gx]), enabled: true)
        let store = UsageStore(
            fetcher: UsageFetcher(environment: [:]), browserDetection: BrowserDetection(cacheTTL: 0),
            settings: settings, startupBehavior: .testing, environmentBase: [:])
        let controller = StatusItemController(
            store: store, settings: settings, account: AccountInfo(email: nil, plan: nil),
            updater: DisabledUpdaterController(), preferencesSelection: PreferencesSelection(), statusBar: .system)
        defer { controller.releaseStatusItemsForTesting() }

        let synthetic = """
        {"timestamp": "\(ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600)))", "estimated_usd": 0.56}
        {"timestamp": "\(ISO8601DateFormatter().string(from: Date().addingTimeInterval(-90000)))", "estimated_usd": 0.32}
        """
        let data = try env["AGENTMETER_GX_LEDGER"].map { try Data(contentsOf: URL(fileURLWithPath: $0)) }
            ?? Data(synthetic.utf8)
        let summary = GXSpendLedger.summarize(data: data, monthlyCapUSD: 400)
        let model = try #require(controller.menuCardModel(for: .gx, snapshotOverride: summary.toUsageSnapshot()))
        #expect(model.metrics.isEmpty == false)
        #expect(model.providerCost == nil)

        guard let dir = env["AGENTMETER_RENDER_DIR"] else { return }
        let view = UsageMenuCardView(model: model, width: 320)
            .frame(width: 320)
            .background(Color(nsColor: .windowBackgroundColor))
        for scheme in [ColorScheme.dark, .light] {
            let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme))
            renderer.scale = 2
            let image = try #require(renderer.nsImage)
            let tiff = try #require(image.tiffRepresentation)
            let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("gx-card-\(scheme).png"))
        }
    }
}
