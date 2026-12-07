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
        if let path = environment["AGENTMETER_GX_LEDGER"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        let home: URL = if let raw = environment["HOME"], !raw.isEmpty {
            URL(fileURLWithPath: raw, isDirectory: true)
        } else {
            FileManager.default.homeDirectoryForCurrentUser
        }
        return home
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("agent-logs", isDirectory: true)
            .appendingPathComponent("gx-spend.jsonl", isDirectory: false)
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
        try self.summarize(data: self.read(ledgerURL), monthlyCapUSD: monthlyCapUSD, now: now)
    }

    private static func read(_ ledgerURL: URL) throws -> Data {
        guard FileManager.default.fileExists(atPath: ledgerURL.path) else {
            throw GXUsageError.ledgerMissing(ledgerURL.path)
        }
        // The ledger only grows; refuse a pathological file rather than stall the refresh.
        let size = (try? FileManager.default.attributesOfItem(atPath: ledgerURL.path)[.size] as? Int) ?? 0
        if size > Self.maxLedgerBytes {
            throw GXUsageError.readFailed("ledger is larger than \(Self.maxLedgerBytes / 1_000_000) MB")
        }
        do {
            return try Data(contentsOf: ledgerURL)
        } catch {
            throw GXUsageError.readFailed(error.localizedDescription)
        }
    }

    public static func summarize(data: Data, monthlyCapUSD: Double, now: Date = Date()) -> GXUsageSnapshot {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let nowParts = calendar.dateComponents([.year, .month, .day], from: now)

        var monthUSD = 0.0
        var monthCalls = 0
        var monthUnpriced = 0
        var todayUSD = 0.0
        var todayCalls = 0
        var todayUnpriced = 0
        let skipped = self.scan(data) { row, stamp in
            let parts = calendar.dateComponents([.year, .month, .day], from: stamp)
            guard parts.year == nowParts.year, parts.month == nowParts.month else { return }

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
            skippedLines: skipped,
            resetsAt: resetsAt,
            updatedAt: now)
    }

    public static func analyticsSnapshot(ledgerURL: URL, now: Date = Date()) throws -> CostUsageTokenSnapshot {
        let data = try self.read(ledgerURL)
        let calendar = Calendar.current
        let recent = calendar.date(byAdding: .day, value: -29, to: now) ?? now
        let monthStart = calendar.dateInterval(of: .month, for: now)?.start ?? now
        let start = CostUsageScanner.CostUsageDayRange.dayKey(from: min(recent, monthStart))
        let today = CostUsageScanner.CostUsageDayRange.dayKey(from: now)
        var daily: [AnalyticsKey: AnalyticsTotals] = [:]
        var allTokens = 0
        self.scan(data) { row, stamp in
            let day = CostUsageScanner.CostUsageDayRange.dayKey(from: stamp)
            guard (start...today).contains(day), let model = row.model, !model.isEmpty,
                  let input = row.inputTokens, let cached = row.cachedTokens, let output = row.outputTokens,
                  input <= Int.max - allTokens, cached <= Int.max - allTokens - input,
                  output <= Int.max - allTokens - input - cached
            else { return }
            allTokens += input + cached + output
            let key = AnalyticsKey(day: day, model: model, unpriced: row.isUnpriced)
            daily[key, default: AnalyticsTotals()].add(
                input: input, cached: cached, output: output, cost: row.estimatedUSD ?? 0, source: row.source)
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
        return CostUsageTokenSnapshot(
            sessionTokens: nil, sessionCostUSD: nil, last30DaysTokens: nil, last30DaysCostUSD: nil,
            daily: entries, updatedAt: now)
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

    @discardableResult
    private static func scan(_ data: Data, visit: (LedgerRow, Date) -> Void) -> Int {
        let formatter = Self.makeTimestampFormatter()
        let decoder = JSONDecoder()
        var skipped = 0
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { continue }
            guard let row = try? decoder.decode(LedgerRow.self, from: Data(line)),
                  let stamp = self.parseTimestamp(row.timestamp, formatter: formatter)
            else {
                skipped += 1
                continue
            }
            visit(row, stamp)
        }
        return skipped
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

    private struct LedgerRow: Decodable {
        let timestamp: String
        let estimatedUSD: Double?
        let hasUnpricedModels: Bool
        let model: String?
        let inputTokens: Int?
        let cachedTokens: Int?
        let outputTokens: Int?
        let source: String

        var isUnpriced: Bool { self.estimatedUSD == nil || self.hasUnpricedModels }

        private enum CodingKeys: String, CodingKey {
            case timestamp, model, source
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
            self.model = try? container.decodeIfPresent(String.self, forKey: .model)
            func tokens(_ key: CodingKeys) -> Int? {
                // Failed calls can record null counters. A missing or malformed counter is not a measurement.
                guard container.contains(key) else { return nil }
                do {
                    let value = try container.decodeIfPresent(Int.self, forKey: key) ?? 0
                    return value >= 0 ? value : nil
                } catch {
                    return nil
                }
            }
            self.inputTokens = tokens(.inputTokens)
            self.cachedTokens = tokens(.cachedTokens)
            self.outputTokens = tokens(.outputTokens)
            let source = try? container.decodeIfPresent(String.self, forKey: .source)
            self.source = source == "t3" ? "t3" : "gx"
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
