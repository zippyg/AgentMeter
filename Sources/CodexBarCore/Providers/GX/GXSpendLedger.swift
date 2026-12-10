import Foundation

public enum GXUsageError: LocalizedError, Sendable, Equatable {
    case ledgerMissing(String)
    case readFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .ledgerMissing(path):
            "No gx spend ledger at \(path). Run gx once to create it."
        case let .readFailed(message):
            "Could not read the gx spend ledger: \(message)"
        }
    }
}

public struct GXUsageSnapshot: Codable, Sendable, Equatable {
    public let monthToDateUSD: Double
    public let monthCalls: Int
    public let monthUnpricedCalls: Int
    public let todayUSD: Double
    public let todayCalls: Int
    public let todayUnpricedCalls: Int
    public let monthlyCapUSD: Double
    /// Lines that could not be parsed. gx.py refuses to run on these; the app only skips them.
    public let skippedLines: Int
    public let resetsAt: Date?
    public let updatedAt: Date

    public var remainingUSD: Double {
        max(0, self.monthlyCapUSD - self.monthToDateUSD)
    }

    public var budgetUsedPercent: Double {
        guard self.monthlyCapUSD > 0 else { return 100 }
        return min(100, max(0, (self.monthToDateUSD / self.monthlyCapUSD) * 100))
    }

    public func toUsageSnapshot() -> UsageSnapshot {
        let primary = RateWindow(
            usedPercent: self.budgetUsedPercent,
            windowMinutes: nil,
            resetsAt: self.resetsAt,
            resetDescription: "Monthly budget")

        // Informational row, same shape as the LLM Proxy request/token rows.
        let today = RateWindow(
            usedPercent: 0,
            windowMinutes: nil,
            resetsAt: nil,
            resetDescription: "Today: \(Self.usd(self.todayUSD)), \(Self.calls(self.todayCalls))")

        let cost = ProviderCostSnapshot(
            used: self.monthToDateUSD,
            limit: self.monthlyCapUSD,
            currencyCode: "USD",
            period: "Monthly",
            resetsAt: self.resetsAt,
            updatedAt: self.updatedAt)

        var login = "\(Self.usd(self.monthToDateUSD)) spent, \(Self.usd(self.remainingUSD)) left of "
            + "\(Self.usd(self.monthlyCapUSD)) this month (\(Self.calls(self.monthCalls)), "
            + "\(self.monthUnpricedCalls) unpriced)"
        if self.skippedLines > 0 {
            login += ", \(self.skippedLines) bad lines skipped"
        }

        return UsageSnapshot(
            primary: primary,
            secondary: today,
            tertiary: nil,
            providerCost: cost,
            updatedAt: self.updatedAt,
            identity: ProviderIdentitySnapshot(
                providerID: .gx,
                accountEmail: nil,
                accountOrganization: nil,
                loginMethod: login))
    }

    static func usd(_ value: Double) -> String {
        if value == value.rounded(), value >= 1 {
            return String(format: "$%.0f", value)
        }
        return String(format: "$%.2f", value)
    }

    static func calls(_ count: Int) -> String {
        count == 1 ? "1 call" : "\(count) calls"
    }
}

/// Reads ~/.claude/agent-logs/gx-spend.jsonl, written by the gx CLI.
/// Month-to-date rules mirror spend_summary() in agent-os shared/.claude/scripts/lib/gx.py:
/// UTC calendar month, sum of finite non-negative estimated_usd, and a call counts as unpriced
/// when estimated_usd is missing or invalid, or unpriced_models is non-empty.
public enum GXSpendLedger {
    public static let monthlyCapEnvironmentKey = "GX_MONTHLY_CAP_USD"
    public static let defaultMonthlyCapUSD: Double = 400

