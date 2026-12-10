import CodexBarCore
import Foundation

/// `agentmeter-usage.json`: This Mac's token and cost analytics for other local tools. Limits stay
/// in `agentmeter-summary.json`; this file holds the 30-day totals shown in Analytics.
/// Daily counters and display names only, written private (0600) like the summary.
struct AgentMeterUsageExport: Codable, Equatable {
    struct Row: Codable, Equatable {
        let label: String
        let tokens: Int
        let costUSD: Double

        private enum CodingKeys: String, CodingKey {
            case label, tokens, costUSD
        }

        func encode(to encoder: any Encoder) throws {
            let sensitive = self.label.contains("@")
                || self.label.range(
                    of: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}",
                    options: [.regularExpression, .caseInsensitive]) != nil
                || AgentMeterSnapshotSecurity.containsSensitiveMaterial(Data(self.label.utf8))
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(sensitive ? "Redacted" : self.label, forKey: .label)
            try container.encode(self.tokens, forKey: .tokens)
            try container.encode(self.costUSD, forKey: .costUSD)
        }
    }

    struct Scope: Codable, Equatable {
        let tokens: Int
        let costUSD: Double
        let todayTokens: Int
        let todayCostUSD: Double
        let byUser: [Row]
        let bySubscription: [Row]
        let topModels: [Row]
        let tokenTypes: [Row]
        /// Oldest first, one value per day, summed across users.
        let dailyTokens: [Int]
        let byEngine: [Row]?
        let dailyGemini: GXAnalytics.History?

        init(_ model: AllAccountsDashboardModel) {
            func rows(_ rows: [AllAccountsDashboardModel.Row]) -> [Row] {
                rows.map { Row(label: $0.label, tokens: $0.tokens, costUSD: $0.cost) }
            }
            self.tokens = model.tokens
            self.costUSD = model.cost
            self.todayTokens = model.todayTokens
            self.todayCostUSD = model.todayCost
            self.byUser = rows(model.sources.filter { !$0.id.hasPrefix("failed-") })
            self.bySubscription = rows(model.subscriptions)
            self.topModels = rows(model.models)
            self.tokenTypes = rows(model.tokenTypes)
            self.dailyTokens = model.days.map { $0.values.reduce(0, +) }
            self.byEngine = rows(model.engines)
            self.dailyGemini = model.geminiHistory
        }
    }

    static let schemaVersion = 1
    static let filename = "agentmeter-usage.json"

    let schemaVersion: Int
    let generatedAt: Date
    let windowDays: Int
    let all: Scope?
    let claude: Scope?
    let codex: Scope?
    let gemini: Scope?

    static func defaultURL() -> URL {
        AgentMeterSnapshotStore.defaultURL().deletingLastPathComponent()
            .appendingPathComponent(self.filename, isDirectory: false)
    }

    func write(to url: URL = Self.defaultURL()) throws {
        try AgentMeterFileSecurity.ensurePrivateDirectory(url.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(self)
        guard !AgentMeterSnapshotSecurity.containsSensitiveMaterial(data) else {
            throw AgentMeterSnapshotStoreError.sensitiveMaterialDetected
        }
        try data.write(to: url, options: [.atomic])
        try AgentMeterFileSecurity.applyPrivateFilePermissions(url)
    }
}

enum AgentMeterUsageExportWriter {
    private static let queue = DispatchQueue(label: "com.zain.agentmeter.usage-export", qos: .utility)

    static func enqueue(_ write: @escaping @Sendable () -> Void) {
        self.queue.async(execute: write)
    }
}

extension UsageStore {
    nonisolated static func readOwnCostSources(
        directory: URL, now: Date, user: String = NSUserName()) -> [SharedCostUsage.Source]
    {
        let url = SharedCostUsage.defaultURL(user: user, directory: directory)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let aggregate = try? SharedCostUsage.read(at: url), aggregate.user == user else { return [] }
        return aggregate.engines.filter { SharedCostUsage.includesEngine($0.engine) }.map {
            .init(user: user, usage: $0, stale: now.timeIntervalSince(aggregate.generatedAt) > SharedCostUsage.maxAge
                || now.timeIntervalSince($0.generatedAt) > SharedCostUsage.maxAge)
        }
    }

    var geminiEnabled: Bool { self.enabledProvidersForDisplay().contains(.gx) }

    var enabledSharedCostProviders: Set<UsageProvider> {
        Set(SharedCostUsage.providers.filter { $0 == .gx ? self.geminiEnabled : self.isEnabled($0) })
    }

