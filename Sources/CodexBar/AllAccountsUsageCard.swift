import Charts
import CodexBarCore
import SwiftUI

struct AllAccountsDashboardModel: Equatable {
    enum Window: String, CaseIterable, Identifiable {
        case today = "Today", week = "7d", thirtyDays = "30d", month = "This month"
        var id: String { self.rawValue }

        func start(now: Date) -> Date {
            let calendar = Calendar.current
            switch self {
            case .today: return calendar.startOfDay(for: now)
            case .month: return calendar.dateInterval(of: .month, for: now)?.start ?? now
            case .week: return calendar.date(byAdding: .day, value: -6, to: now) ?? now
            case .thirtyDays: return calendar.date(byAdding: .day, value: -29, to: now) ?? now
            }
        }

        /// How the readout names the whole range when no day is picked.
        var rangeTitle: String {
            switch self {
            case .today: "Today"
            case .week: "Last 7 days"
            case .thirtyDays: "Last 30 days"
            case .month: "This month"
            }
        }
    }

    enum Scope: String, CaseIterable {
        case overview, claude, codex, gemini

        var engines: Set<String> {
            self == .overview ? Set(Self.allCases.dropFirst().map(\.rawValue)) : [self.rawValue]
        }

        var title: String {
            switch self {
            case .overview: "This Mac · All accounts"
            case .claude: "This Mac · Claude"
            case .codex: "This Mac · Codex"
            case .gemini: "This Mac · Gemini"
            }
        }
    }

    static func engineLabel(_ engine: String) -> String {
        switch engine {
        case "claude": "Claude"
        case "gemini": "Gemini"
        default: "Codex"
        }
    }

    struct Row: Equatable, Identifiable {
        let id: String
        let label: String
        let tokens: Int
        let cost: Double
        var engine: String = ""
        var shade: Int = 0
        var status: String? = nil
        var privateLabel: String? = nil
    }

    struct ProviderDetail: Equatable, Identifiable {
        var id: String { self.row.id }
        let row: Row
        let users: [UserDetail]
        let models: [Row]
    }

    struct UserDetail: Equatable, Identifiable {
        var id: String { self.row.id }
        let row: Row
        let accounts: [Row]
        var accountModels: [String: [Row]] = [:]
    }

    struct Day: Equatable, Identifiable {
        let id: String
        let values: [Int]
        var costs: [Double] = []
        var calls: [Int?] = []
        var gemini: [GXAnalytics.Day?] = []
    }

    enum ChartMetric: String, CaseIterable, Identifiable {
        case tokens = "Tokens", calls = "Calls", cost = "Cost"
        var id: Self { self }
    }

    struct ChartSeries: Identifiable {
        enum GeminiMode { case ultra, api, overflow }
        var id: String { self.row.id }
        let row: Row
        let index: Int
        var mode: GeminiMode? = nil

        func value(on day: Day, metric: ChartMetric) -> Double? {
            if let mode, let stats = day.gemini[safe: self.index] ?? nil {
                let total = mode == .ultra ? stats.ultra : stats.api
                let overflow = mode == .api ? stats.overflow : .init()
                let value = mode == .overflow ? stats.overflow : total
                switch metric {
                case .tokens: return Double(value.tokens - overflow.tokens)
                case .calls: return Double(value.count - overflow.count)
                case .cost: return max(0, value.costUSD - overflow.costUSD)
                }
            }
            switch metric {
            case .tokens: return Double(day.values[safe: self.index] ?? 0)
            case .calls: return (day.calls[safe: self.index] ?? nil).map(Double.init)
            case .cost: return day.costs[safe: self.index] ?? 0
            }
        }
    }

    let scope: Scope
    let tokens: Int
    let cost: Double
    let todayTokens: Int
    let todayCost: Double
    let days: [Day]
    let sources: [Row]
    let engines: [Row]
    let tokenTypes: [Row]
    let models: [Row]
    var subscriptions: [Row] = []
    var window: Window = .thirtyDays
    var providers: [ProviderDetail] = []
    /// Models with tokens but no rate, so their cost counts as zero. Never silently missing.
    var unpriced: [Row] = []
    var geminiHistory: GXAnalytics.History?

    var chartSeries: [ChartSeries] {
        self.sources.enumerated().flatMap { index, row -> [ChartSeries] in
            guard !row.id.hasPrefix("failed-") else { return [] }
            guard self.days.contains(where: { ($0.gemini[safe: index] ?? nil) != nil }) else {
                return [ChartSeries(row: row, index: index)]
            }
            return [(ChartSeries.GeminiMode.ultra, "Ultra", 0), (.api, "API", 1), (.overflow, "API overflow", 2)]
                .filter { mode, _, _ in
                    mode != .overflow || self.days.contains { ($0.gemini[safe: index] ?? nil)?.overflow.count ?? 0 > 0 }
                }
                .map { mode, name, shade in
                    let split = Row(id: "\(row.id)-\(shade)", label: "\(row.label) \(name)", tokens: 0, cost: 0,
                                    engine: row.engine, shade: shade, privateLabel: row.privateLabel.map { "\($0) \(name)" })
                    return ChartSeries(row: split, index: index, mode: mode)
                }
        }
    }


    /// Share of prompt tokens served from cache: cache read over uncached input, cache read and cache write.
    var cacheHitRate: Double? {
        let prompt = self.tokenTypes.filter { $0.id != "output" }.reduce(0) { $0 + $1.tokens }
        let read = self.tokenTypes.first { $0.id == "read" }?.tokens ?? 0
        return prompt > 0 ? Double(read) / Double(prompt) : nil
    }

    var unpricedTokens: Int { self.unpriced.reduce(0) { $0 + $1.tokens } }

    /// Chronological day keys. The chart pins its categorical x scale to these so a highlight mark
    /// drawn before the bars can never move its day to the front.
    var chartDomain: [String] { self.days.map(\.id) }

