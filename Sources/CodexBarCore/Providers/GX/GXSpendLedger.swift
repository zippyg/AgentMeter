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
        guard FileManager.default.fileExists(atPath: ledgerURL.path) else {
            throw GXUsageError.ledgerMissing(ledgerURL.path)
        }
        // The ledger only grows; refuse a pathological file rather than stall the refresh.
        let size = (try? FileManager.default.attributesOfItem(atPath: ledgerURL.path)[.size] as? Int) ?? 0
        if size > Self.maxLedgerBytes {
            throw GXUsageError.readFailed("ledger is larger than \(Self.maxLedgerBytes / 1_000_000) MB")
        }
        let data: Data
        do {
            data = try Data(contentsOf: ledgerURL)
        } catch {
            throw GXUsageError.readFailed(error.localizedDescription)
        }
        return self.summarize(data: data, monthlyCapUSD: monthlyCapUSD, now: now)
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
        var skipped = 0
        let formatter = Self.makeTimestampFormatter()

        let decoder = JSONDecoder()
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) { continue }
            guard let row = try? decoder.decode(LedgerRow.self, from: Data(line)),
                  let stamp = parseTimestamp(row.timestamp, formatter: formatter)
            else {
                skipped += 1
                continue
            }
            let parts = calendar.dateComponents([.year, .month, .day], from: stamp)
            guard parts.year == nowParts.year, parts.month == nowParts.month else { continue }

            let known = row.estimatedUSD.map { $0.isFinite && $0 >= 0 } ?? false
            let value = known ? (row.estimatedUSD ?? 0) : 0
            let unpriced = (!known || row.hasUnpricedModels) ? 1 : 0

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

        private enum CodingKeys: String, CodingKey {
            case timestamp
            case estimatedUSD = "estimated_usd"
            case unpricedModels = "unpriced_models"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.timestamp = try container.decode(String.self, forKey: .timestamp)
            // A non-numeric estimate is an unpriced call, not a bad line (same as gx.py).
            self.estimatedUSD = (try? container.decodeIfPresent(Double.self, forKey: .estimatedUSD)) ?? nil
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