    public static func ledgerURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        self.ledgerURL("gx-spend.jsonl", override: "AGENTMETER_GX_LEDGER", environment: environment)
    }

    public static func laneLedgerURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        self.ledgerURL("gx-rw.jsonl", override: "AGENTMETER_GX_RW_LEDGER", environment: environment)
    }

    private static func ledgerURL(_ filename: String, override: String, environment: [String: String]) -> URL {
        if let path = environment[override], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".claude/agent-logs", isDirectory: true)
            .appendingPathComponent(filename, isDirectory: false)
    }

    public static func isAvailable(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        FileManager.default.fileExists(atPath: self.ledgerURL(environment: environment).path)
    }

    /// gx.py raises on an invalid cap; here an invalid value falls back to the default instead.
    public static func monthlyCapUSD(environment: [String: String] = ProcessInfo.processInfo.environment) -> Double {
        guard let raw = environment[self.monthlyCapEnvironmentKey]?.trimmingCharacters(in: .whitespaces),
              let value = Double(raw), value.isFinite, value >= 0
        else {
            return self.defaultMonthlyCapUSD
        }
        return value
    }

    public static func summarize(
        ledgerURL: URL,
        monthlyCapUSD: Double,
        now: Date = Date()) throws -> GXUsageSnapshot
    {
        let parsed = try self.spendCache.load(ledgerURL)
        return self.summarize(parsed: parsed, monthlyCapUSD: monthlyCapUSD, now: now)
    }

    public static func summarize(data: Data, monthlyCapUSD: Double, now: Date = Date()) -> GXUsageSnapshot {
        self.summarize(parsed: self.parse(data, as: LedgerRow.self, timestamp: \.timestamp),
                       monthlyCapUSD: monthlyCapUSD, now: now)
    }

    private static func summarize(parsed: Parsed<LedgerRow>, monthlyCapUSD: Double, now: Date) -> GXUsageSnapshot {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let nowParts = calendar.dateComponents([.year, .month, .day], from: now)

        var monthUSD = 0.0
        var monthCalls = 0
        var monthUnpriced = 0
        var todayUSD = 0.0
        var todayCalls = 0
        var todayUnpriced = 0
        for (row, stamp) in parsed.rows where !row.isUltra {
            let parts = calendar.dateComponents([.year, .month, .day], from: stamp)
            guard parts.year == nowParts.year, parts.month == nowParts.month else { continue }

            let value = row.estimatedUSD ?? 0
            let unpriced = row.isUnpriced ? 1 : 0

            monthCalls += 1
            monthUSD += value
            monthUnpriced += unpriced
            if parts.day == nowParts.day {
                todayCalls += 1
                todayUSD += value
                todayUnpriced += unpriced
            }
        }

        let startOfMonth = calendar.date(from: DateComponents(year: nowParts.year, month: nowParts.month, day: 1))
        let resetsAt = startOfMonth.flatMap { calendar.date(byAdding: .month, value: 1, to: $0) }

        return GXUsageSnapshot(
            monthToDateUSD: monthUSD,
            monthCalls: monthCalls,
            monthUnpricedCalls: monthUnpriced,
            todayUSD: todayUSD,
            todayCalls: todayCalls,
            todayUnpricedCalls: todayUnpriced,
            monthlyCapUSD: monthlyCapUSD,
            skippedLines: parsed.skipped,
            resetsAt: resetsAt,
            updatedAt: now)
    }

    public static func analyticsSnapshot(ledgerURL: URL, now: Date = Date()) throws -> CostUsageTokenSnapshot {
        try self.analytics(ledgerURL: ledgerURL, now: now).tokens
    }

    public static func analytics(
        ledgerURL: URL, laneURL: URL? = nil, now: Date = Date(), historyDays: Int? = nil) throws -> GXAnalytics
    {
        let lanes = laneURL.flatMap { try? self.laneCache.load($0) }
        let spend = if laneURL == nil {
            try self.spendCache.load(ledgerURL)
        } else {
            try? self.spendCache.load(ledgerURL)
        }
        let calendar = Calendar.current
        let days = min(365, max(1, historyDays ?? 30))
        let recent = calendar.date(byAdding: .day, value: 1 - days, to: now) ?? now
        let monthStart = calendar.dateInterval(of: .month, for: now)?.start ?? now
        let start = CostUsageScanner.CostUsageDayRange.dayKey(from: historyDays == nil ? min(recent, monthStart) : recent)
        let today = CostUsageScanner.CostUsageDayRange.dayKey(from: now)
        var daily: [AnalyticsKey: AnalyticsTotals] = [:]
        var stats: [String: GXAnalytics.Day] = [:]
        var allTokens = 0
        for (row, stamp) in spend?.rows ?? [] {
            let day = CostUsageScanner.CostUsageDayRange.dayKey(from: stamp)
            guard (start...today).contains(day) else { continue }
            let input = row.inputTokens ?? 0
            let cached = row.cachedTokens ?? 0
            let output = row.outputTokens ?? 0
            guard input <= Int.max - allTokens, cached <= Int.max - allTokens - input,
                  output <= Int.max - allTokens - input - cached else { continue }
            let tokens = input + cached + output
            allTokens += tokens
            let cost = row.isUltra ? 0 : row.estimatedUSD ?? 0
            let usage = GXAnalytics.Calls(count: 1, tokens: tokens, costUSD: cost,
                                          unpriced: row.isUnpriced ? 1 : 0)
            stats[day, default: .init(date: day)].record(usage, ultra: row.isUltra, overflow: row.isOverflow)
            let key = AnalyticsKey(day: day, model: row.model ?? "Unattributed model", unpriced: row.isUnpriced)
            daily[key, default: AnalyticsTotals()].add(
                input: input, cached: cached, output: output, cost: cost, source: row.source)
        }
        for (row, stamp) in lanes?.rows ?? [] {
            let day = CostUsageScanner.CostUsageDayRange.dayKey(from: stamp)
            guard (start...today).contains(day) else { continue }
            stats[day, default: .init(date: day)].completedLanes += 1
            if row.exit == 0 { stats[day, default: .init(date: day)].successfulLanes += 1 }
        }
        let entries = daily.keys.sorted {
            ($0.day, $0.model, $0.unpriced ? 1 : 0) < ($1.day, $1.model, $1.unpriced ? 1 : 0)
        }.map { key in
            let totals = daily[key]!
            let tokens = totals.input + totals.cached + totals.output
            var models: [CostUsageDailyReport.ModelBreakdown] = [
                .init(modelName: key.model, costUSD: key.unpriced ? nil : totals.cost, totalTokens: tokens),
            ]
            // A call can have a known estimate for the selected model and omit utility model costs.
            if key.unpriced && totals.cost > 0 {
                models.append(.init(modelName: key.model, costUSD: totals.cost, totalTokens: 0))
            }
            return CostUsageDailyReport.Entry(
                date: key.day, inputTokens: totals.input, outputTokens: totals.output, cacheReadTokens: totals.cached,
                totalTokens: tokens, requestCount: totals.calls, costUSD: totals.cost,
                modelsUsed: [key.model], modelBreakdowns: models,
                accountBreakdowns: totals.bySource.keys.sorted().map { source in
                    let part = totals.bySource[source]!
                    return .init(modelName: source, costUSD: part.cost, totalTokens: part.tokens,
                        requestCount: part.calls, modelBreakdowns: [
                            .init(modelName: key.model, costUSD: key.unpriced ? nil : part.cost,
                                  totalTokens: part.tokens),
                        ])
                })
        }
        let sortedDays = stats.values.sorted { $0.date < $1.date }
        let todayStats = stats[today]
        let selectedStart = CostUsageScanner.CostUsageDayRange.dayKey(from: recent)
        let totals = sortedDays.filter { $0.date >= selectedStart }.reduce(into: GXAnalytics.Day(date: "")) { $0.add($1) }
        return GXAnalytics(
            tokens: CostUsageTokenSnapshot(
                sessionTokens: spend.map { _ in (todayStats?.ultra.tokens ?? 0) + (todayStats?.api.tokens ?? 0) },
                sessionCostUSD: spend.map { _ in todayStats?.api.costUSD ?? 0 },
                sessionRequests: spend.map { _ in (todayStats?.ultra.count ?? 0) + (todayStats?.api.count ?? 0) },
                last30DaysTokens: spend.map { _ in totals.ultra.tokens + totals.api.tokens },
                last30DaysCostUSD: spend.map { _ in totals.api.costUSD },
                last30DaysRequests: spend.map { _ in totals.ultra.count + totals.api.count },
                historyDays: days, daily: entries, updatedAt: now),
            history: .init(
                daily: sortedDays,
                spendLedgerAvailable: spend != nil, laneLedgerAvailable: lanes != nil,
                skippedSpendLines: spend?.skipped ?? 0, skippedLaneLines: lanes?.skipped ?? 0))
    }

    private struct AnalyticsKey: Hashable {
        let day: String
        let model: String
        let unpriced: Bool
    }

    private struct AnalyticsTotals {
        var input = 0
        var cached = 0
        var output = 0
        var cost = 0.0
        var calls = 0
        /// Per caller: "gx" for gx CLI calls, "t3" for T3 Code's Neon turns.
        var bySource: [String: (tokens: Int, cost: Double, calls: Int)] = [:]

        mutating func add(input: Int, cached: Int, output: Int, cost: Double, source: String) {
            let part = self.bySource[source] ?? (0, 0, 0)
            self.bySource[source] = (part.tokens + input + cached + output, part.cost + cost, part.calls + 1)
            self.input += input
            self.cached += cached
            self.output += output
            self.cost += cost
            self.calls += 1
        }
    }

    private struct Parsed<Row: Sendable>: Sendable {
        let rows: [(Row, Date)]
        let skipped: Int
    }

    private static func parse<Row: Decodable & Sendable>(
        _ data: Data, as _: Row.Type, timestamp: KeyPath<Row, String>) -> Parsed<Row>
    {
        let formatter = Self.makeTimestampFormatter()
        let decoder = JSONDecoder()
        var rows: [(Row, Date)] = []
        var skipped = 0
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { continue }
            guard let row = try? decoder.decode(Row.self, from: Data(line)),
                  let stamp = self.parseTimestamp(row[keyPath: timestamp], formatter: formatter)
            else {
                skipped += 1
                continue
            }
            rows.append((row, stamp))
        }
        return Parsed(rows: rows, skipped: skipped)
    }

    private static let spendCache = LedgerCache<LedgerRow>(timestamp: \.timestamp)
    private static let laneCache = LedgerCache<LaneRow>(timestamp: \.end)

    /// The budget and analytics share one decoded spend ledger. Day ranges are applied after loading.
    private final class LedgerCache<Row: Decodable & Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private let timestamp: KeyPath<Row, String>
        private var cached: (url: URL, modified: Date, size: Int, inode: UInt64, parsed: Parsed<Row>)?

        init(timestamp: KeyPath<Row, String>) {
            self.timestamp = timestamp
        }

        func load(_ url: URL) throws -> Parsed<Row> {
            try self.lock.withLock {
                let attributes: [FileAttributeKey: Any]
                do {
                    attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                    if self.cached?.url == url { self.cached = nil }
                    throw GXUsageError.ledgerMissing(url.path)
                } catch {
                    throw GXUsageError.readFailed(error.localizedDescription)
                }
                let size = attributes[.size] as? Int ?? 0
                guard size <= GXSpendLedger.maxLedgerBytes else {
                    throw GXUsageError.readFailed("ledger is larger than \(GXSpendLedger.maxLedgerBytes / 1_000_000) MB")
                }
                let modified = attributes[.modificationDate] as? Date
                let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
                if let cached = self.cached, cached.url == url, cached.modified == modified,
                   cached.size == size, cached.inode == inode
                {
                    return cached.parsed
                }
                let data: Data
                do {
                    data = try Data(contentsOf: url)
                } catch {
                    throw GXUsageError.readFailed(error.localizedDescription)
                }
                let parsed = GXSpendLedger.parse(data, as: Row.self, timestamp: self.timestamp)
                if let modified { self.cached = (url, modified, size, inode, parsed) }
                return parsed
            }
        }
    }

    private struct LaneRow: Decodable, Sendable {
        let end: String
        let exit: Int
    }

    /// Accepts Python isoformat output: any number of fractional digits and a Z or +HH:MM offset.
    /// A timestamp with no offset is read as UTC (gx always writes UTC).
    static func parseTimestamp(_ raw: String, formatter: ISO8601DateFormatter = Self.makeTimestampFormatter()) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let separator = trimmed.firstIndex(where: { $0 == "T" || $0 == " " }) else { return nil }
        var text = String(trimmed[..<separator]) + "T" + String(trimmed[trimmed.index(after: separator)...])

        var fraction = 0.0
        if let dot = text.drop(while: { $0 != "T" }).firstIndex(of: ".") {
            var end = text.index(after: dot)
            while end < text.endIndex, text[end].isASCII, text[end].isNumber {
                end = text.index(after: end)
            }
            let digits = text[text.index(after: dot)..<end]
            guard !digits.isEmpty, let value = Double("0." + digits) else { return nil }
            fraction = value
            text.removeSubrange(dot..<end)
        }

        let timePart = text.drop(while: { $0 != "T" }).dropFirst()
        if !timePart.contains("Z"), !timePart.contains("+"), !timePart.contains("-") {
            text += "Z"
        }

        return formatter.date(from: text)?.addingTimeInterval(fraction)
    }

    static let maxLedgerBytes = 64_000_000

    /// Built once per summary and reused for every row, not once per row.
    static func makeTimestampFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }

    private struct LedgerRow: Decodable, Sendable {
        let timestamp: String
        let estimatedUSD: Double?
        let hasUnpricedModels: Bool
        let model: String?
        let inputTokens: Int?
        let cachedTokens: Int?
        let outputTokens: Int?
        let source: String
        let isUltra: Bool
        let isOverflow: Bool

        var isUnpriced: Bool { !self.isUltra && (self.estimatedUSD == nil || self.hasUnpricedModels) }

        private enum CodingKeys: String, CodingKey {
            case timestamp, model, source, label, engine, overflow
            case inputTokens = "input_tokens"
            case cachedTokens = "cached_tokens"
            case outputTokens = "output_tokens"
            case estimatedUSD = "estimated_usd"
            case unpricedModels = "unpriced_models"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.timestamp = try container.decode(String.self, forKey: .timestamp)
            // A non-numeric estimate is an unpriced call, not a bad line (same as gx.py).
            let estimate = try? container.decodeIfPresent(Double.self, forKey: .estimatedUSD)
            self.estimatedUSD = estimate.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            self.model = try container.decodeIfPresent(String.self, forKey: .model).flatMap { $0.isEmpty ? nil : $0 }
            func tokens(_ key: CodingKeys) throws -> Int? {
                let value = try container.decodeIfPresent(Int.self, forKey: key)
                if let value, value < 0 {
                    throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Negative token count")
                }
                return value
            }
            self.inputTokens = try tokens(.inputTokens)
            self.cachedTokens = try tokens(.cachedTokens)
            self.outputTokens = try tokens(.outputTokens)
            let source = try container.decodeIfPresent(String.self, forKey: .source)
            let label = try container.decodeIfPresent(String.self, forKey: .label)
            self.source = source == "t3" || label == "t3-neon" ? "t3" : "gx"
            let engine = try container.decodeIfPresent(String.self, forKey: .engine)
            guard engine == nil || engine == "agy" || engine == "api" else {
                throw DecodingError.dataCorruptedError(forKey: .engine, in: container, debugDescription: "Unknown GX engine")
            }
            self.isUltra = engine == "agy"
            self.isOverflow = try container.decodeIfPresent(Bool.self, forKey: .overflow) == true && !self.isUltra
            if let models = try? container.decodeIfPresent([String].self, forKey: .unpricedModels) {
                self.hasUnpricedModels = !models.isEmpty
            } else if let model = try? container.decodeIfPresent(String.self, forKey: .unpricedModels) {
                self.hasUnpricedModels = !model.isEmpty
            } else if let list = try? container.nestedUnkeyedContainer(forKey: .unpricedModels) {
                // Any other non-empty list is truthy, as in gx.py's bool().
                self.hasUnpricedModels = !list.isAtEnd
            } else {
                self.hasUnpricedModels = false
            }
        }
    }
}