    var heightFingerprint: String {
        ([self.scope.rawValue, String(self.models.count), String(self.subscriptions.count)]
            + self.sources.map { "\($0.id):\($0.status ?? "")" })
            .joined(separator: "|")
    }

    static func dayKey(from date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return FastISO8601Timestamp.formatDayKey(
            year: parts.year ?? 1970,
            month: parts.month ?? 1,
            day: parts.day ?? 1)
    }

    private struct ResolvedKeyGroup {
        let keys: [String]
        let identity: String
        let hasAccountFingerprint: Bool
    }

    private static func buildKeyGroupLookup(_ groups: [[String]]) -> [String: ResolvedKeyGroup] {
        var lookup: [String: ResolvedKeyGroup] = [:]
        for group in groups {
            let sorted = group.sorted()
            let resolved = ResolvedKeyGroup(
                keys: sorted,
                identity: sorted.joined(separator: "|"),
                hasAccountFingerprint: sorted.contains { $0.hasPrefix("acct:") })
            for key in group where lookup[key] == nil {
                lookup[key] = resolved
            }
        }
        return lookup
    }

    static func make(
        sources: [SharedCostUsage.Source],
        scope: Scope = .overview,
        exportFailures: Set<UsageProvider> = [],
        accountLabels: [String: String] = [:],
        accountKeyGroups: [[String]] = [],
        privateAccountLabels: [String: String] = [:],
        window: Window = .thirtyDays,
        now: Date = Date()) -> Self?
    {
        let sources = sources.filter { scope.engines.contains($0.usage.engine) }.sorted {
            ($0.usage.engine, $0.user) < ($1.usage.engine, $1.user)
        }
        let localUser = NSUserName()
        let keyGroupLookup = Self.buildKeyGroupLookup(accountKeyGroups)
        var registeredAccounts: [String: Row] = [:]
        if scope.engines.contains("claude") {
            for slot in accountLabels.keys.sorted() where slot.hasPrefix("slot:") {
                guard let label = accountLabels[slot] else { continue }
                let resolved = keyGroupLookup[slot]
                let identity = resolved?.identity ?? slot
                let id = (resolved?.hasAccountFingerprint ?? slot.hasPrefix("acct:")) ? identity : "\(localUser):\(identity)"
                registeredAccounts[identity] = Row(
                    id: "sub-" + id, label: label, tokens: 0, cost: 0,
                    engine: "claude", privateLabel: privateAccountLabels[slot])
            }
        }
        guard !sources.isEmpty || !registeredAccounts.isEmpty else { return nil }
        let calendar = Calendar.current
        let windowStart = window.start(now: now)
        let today = Self.dayKey(from: now)
        let start = Self.dayKey(from: windowStart)
        let sourceReports = sources.map { source -> CostUsageDailyReport in
            guard !source.stale else { return CostUsageDailyReport(data: [], summary: nil) }
            let filtered = source.usage.report.data.filter { $0.date >= start && $0.date <= today }
            guard !filtered.isEmpty else { return CostUsageDailyReport(data: [], summary: nil) }
            // Fast path: when all dates are already unique and already carry explicit totalTokens
            // (Claude/Codex daily reports), avoid rebuilding and sorting every Entry through EntryAccumulator.
            var seenDates = Set<String>(minimumCapacity: filtered.count)
            var needsMerge = false
            for entry in filtered {
                if !seenDates.insert(entry.date).inserted || entry.totalTokens == nil {
                    needsMerge = true
                    break
                }
            }
            if needsMerge {
                return CostUsageDailyReport.merged([.init(data: filtered, summary: nil)])
            }
            var totalTokens = 0
            var sawTokens = false
            var totalCost = 0.0
            var sawCost = false
            for entry in filtered {
                if let t = entry.totalTokens {
                    totalTokens += t
                    sawTokens = true
                }
                if let c = entry.costUSD {
                    totalCost += c
                    sawCost = true
                }
            }
            let summary = CostUsageDailyReport.Summary(
                totalInputTokens: nil,
                totalOutputTokens: nil,
                cacheReadTokens: nil,
                cacheCreationTokens: nil,
                totalTokens: sawTokens ? totalTokens : nil,
                totalCostUSD: sawCost ? totalCost : nil)
            return CostUsageDailyReport(data: filtered, summary: summary)
        }
        let sourceEntryMaps: [[String: CostUsageDailyReport.Entry]] = sourceReports.map { report in
            var map: [String: CostUsageDailyReport.Entry] = [:]
            map.reserveCapacity(report.data.count)
            for entry in report.data where map[entry.date] == nil {
                map[entry.date] = entry
            }
            return map
        }
        var totalAllTokens = 0
        var totalAllCost = 0.0
        for sourceReport in sourceReports {
            totalAllTokens += sourceReport.summary?.totalTokens ?? 0
            totalAllCost += sourceReport.summary?.totalCostUSD ?? 0
        }
        var todayTokens = 0
        var todayCost = 0.0
        for map in sourceEntryMaps {
            if let entry = map[today] {
                todayTokens += entry.totalTokens ?? 0
                todayCost += entry.costUSD ?? 0
            }
        }
        let userNames = Set(sources.map(\.user)).sorted()
        let userIndexByName = Dictionary(uniqueKeysWithValues: userNames.enumerated().map { ($1, $0) })
        let rows = zip(sources, sourceReports).map { source, report -> Row in
            let totals = report.summary
            let failed = source.user == localUser
                && exportFailures.contains { SharedCostUsage.engineName(for: $0) == source.usage.engine }
            let status = [source.stale ? "stale, excluded" : nil, failed ? "export failed" : nil]
                .compactMap { $0 }.joined(separator: " · ")
            return Row(
                id: "\(source.user)-\(source.usage.engine)",
                label: "\(source.user) \(Self.engineLabel(source.usage.engine))",
                tokens: totals?.totalTokens ?? 0, cost: totals?.totalCostUSD ?? 0,
                engine: source.usage.engine, shade: source.user == localUser ? 0 : 1,
                status: status.isEmpty ? nil : status,
                privateLabel: "User \((userIndexByName[source.user] ?? 0) + 1) · \(Self.engineLabel(source.usage.engine))")
        }
        let startOfWindow = calendar.startOfDay(for: windowStart)
        let startOfNow = calendar.startOfDay(for: now)
        let dayCount = calendar.dateComponents([.day], from: startOfWindow, to: startOfNow).day ?? 0
        let histories = sources.map { $0.stale ? nil : $0.usage.gemini }
        let geminiBySource = histories.map { history in
            Dictionary(history?.daily.map { ($0.date, $0) } ?? [], uniquingKeysWith: { first, _ in first })
        }
        let days = (0...max(0, dayCount)).map { offset -> Day in
            let date = calendar.date(byAdding: .day, value: offset, to: startOfWindow) ?? now
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            let key = FastISO8601Timestamp.formatDayKey(
                year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
            let entries = sourceEntryMaps.map { $0[key] }
            let gemini = histories.indices.map { index in
                histories[index]?.spendLedgerAvailable == true ? geminiBySource[index][key] ?? .init(date: key) : nil
            }
            return Day(id: key, values: entries.map { $0?.totalTokens ?? 0 }, costs: entries.map { $0?.costUSD ?? 0 },
                       calls: entries.map { $0?.requestCount }, gemini: gemini)
        }
        // Codex includes cached tokens in input. Claude and Gemini report uncached input.
        var tokenTotals = (input: 0, read: 0, write: 0, output: 0)
        for (source, sourceReport) in zip(sources, sourceReports) {
            for entry in sourceReport.data {
                let read = entry.cacheReadTokens ?? 0
                let input = entry.inputTokens ?? 0
                tokenTotals.input += source.usage.engine == "codex" ? max(0, input - read) : input
                tokenTotals.read += read
                tokenTotals.write += entry.cacheCreationTokens ?? 0
                tokenTotals.output += entry.outputTokens ?? 0
            }
        }
        // Per source and before any merge: merging an unpriced row into a priced one would hide it.
        var unpricedTotals: [String: Int] = [:]
        for source in sources where !source.stale {
            for entry in source.usage.report.data where entry.date >= start && entry.date <= today {
                for model in entry.modelBreakdowns ?? [] where model.costUSD == nil
                    && ((model.totalTokens ?? 0) > 0 || source.usage.engine == "gemini") {
                    unpricedTotals[model.modelName, default: 0] += model.totalTokens ?? 0
                }
            }
        }
        var modelTotals: [String: Row] = [:]
        for sourceReport in sourceReports {
            for entry in sourceReport.data {
                for model in entry.modelBreakdowns ?? [] {
                    let previous = modelTotals[model.modelName]
                    modelTotals[model.modelName] = Row(
                        id: model.modelName, label: model.modelName,
                        tokens: (previous?.tokens ?? 0) + (model.totalTokens ?? 0),
                        cost: (previous?.cost ?? 0) + (model.costUSD ?? 0))
                }
            }
        }
        // Resolve each user's slot keys before merging; fingerprints identify accounts across users.
        var subscriptionTotals = Dictionary(uniqueKeysWithValues: registeredAccounts.values.map { ($0.id, $0) })
        if scope.engines.contains("claude") {
            for (source, sourceReport) in zip(sources, sourceReports) where source.usage.engine == "claude" {
                for entry in sourceReport.data {
                    for account in entry.accountBreakdowns ?? []
                        where (account.totalTokens ?? 0) > 0 || (account.costUSD ?? 0) > 0
                    {
                        let key = account.modelName
                        let canResolve = source.user == localUser || key.hasPrefix("acct:")
                        let resolved = canResolve ? keyGroupLookup[key] : nil
                        let identity = resolved?.identity ?? key
                        let hasAcct = resolved?.hasAccountFingerprint ?? key.hasPrefix("acct:")
                        let subscriptionID = key == "unknown" ? "unknown" :
                            hasAcct ? identity : "\(source.user):\(identity)"
                        let id = "sub-" + subscriptionID
                        let label = canResolve ? accountLabels[key] ?? "Unattributed" :
                            key.hasPrefix("slot:") ? "\(source.user) slot \(key.dropFirst(5))" : "Unattributed"
                        let previous = subscriptionTotals[id]
                        subscriptionTotals[id] = Row(
                            id: id, label: previous?.label ?? label,
                            tokens: (previous?.tokens ?? 0) + (account.totalTokens ?? 0),
                            cost: (previous?.cost ?? 0) + (account.costUSD ?? 0), engine: "claude",
                            privateLabel: previous?.privateLabel ?? (canResolve ? privateAccountLabels[key] : nil))
                    }
                }
            }
        }
        var usedLabels: Set<String> = []
        for id in subscriptionTotals.keys.sorted() {
            guard let row = subscriptionTotals[id] else { continue }
            var label = row.label
            var number = 1
            while !usedLabels.insert(label).inserted {
                number += 1
                label = "\(row.label) (\(number))"
            }
            subscriptionTotals[id] = Row(
                id: row.id, label: label, tokens: row.tokens, cost: row.cost, engine: row.engine, privateLabel: row.privateLabel)
        }
        var sourceRows = rows
        for engine in exportFailures.map(SharedCostUsage.engineName(for:)).sorted()
            where scope.engines.contains(engine)
                && !sources.contains(where: { $0.user == localUser && $0.usage.engine == engine })
        {
            sourceRows.append(Row(
                id: "failed-" + engine, label: "\(localUser) \(Self.engineLabel(engine))",
                tokens: 0, cost: 0, engine: engine, shade: 1, status: "export failed"))
        }
        var engineTokenSums: [String: Int] = [:]
        var engineCostSums: [String: Double] = [:]
        for (source, sourceReport) in zip(sources, sourceReports) {
            engineTokenSums[source.usage.engine, default: 0] += sourceReport.summary?.totalTokens ?? 0
            engineCostSums[source.usage.engine, default: 0] += sourceReport.summary?.totalCostUSD ?? 0
        }
        let engines: [Row] = Scope.allCases.dropFirst().map(\.rawValue).filter { engine in
            scope.engines.contains(engine) && (engine != "gemini" || sources.contains { $0.usage.engine == engine })
        }.map { engine in
            Row(id: engine, label: Self.engineLabel(engine),
                tokens: engineTokenSums[engine] ?? 0, cost: engineCostSums[engine] ?? 0, engine: engine)
        }
        let availableHistories = histories.compactMap { $0 }
        let geminiHistory: GXAnalytics.History? = availableHistories.isEmpty ? nil : .init(
            daily: days.map { day in
                geminiBySource.reduce(into: GXAnalytics.Day(date: day.id)) { sum, source in
                    if let stats = source[day.id] { sum.add(stats) }
                }
            },
            spendLedgerAvailable: availableHistories.contains(where: \.spendLedgerAvailable),
            laneLedgerAvailable: availableHistories.contains(where: \.laneLedgerAvailable),
            skippedSpendLines: availableHistories.reduce(0) { $0 + $1.skippedSpendLines },
            skippedLaneLines: availableHistories.reduce(0) { $0 + $1.skippedLaneLines })
        return Self(
            scope: scope, tokens: totalAllTokens, cost: totalAllCost,
            todayTokens: todayTokens, todayCost: todayCost,
            days: days, sources: sourceRows,
            engines: engines,
            tokenTypes: [
                Row(id: "input", label: "Input", tokens: tokenTotals.input, cost: 0),
                Row(id: "output", label: "Output", tokens: tokenTotals.output, cost: 0),
                Row(id: "read", label: "Cache read", tokens: tokenTotals.read, cost: 0),
                Row(id: "write", label: "Cache write", tokens: tokenTotals.write, cost: 0),
            ],
            models: Array(modelTotals.values.sorted {
                $0.cost == $1.cost ? $0.id < $1.id : $0.cost > $1.cost
            }),
            subscriptions: subscriptionTotals.values.sorted {
                $0.cost == $1.cost ? $0.id < $1.id : $0.cost > $1.cost
            }, window: window,
            providers: Self.providerDetails(
                sources: sources, reports: sourceReports, engines: engines, accountLabels: accountLabels,
                keyGroupLookup: keyGroupLookup, privateAccountLabels: privateAccountLabels,
                registeredAccounts: registeredAccounts, localUser: localUser),
            unpriced: unpricedTotals.map { Row(id: "unpriced-" + $0.key, label: $0.key, tokens: $0.value, cost: 0) }
                .sorted { $0.tokens == $1.tokens ? $0.id < $1.id : $0.tokens > $1.tokens },
            geminiHistory: geminiHistory)
    }

    /// Gemini's account rows are the callers that spent the API key, not logins.
    static func geminiSourceLabel(_ key: String) -> String {
        key == "t3" ? "T3 Code (Neon)" : "gx"
    }

    private static func providerDetails(
        sources: [SharedCostUsage.Source], reports: [CostUsageDailyReport], engines: [Row],
        accountLabels: [String: String], keyGroupLookup: [String: ResolvedKeyGroup], privateAccountLabels: [String: String],
        registeredAccounts: [String: Row], localUser: String) -> [ProviderDetail]
    {
        var userNames = Set(sources.map(\.user))
        if !registeredAccounts.isEmpty { userNames.insert(localUser) }
        let users = userNames.sorted()
        let userIndexByName = Dictionary(uniqueKeysWithValues: users.enumerated().map { ($1, $0) })
        return engines.map { engine in
            let matching = zip(sources, reports).filter { $0.0.usage.engine == engine.id }
            let details = users.compactMap { user -> UserDetail? in
                let owned = matching.filter { $0.0.user == user }
                let localClaude = engine.id == "claude" && user == localUser
                guard !owned.isEmpty || (localClaude && !registeredAccounts.isEmpty) else { return nil }
                let entries = owned.flatMap { $0.1.data }
                let totalTokens = owned.reduce(0) { $0 + ($1.1.summary?.totalTokens ?? 0) }
                let totalCost = owned.reduce(0.0) { $0 + ($1.1.summary?.totalCostUSD ?? 0) }
                let stale = !owned.isEmpty && owned.allSatisfy(\.0.stale)
                let row = Row(
                    id: "\(engine.id):\(user)", label: user,
                    tokens: totalTokens, cost: totalCost, engine: engine.id,
                    status: stale ? "stale, excluded" : nil,
                    privateLabel: "User \((userIndexByName[user] ?? 0) + 1)")
                var accounts: [String: Row] = [:]
                if localClaude {
                    for (identity, account) in registeredAccounts {
                        accounts[identity] = Row(
                            id: "\(row.id):\(identity)", label: account.label,
                            tokens: 0, cost: 0, engine: engine.id, privateLabel: account.privateLabel)
                    }
                }
                var accountModels: [String: [CostUsageDailyReport.ModelBreakdown]] = [:]
                for entry in entries {
                    for account in entry.accountBreakdowns ?? [] {
                        let key = account.modelName
                        let canResolve = engine.id == "claude" && (user == localUser || key.hasPrefix("acct:"))
                        let resolved = canResolve ? keyGroupLookup[key] : nil
                        let identity = resolved?.identity ?? key
                        accountModels["\(row.id):\(identity)", default: []] += account.modelBreakdowns ?? []
                        let previous = accounts[identity]
                        let label = engine.id == "gemini" ? Self.geminiSourceLabel(key) :
                            canResolve ? accountLabels[key] ?? "Unattributed" :
                            key.hasPrefix("slot:") ? "\(user) slot \(key.dropFirst(5))" : "Unattributed"
                        accounts[identity] = Row(
                            id: "\(row.id):\(identity)", label: previous?.label ?? label,
                            tokens: (previous?.tokens ?? 0) + (account.totalTokens ?? 0),
                            cost: (previous?.cost ?? 0) + (account.costUSD ?? 0), engine: engine.id,
                            privateLabel: previous?.privateLabel ?? (engine.id == "gemini" ? label :
                                canResolve ? privateAccountLabels[key] : nil))
                    }
                }
                var accountRows = accounts.keys.sorted().enumerated().map { index, key in
                    let account = accounts[key]!
                    let fallback = "\(engine.label) account \(index + 1)"
                    return Row(id: account.id, label: engine.id == "codex" && accounts.count == 1 ? "Codex account" :
                            account.label == "Unattributed" && key != "unknown" ? fallback : account.label,
                        tokens: account.tokens, cost: account.cost, engine: account.engine,
                        privateLabel: engine.id == "codex" && accounts.count == 1 ? "Codex account" :
                            account.privateLabel ?? (key == "unknown" ? "Unattributed" : fallback))
                }
                let tokens = row.tokens - accountRows.reduce(0) { $0 + $1.tokens }
                let cost = row.cost - accountRows.reduce(0) { $0 + $1.cost }
                // A missing account split is reported as unallocated counters, never assigned to the current login.
                if tokens > 0 || cost > 0.000001 || accountRows.isEmpty {
                    let label = switch engine.id {
                    case "gemini": "Gemini API"
                    case "codex" where accountRows.isEmpty: "Codex account"
                    default: "Unattributed"
                    }
                    accountRows.append(Row(id: "\(row.id):unattributed", label: label,
                        tokens: max(0, tokens), cost: max(0, cost), engine: engine.id, privateLabel: label))
                }
                let nestedModels = Dictionary(uniqueKeysWithValues: accountRows.map { account in
                    let recorded = accountModels[account.id] ?? []
                    let models = recorded.isEmpty && accountRows.count == 1
                        ? entries.flatMap { $0.modelBreakdowns ?? [] } : recorded
                    return (account.id, Self.modelRows(models, parent: account))
                })
                return UserDetail(row: row, accounts: accountRows, accountModels: nestedModels)
            }
            var models: [String: Row] = [:]
            for model in matching.flatMap({ $0.1.data }).flatMap({ $0.modelBreakdowns ?? [] }) {
                let previous = models[model.modelName]
                models[model.modelName] = Row(id: "\(engine.id):\(model.modelName)", label: model.modelName,
                    tokens: (previous?.tokens ?? 0) + (model.totalTokens ?? 0),
                    cost: (previous?.cost ?? 0) + (model.costUSD ?? 0), engine: engine.id)
            }
            var modelRows = models.values.sorted { $0.tokens == $1.tokens ? $0.id < $1.id : $0.tokens > $1.tokens }
            let tokens = engine.tokens - modelRows.reduce(0) { $0 + $1.tokens }
            let cost = engine.cost - modelRows.reduce(0) { $0 + $1.cost }
            if tokens > 0 || cost > 0.000001 || modelRows.isEmpty {
                modelRows.append(Row(id: "\(engine.id):unattributed", label: "Unattributed model",
                    tokens: max(0, tokens), cost: max(0, cost), engine: engine.id))
            }
            return ProviderDetail(row: engine, users: details, models: modelRows)
        }
    }

    private static func modelRows(_ models: [CostUsageDailyReport.ModelBreakdown], parent: Row) -> [Row] {
        var totals: [String: Row] = [:]
        for model in models {
            let previous = totals[model.modelName]
            totals[model.modelName] = Row(id: "\(parent.id):\(model.modelName)", label: model.modelName,
                tokens: (previous?.tokens ?? 0) + (model.totalTokens ?? 0),
                cost: (previous?.cost ?? 0) + (model.costUSD ?? 0), engine: parent.engine)
        }
        var rows = totals.values.sorted { $0.tokens == $1.tokens ? $0.id < $1.id : $0.tokens > $1.tokens }
        let tokens = parent.tokens - rows.reduce(0) { $0 + $1.tokens }
        let cost = parent.cost - rows.reduce(0) { $0 + $1.cost }
        if tokens > 0 || cost > 0.000001 || rows.isEmpty {
            rows.append(Row(id: "\(parent.id):unknown-model", label: "Model unavailable",
                tokens: max(0, tokens), cost: max(0, cost), engine: parent.engine))
        }
        return rows
    }
}

struct AllAccountsUsageCard: View {
    let model: AllAccountsDashboardModel
    let width: CGFloat
    var showsDetails = false
    var hideNames = false
    @Environment(\.colorScheme) private var colorScheme
    @State private var collapsedGroups: Set<String> = []
    @State private var hoveredDay: String?
    @State private var pinnedDay: String?
    @State private var metric: AllAccountsDashboardModel.ChartMetric = .tokens
    @State private var focusedSource: String?