    func refreshGeminiUsage(
        now: Date, exportURL: URL = AgentMeterUsageExport.defaultURL(),
        sharedDirectory: URL = SharedCostUsage.directory) async
    {
        let enabled = self.geminiEnabled
        let analytics: GXAnalytics?
        if enabled {
            let url = GXSpendLedger.ledgerURL(environment: self.environmentBase)
            let laneURL = GXSpendLedger.laneLedgerURL(environment: self.environmentBase)
            analytics = await Task.detached(priority: .utility) {
                try? GXSpendLedger.analytics(ledgerURL: url, laneURL: laneURL, now: now)
            }.value
        } else {
            analytics = nil
        }
        guard self.sessionIsActive, !Task.isCancelled, enabled == self.geminiEnabled,
              now >= (self.geminiAnalyticsRefreshedAt ?? .distantPast) else { return }
        self.geminiAnalyticsRefreshedAt = now
        let history = analytics.flatMap { analytics in
            analytics.history.spendLedgerAvailable || analytics.history.laneLedgerAvailable ? analytics.history : nil
        }
        let snapshot = history == nil ? nil : analytics?.tokens
        let previous = self.overviewTokenSnapshots[.gx]
        let changed = self.geminiHistory != history || previous?.daily != snapshot?.daily
            || previous.map { AllAccountsDashboardModel.dayKey(from: $0.updatedAt) }
                != snapshot.map { AllAccountsDashboardModel.dayKey(from: $0.updatedAt) }
        if changed {
            self.geminiHistory = history
            self.overviewTokenSnapshots[.gx] = snapshot
            self.persistUsageExport(to: exportURL, now: now)
        }
        let hadCachedGemini = self.cachedOwnCostSources.contains { $0.usage.engine == "gemini" }
        guard self.settings.costUsageEnabled,
              changed || (history == nil && hadCachedGemini) || self.sharedCostExportFailures.contains(.gx)
        else { return }
        do {
            _ = try await SharedCostUsageExchange.shared.publish(
                provider: .gx, snapshot: snapshot, gemini: history,
                directory: sharedDirectory, now: now, enabledProviders: self.enabledSharedCostProviders)
            self.cachedOwnCostSources.removeAll { $0.usage.engine == "gemini" }
            self.sharedCostExportFailures.remove(.gx)
        } catch {
            self.sharedCostExportFailures.insert(.gx)
        }
    }

    /// This user's own snapshots plus every other user's shared daily counters.
    func allAccountsUsageSources(now: Date) -> [SharedCostUsage.Source] {
        let enabled = self.enabledSharedCostProviders
        let engines = Set(enabled.map(SharedCostUsage.engineName(for:)))
        return enabled.sorted { $0.rawValue < $1.rawValue }.compactMap { provider -> SharedCostUsage.Source? in
            guard let snapshot = self.overviewTokenSnapshots[provider] else {
                if provider == .gx, self.geminiAnalyticsRefreshedAt != nil { return nil }
                return self.cachedOwnCostSources.first { $0.usage.engine == SharedCostUsage.engineName(for: provider) }.map {
                    .init(user: $0.user, usage: $0.usage,
                          stale: $0.stale || now.timeIntervalSince($0.usage.generatedAt) > SharedCostUsage.maxAge)
                }
            }
            return .init(
                user: NSUserName(),
                usage: .init(provider: provider, snapshot: snapshot, gemini: provider == .gx ? self.geminiHistory : nil),
                stale: provider != .gx && now.timeIntervalSince(snapshot.updatedAt) > SharedCostUsage.maxAge)
        } + self.importedCostSources.filter { $0.usage.engine != "gemini" || engines.contains("gemini") }
    }

    /// Attribution key -> subscription name ("work-1", "Personal"), from the claude-swap cards.
    func claudeSubscriptionLabels() -> [String: String] {
        let keys = ClaudeSwapUsage.accountKeys()
        var labels: [String: String] = [:]
        for account in self.claudeSwapAccounts ?? [] {
            guard let number = account.accountID.flatMap({ Int($0.replacingOccurrences(of: "cswap:", with: "")) })
            else { continue }
            let label = account.accountDisplayHint ?? "Account \(number)"
            for key in keys[number] ?? ["slot:\(number)"] {
                labels[key] = label
            }
        }
        return labels
    }

    func makeUsageExport(now: Date = Date()) -> AgentMeterUsageExport {
        let sources = self.allAccountsUsageSources(now: now)
        let labels = self.claudeSubscriptionLabels()
        let keyGroups = Array(ClaudeSwapUsage.accountKeys().values)
        func scope(_ scope: AllAccountsDashboardModel.Scope) -> AgentMeterUsageExport.Scope? {
            AllAccountsDashboardModel.make(
                sources: sources, scope: scope, exportFailures: self.sharedCostExportFailures,
                accountLabels: labels, accountKeyGroups: keyGroups, now: now).map(AgentMeterUsageExport.Scope.init)
        }
        return AgentMeterUsageExport(
            schemaVersion: AgentMeterUsageExport.schemaVersion, generatedAt: now, windowDays: 30,
            all: scope(.overview), claude: scope(.claude), codex: scope(.codex), gemini: scope(.gemini))
    }

    func persistUsageExport(to url: URL = AgentMeterUsageExport.defaultURL(), now: Date = Date()) {
        guard self.settings.costUsageEnabled else { return }
        let export = self.makeUsageExport(now: now)
        AgentMeterUsageExportWriter.enqueue {
            try? export.write(to: url)
        }
    }
}
