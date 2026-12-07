import CodexBarMacroSupport
import Foundation

@ProviderDescriptorRegistration
@ProviderDescriptorDefinition
public enum GXProviderDescriptor {
    static func makeDescriptor() -> ProviderDescriptor {
        ProviderDescriptor(
            id: .gx,
            metadata: ProviderMetadata(
                id: .gx,
                displayName: "Gemini API (gx)",
                sessionLabel: "Budget",
                weeklyLabel: "Today",
                opusLabel: nil,
                supportsOpus: false,
                supportsCredits: false,
                creditsHint: "",
                toggleTitle: "Show Gemini API (gx) spend",
                cliName: "gx",
                defaultEnabled: false,
                isPrimaryProvider: false,
                usesAccountFallback: false,
                browserCookieOrder: nil,
                dashboardURL: nil,
                statusPageURL: nil),
            branding: ProviderBranding(
                iconStyle: .gx,
                iconResourceName: "ProviderIcon-gx",
                color: ProviderColor(red: 171 / 255, green: 135 / 255, blue: 234 / 255)),
            tokenCost: ProviderTokenCostConfig(
                supportsTokenCost: false,
                noDataMessage: { "gx spend is read from the local gx-spend.jsonl ledger." }),
            fetchPlan: ProviderFetchPlan(
                sourceModes: [.auto],
                pipeline: ProviderFetchPipeline(resolveStrategies: { _ in [GXLedgerFetchStrategy()] })),
            cli: ProviderCLIConfig(
                name: "gx",
                aliases: ["gemini-api"],
                versionDetector: nil))
    }
}

struct GXLedgerFetchStrategy: ProviderFetchStrategy {
    let id: String = "gx.ledger"
    let kind: ProviderFetchKind = .localProbe

    func isAvailable(_ context: ProviderFetchContext) async -> Bool {
        GXSpendLedger.isAvailable(environment: context.env)
    }

    func fetch(_ context: ProviderFetchContext) async throws -> ProviderFetchResult {
        let usage = try GXSpendLedger.summarize(
            ledgerURL: GXSpendLedger.ledgerURL(environment: context.env),
            monthlyCapUSD: GXSpendLedger.monthlyCapUSD(environment: context.env))
        return self.makeResult(
            usage: usage.toUsageSnapshot(),
            sourceLabel: "local")
    }

    func shouldFallback(on _: Error, context _: ProviderFetchContext) -> Bool {
        false
    }
}