    private var secondaryText: Color { Color(white: self.colorScheme == .dark ? 0.72 : 0.28) }

    private var compact: Bool { self.model.scope == .overview && !self.showsDetails }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Image(systemName: "desktopcomputer").foregroundStyle(self.secondaryText)
                Text(self.model.scope.title).font(.headline)
                Spacer(minLength: 0)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(UsageFormatter.tokenCountString(self.model.tokens))
                    .font(.system(size: self.compact ? 17 : self.showsDetails ? 19 : 18, weight: .semibold))
                Text("tokens").font(self.showsDetails ? .subheadline : .caption).foregroundStyle(self.secondaryText)
                Spacer(minLength: 4)
                Text(UsageFormatter.usdString(self.model.cost)).font(.system(size: self.showsDetails ? 16 : 15, weight: .semibold))
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            Text(self.showsDetails ? "\(self.model.window.rangeTitle) · API-equivalent" : "API-equivalent estimate")
                .font(self.showsDetails ? .caption : .caption2).foregroundStyle(self.secondaryText)
                .frame(maxWidth: .infinity, alignment: .trailing)
            if self.model.unpricedTokens > 0 {
                Text("\(UsageFormatter.tokenCountString(self.model.unpricedTokens)) tokens unpriced")
                    .font(self.showsDetails ? .caption : .caption2).foregroundStyle(Color.orange)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if !self.showsDetails {
                HStack(spacing: 4) {
                    Text("Today").foregroundStyle(self.secondaryText)
                    Text("\(UsageFormatter.tokenCountString(self.model.todayTokens)) tokens")
                    Text("·").foregroundStyle(self.secondaryText)
                    Text(UsageFormatter.usdString(self.model.todayCost))
                }
                .font(.caption).monospacedDigit().lineLimit(1)
            }

            if self.compact {
                HStack(spacing: 12) {
                    ForEach(self.model.engines) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            self.legend(row)
                            Text(
                                "\(UsageFormatter.tokenCountString(row.tokens)) · \(UsageFormatter.usdString(row.cost))")
                                .font((self.showsDetails ? Font.subheadline : Font.caption).weight(.medium)).lineLimit(1).minimumScaleFactor(0.7)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if self.showsDetails {
                self.dayReadout
                // A single day has nothing to compare; the readout above already is today.
                if self.model.window != .today { self.interactiveChart }
            } else {
                self.dailyChart
            }
            if !self.compact {
                if !self.showsDetails {
                    HStack(spacing: 10) {
                        ForEach(self.model.sources.filter { !$0.id.hasPrefix("failed-") }) { row in
                            self.legend(row)
                        }
                    }
                }
                self.tokenBreakdown
                if self.showsDetails { self.provenance }
                Divider()
                ForEach(self.model.providers) { provider in
                    DisclosureGroup(isExpanded: self.expansion(provider.id)) {
                        ForEach(provider.users) { user in
                            DisclosureGroup(isExpanded: self.expansion(user.id)) {
                                ForEach(user.accounts) { account in
                                    DisclosureGroup(isExpanded: self.expansion(account.id)) {
                                        ForEach(user.accountModels[account.id] ?? []) { model in
                                            self.usageRow(model).padding(.leading, 14)
                                        }
                                    } label: { self.usageRow(account) }
                                    .padding(.leading, 14)
                                }
                            } label: { self.usageRow(user.row) }
                            .padding(.leading, 14)
                        }
                    } label: { self.usageRow(provider.row, source: true) }
                }
            } else {
                ForEach(self.model.sources.filter { $0.status != nil }) { row in
                    Text("\(self.displayLabel(row)) · \(row.status ?? "")")
                        .font(self.showsDetails ? .caption : .caption2).foregroundStyle(self.secondaryText)
                }
            }
        }
        .padding(.horizontal, self.showsDetails ? 0 : UsageMenuCardLayout.horizontalPadding)
        .padding(.vertical, self.showsDetails ? 0 : 12)
        .frame(width: self.width, alignment: .leading)
        .foregroundStyle(.primary)
    }

    private func expansion(_ id: String) -> Binding<Bool> {
        Binding(get: { !self.collapsedGroups.contains(id) }, set: {
            if $0 { self.collapsedGroups.remove(id) } else { self.collapsedGroups.insert(id) }
        })
    }

    private var dailyChart: some View {
        Chart {
            ForEach(self.model.days) { day in
                ForEach(Array(day.values.enumerated()), id: \.offset) { index, tokens in
                    BarMark(x: .value("Day", day.id), y: .value("Tokens", tokens))
                        .foregroundStyle(self.color(self.model.sources[index]))
                        .accessibilityLabel("\(day.id), \(self.displayLabel(self.model.sources[index]))")
                        .accessibilityValue("\(UsageFormatter.tokenCountString(tokens)) tokens")
                }
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .frame(height: self.compact ? 36 : 58)
        .overlay(alignment: .bottom) { Rectangle().fill(.secondary.opacity(0.2)).frame(height: 1) }
        .overlay(alignment: .topLeading) {
            if self.model.tokens == 0 {
                Text("No tokens in this period").font(self.showsDetails ? .caption : .caption2).foregroundStyle(self.secondaryText)
            }
        }
        .overlay(alignment: .bottom) {
            HStack {
                Text(self.model.days.first.map { UsagePoolViewModel.axisDateText($0.id) } ?? "")
                Spacer()
                Text("Today")
            }
            .font(.system(size: self.showsDetails ? 10 : 9)).foregroundStyle(self.secondaryText).offset(y: 13)
        }
        .padding(.bottom, 13)
    }

    private var activeDay: String? { self.hoveredDay ?? self.pinnedDay }

    private var chartSeries: [AllAccountsDashboardModel.ChartSeries] {
        let series = self.model.chartSeries
        guard let focused = series.first(where: { $0.id == self.focusedSource }) else { return series }
        return [focused]
    }

    private func format(_ value: Double?, metric: AllAccountsDashboardModel.ChartMetric) -> String {
        guard let value else { return "–" }
        switch metric {
        case .tokens: return UsageFormatter.tokenCountString(Int(min(value, Double(Int.max).nextDown)))
        case .calls: return Int(min(value, Double(Int.max).nextDown)).formatted()
        case .cost: return UsageFormatter.usdString(value)
        }
    }

    private var dayReadout: some View {
        let day = self.activeDay.flatMap { id in self.model.days.first { $0.id == id } }
        let days = day.map { [$0] } ?? self.model.days
        let series = self.model.chartSeries
        return VStack(alignment: .leading, spacing: 4) {
            Picker("Chart measure", selection: self.$metric) {
                ForEach(AllAccountsDashboardModel.ChartMetric.allCases) { metric in
                    Text(metric.rawValue).tag(metric)
                }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            HStack(spacing: 6) {
                if let day {
                    Text(UsagePoolViewModel.weekdayDateText(day.id)).fontWeight(.semibold)
                    if self.pinnedDay != nil {
                        Button { self.pinnedDay = nil; self.hoveredDay = nil } label: {
                            Label("Clear", systemImage: "xmark.circle.fill").labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(self.secondaryText)
                        .help("Back to \(self.model.window.rangeTitle)")
                    }
                } else {
                    Text(self.model.window.rangeTitle).fontWeight(.semibold)
                }
                Spacer(minLength: 4)
                Text(self.metric.rawValue).foregroundStyle(self.secondaryText)
                if self.metric != .cost { Text("Cost").frame(minWidth: 56, alignment: .trailing) }
            }
            .font(.subheadline)
            ForEach(series) { series in
                self.seriesRow(series, days: days)
            }
            if self.metric == .calls, series.contains(where: { series in
                !days.contains { series.value(on: $0, metric: .calls) != nil }
            }) {
                Text("Call counts are unavailable for some sources.").font(.caption).foregroundStyle(self.secondaryText)
            }
            if let history = self.model.geminiHistory {
                self.geminiLaneReadout(history, selectedDay: day?.id)
            }
        }
        .monospacedDigit()
    }

    private func geminiLaneReadout(_ history: GXAnalytics.History, selectedDay: String?) -> some View {
        let lanes = history.daily.filter { selectedDay == nil || $0.date == selectedDay }
            .reduce(into: GXAnalytics.Day(date: "")) { $0.add($1) }
        let result = lanes.laneSuccessRate.map { " · " + $0.formatted(.percent.precision(.fractionLength(0))) + " successful" } ?? ""
        return VStack(alignment: .leading, spacing: 3) {
            Text(history.laneLedgerAvailable ? "Gemini write lanes: \(lanes.completedLanes)\(result)" : "No local Gemini write lane history")
            if !history.spendLedgerAvailable {
                Text("No local Gemini spend history")
            }
            if lanes.api.unpriced > 0 {
                Text("\(lanes.api.unpriced) Gemini API calls with incomplete cost estimates").foregroundStyle(.orange)
            }
            if history.skippedSpendLines + history.skippedLaneLines > 0 {
                Text("Gemini ledger lines skipped: \(history.skippedSpendLines + history.skippedLaneLines)")
                    .foregroundStyle(.orange)
            }
        }
        .font(.caption).foregroundStyle(self.secondaryText)
    }

    private func seriesRow(
        _ series: AllAccountsDashboardModel.ChartSeries, days: [AllAccountsDashboardModel.Day]) -> some View
    {
        let row = series.row
        let selected = self.focusedSource == row.id
        let dimmed = self.focusedSource != nil && !selected
        let values = days.compactMap { series.value(on: $0, metric: self.metric) }
        let cost = days.compactMap { series.value(on: $0, metric: .cost) }.reduce(0, +)
        return Button {
            self.focusedSource = selected ? nil : row.id
        } label: {
            HStack(spacing: 6) {
                Circle().fill(self.color(row)).frame(width: 7, height: 7)
                Text(self.displayLabel(row)).foregroundStyle(series.mode == .overflow ? Color.orange : self.secondaryText)
                    .lineLimit(1)
                if selected {
                    Image(systemName: "line.3.horizontal.decrease.circle.fill").foregroundStyle(self.color(row))
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 4)
                Text(self.format(values.isEmpty ? nil : values.reduce(0, +), metric: self.metric))
                if self.metric != .cost {
                    Text(self.format(cost, metric: .cost)).foregroundStyle(self.secondaryText)
                        .frame(minWidth: 56, alignment: .trailing)
                }
            }
            .font(.caption)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(selected ? self.color(row).opacity(0.16) : .clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .opacity(dimmed ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -6)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(selected ? "Show all series" : "Show only \(self.displayLabel(row)) in the chart")
    }

    private var interactiveChart: some View {
        let series = self.chartSeries
        let tallestDay = self.model.days.map { day in
            series.reduce(0) { $0 + ($1.value(on: day, metric: self.metric) ?? 0) }
        }.max() ?? 0
        return Chart {
            if let activeDay {
                RectangleMark(x: .value("Day", activeDay), width: .ratio(1))
                    .foregroundStyle(Color.primary.opacity(0.08))
            }
            ForEach(self.model.days) { day in
                ForEach(series) { series in
                    if let value = series.value(on: day, metric: self.metric) {
                        BarMark(x: .value("Day", day.id), y: .value(self.metric.rawValue, value), width: .ratio(0.72))
                            .foregroundStyle(self.color(series.row))
                            .opacity(self.activeDay == nil || self.activeDay == day.id ? 1 : 0.45)
                            .accessibilityLabel("\(UsagePoolViewModel.weekdayDateText(day.id)), \(self.displayLabel(series.row))")
                            .accessibilityValue(self.format(value, metric: self.metric))
                    }
                }
            }
        }
        .chartXAxis(.hidden)
        .chartXScale(domain: self.model.chartDomain)
        .chartYScale(domain: 0...max(1, tallestDay))
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.primary.opacity(0.12))
                AxisValueLabel {
                    if let amount = value.as(Double.self) { Text(self.format(amount, metric: self.metric)) }
                }
                .font(.system(size: 10)).foregroundStyle(self.secondaryText)
            }
        }
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case let .active(location): self.hoveredDay = self.day(at: location, proxy: proxy, geometry: geometry)
                        case .ended: self.hoveredDay = nil
                        }
                    }
                    .gesture(SpatialTapGesture().onEnded { value in
                        let day = self.day(at: value.location, proxy: proxy, geometry: geometry)
                        self.pinnedDay = day == self.pinnedDay ? nil : day
                    })
            }
        }
        .frame(height: 118)
        .overlay(alignment: .topLeading) {
            if tallestDay == 0 {
                Text("No \(self.metric.rawValue.lowercased()) in this period").font(.caption).foregroundStyle(self.secondaryText)
            }
        }
        .overlay(alignment: .bottom) {
            HStack {
                Text(self.model.days.first.map { UsagePoolViewModel.axisDateText($0.id) } ?? "")
                Spacer()
                Text("Today")
            }
            .font(.system(size: 10)).foregroundStyle(self.secondaryText).offset(y: 14)
            .padding(.trailing, 34)
        }
        .padding(.bottom, 14)
        .onChange(of: self.model.window) { _, _ in
            self.pinnedDay = nil
            self.hoveredDay = nil
        }
        .onChange(of: self.model.chartSeries.map(\.id)) { _, ids in
            if let focusedSource, !ids.contains(focusedSource) { self.focusedSource = nil }
        }
        .help("Hover for daily usage. Click a bar to pin it.")
    }

    private func day(at location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) -> String? {
        guard let plot = proxy.plotFrame else { return nil }
        let frame = geometry[plot]
        guard frame.contains(CGPoint(x: location.x, y: frame.midY)) else { return nil }
        return proxy.value(atX: location.x - frame.origin.x, as: String.self)
    }

    private var tokenBreakdown: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Token mix").font(self.showsDetails ? .subheadline : .caption).foregroundStyle(self.secondaryText)
            GeometryReader { geometry in
                let total = max(1, self.model.tokenTypes.reduce(0) { $0 + $1.tokens })
                HStack(spacing: 0) {
                    ForEach(Array(self.model.tokenTypes.enumerated()), id: \.offset) { index, row in
                        self.tokenColor(index)
                            .frame(width: geometry.size.width * CGFloat(row.tokens) / CGFloat(total))
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 6)
            HStack(spacing: 4) {
                ForEach(Array(self.model.tokenTypes.enumerated()), id: \.offset) { index, row in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 3) {
                            Circle().fill(self.tokenColor(index)).frame(width: 6, height: 6)
                                .overlay(Circle().strokeBorder(.primary.opacity(0.25), lineWidth: 0.5))
                            Text(self.displayLabel(row)).foregroundStyle(self.secondaryText)
                        }
                        Text(UsageFormatter.tokenCountString(row.tokens)).fontWeight(.medium)
                    }
                    .font(.system(size: self.showsDetails ? 11 : 10)).lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// Where the dollars come from, and which tokens have no price, so a zero never means a missing rate.
    private var provenance: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let rate = self.model.cacheHitRate {
                Text("Cache hit \(Int((rate * 100).rounded()))%")
            }
            let includesGemini = self.model.engines.contains { $0.id == "gemini" }
            if self.model.unpriced.isEmpty {
                if includesGemini {
                    Text(self.model.scope == .gemini
                        ? "Estimates from the gx ledger"
                        : "Estimates from API rates and the gx ledger")
                } else {
                    Text("Estimates from API rates")
                }
            } else {
                let prefix = includesGemini ? "Some costs unavailable: " : "Unpriced models: "
                Text(prefix + self.model.unpriced.prefix(3).map {
                    "\($0.label) \(UsageFormatter.tokenCountString($0.tokens))"
                }.joined(separator: ", ") + (self.model.unpriced.count > 3 ? ", and more" : ""))
                .foregroundStyle(Color.orange)
            }
        }
        .font(.caption).foregroundStyle(self.secondaryText).lineLimit(2)
    }

    private func legend(_ row: AllAccountsDashboardModel.Row) -> some View {
        HStack(spacing: 4) {
            Circle().fill(self.color(row)).frame(width: 6, height: 6)
            Text(self.displayLabel(row)).font(.system(size: self.showsDetails ? 11 : 10)).foregroundStyle(self.secondaryText).lineLimit(1)
        }
    }

    private func usageRow(_ row: AllAccountsDashboardModel.Row, source: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if source { Circle().fill(self.color(row)).frame(width: 5, height: 5) }
                Text(self.displayLabel(row)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(UsageFormatter.tokenCountString(row.tokens)).foregroundStyle(self.secondaryText)
                Text(UsageFormatter.usdString(row.cost)).frame(minWidth: 48, alignment: .trailing)
            }
            .font(.system(size: self.showsDetails ? 12 : 11)).monospacedDigit()
            if let status = row.status {
                Label(status, systemImage: "exclamationmark.triangle")
                    .font(.system(size: self.showsDetails ? 11 : 10)).foregroundStyle(self.secondaryText)
            }
        }
    }

    func displayLabel(_ row: AllAccountsDashboardModel.Row) -> String {
        guard self.hideNames else {
            return UsagePoolPresentation.displayName(row.label,
                index: ([self.model.subscriptions, self.model.sources, self.model.models]
                    + self.model.providers.flatMap { provider in
                        [provider.models] + provider.users.flatMap { user in
                            [user.accounts] + Array(user.accountModels.values)
                        }
                    }).lazy.compactMap { rows in rows.firstIndex { $0.id == row.id } }.first ?? 0)
        }
        if let label = row.privateLabel { return label }
        if let index = self.model.sources.firstIndex(where: { $0.id == row.id }) {
            return "Source \(index + 1) · \(AllAccountsDashboardModel.engineLabel(row.engine))"
        }
        if let index = self.model.subscriptions.firstIndex(where: { $0.id == row.id }) {
            return "Login \(index + 1)"
        }
        return row.label
    }

    func color(_ row: AllAccountsDashboardModel.Row) -> Color {
        let provider: UsageProvider = row.engine == "gemini" ? .gx : UsageProvider(rawValue: row.engine) ?? .codex
        let base = UsageMenuCardView.Model.progressColor(for: provider)
        if provider == .gx, row.shade == 2 { return .orange }
        if row.engine == "claude", row.shade != 0 {
            return self.colorScheme == .dark
                ? Color(red: 1, green: 0.75, blue: 0.48) : Color(red: 0.55, green: 0.25, blue: 0.08)
        }
        return base.opacity(row.shade == 0 ? 1 : 0.55)
    }

    func tokenColor(_ index: Int) -> Color {
        let tones = self.colorScheme == .dark ? [0.90, 0.72, 0.54, 0.36] : [0.25, 0.43, 0.61, 0.79]
        return Color(white: tones[index % tones.count])
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { self.indices.contains(index) ? self[index] : nil }
}
