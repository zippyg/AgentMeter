#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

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
        let aggregate = try self.spendCache.load(ledgerURL)
        return self.summarize(aggregate: aggregate, monthlyCapUSD: monthlyCapUSD, now: now)
    }

    public static func summarize(data: Data, monthlyCapUSD: Double, now: Date = Date()) -> GXUsageSnapshot {
        var aggregate = SpendAggregate()
        var dayCache = LocalDayKeyCache()
        self.ingestSpendData(data, into: &aggregate, dayCache: &dayCache)
        return self.summarize(aggregate: aggregate, monthlyCapUSD: monthlyCapUSD, now: now)
    }

    private static func summarize(
        aggregate: SpendAggregate,
        monthlyCapUSD: Double,
        now: Date) -> GXUsageSnapshot
    {
        let nowDayIndex = FastISO8601Timestamp.utcDayIndex(from: now.timeIntervalSince1970)
        let nowCivil = FastISO8601Timestamp.civilFromDays(nowDayIndex)
        let monthStartDay = FastISO8601Timestamp.daysFromCivil(year: nowCivil.year, month: nowCivil.month, day: 1)
        let nextMonthYear = nowCivil.month == 12 ? nowCivil.year + 1 : nowCivil.year
        let nextMonth = nowCivil.month == 12 ? 1 : nowCivil.month + 1
        let nextMonthStartDay = FastISO8601Timestamp.daysFromCivil(year: nextMonthYear, month: nextMonth, day: 1)

        var monthUSD = 0.0
        var monthCalls = 0
        var monthUnpriced = 0
        var todayUSD = 0.0
        var todayCalls = 0
        var todayUnpriced = 0

        for dayIndex in monthStartDay..<nextMonthStartDay {
            guard let summary = aggregate.utcDays[dayIndex] else { continue }
            monthCalls += summary.calls
            monthUSD += summary.usd
            monthUnpriced += summary.unpriced
            if dayIndex == nowDayIndex {
                todayCalls = summary.calls
                todayUSD = summary.usd
                todayUnpriced = summary.unpriced
            }
        }

        let resetsAt = Date(timeIntervalSince1970: Double(nextMonthStartDay) * 86400.0)

        return GXUsageSnapshot(
            monthToDateUSD: monthUSD,
            monthCalls: monthCalls,
            monthUnpricedCalls: monthUnpriced,
            todayUSD: todayUSD,
            todayCalls: todayCalls,
            todayUnpricedCalls: todayUnpriced,
            monthlyCapUSD: monthlyCapUSD,
            skippedLines: aggregate.skipped,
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

        var stats: [String: GXAnalytics.Day] = [:]
        if let spend {
            for (day, dayStats) in spend.localDayStats where (start...today).contains(day) {
                stats[day] = dayStats
            }
        }
        if let lanes {
            for (day, counts) in lanes.localDays where (start...today).contains(day) {
                var dayStats = stats[day] ?? .init(date: day)
                dayStats.completedLanes += counts.completed
                dayStats.successfulLanes += counts.successful
                stats[day] = dayStats
            }
        }

        let matchingKeys = (spend?.localDaily.keys.filter { (start...today).contains($0.day) } ?? []).sorted {
            ($0.day, $0.model, $0.unpriced ? 1 : 0) < ($1.day, $1.model, $1.unpriced ? 1 : 0)
        }
        let entries: [CostUsageDailyReport.Entry] = matchingKeys.map { key in
            let totals = spend!.localDaily[key]!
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
                    return .init(
                        modelName: source, costUSD: part.cost, totalTokens: part.tokens,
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

    // MARK: - Compact Aggregates (replaces raw row retention in RAM)

    private struct UTCDaySummary: Sendable {
        var calls: Int = 0
        var unpriced: Int = 0
        var usd: Double = 0
    }

    private struct AnalyticsKey: Hashable, Sendable {
        let day: String
        let model: String
        let unpriced: Bool
    }

    private struct SourcePart: Sendable {
        var tokens: Int = 0
        var cost: Double = 0
        var calls: Int = 0
    }

    private struct AnalyticsTotals: Sendable {
        var input = 0
        var cached = 0
        var output = 0
        var cost = 0.0
        var calls = 0
        /// Per caller: "gx" for gx CLI calls, "t3" for T3 Code's Neon turns.
        var bySource: [String: SourcePart] = [:]

        mutating func add(input: Int, cached: Int, output: Int, cost: Double, source: String) {
            var part = self.bySource[source] ?? SourcePart()
            part.tokens += input + cached + output
            part.cost += cost
            part.calls += 1
            self.bySource[source] = part
            self.input += input
            self.cached += cached
            self.output += output
            self.cost += cost
            self.calls += 1
        }
    }

    private struct SpendAggregate: LedgerAggregate {
        var utcDays: [Int64: UTCDaySummary] = [:]
        var localDayStats: [String: GXAnalytics.Day] = [:]
        var localDaily: [AnalyticsKey: AnalyticsTotals] = [:]
        var totalTokens: Int = 0
        var skipped: Int = 0

        mutating func ingestLine(_ line: Data, dayCache: inout LocalDayKeyCache) {
            guard let parsed = GXSpendLedger.parseSpendLine(line) else {
                self.skipped += 1
                return
            }
            if !parsed.isUltra {
                let utcDay = FastISO8601Timestamp.utcDayIndex(from: parsed.epochSeconds)
                var daySummary = self.utcDays[utcDay] ?? UTCDaySummary()
                daySummary.calls += 1
                daySummary.usd += parsed.estimatedUSD ?? 0
                if parsed.isUnpriced { daySummary.unpriced += 1 }
                self.utcDays[utcDay] = daySummary
            }

            let input = parsed.inputTokens
            let cached = parsed.cachedTokens
            let output = parsed.outputTokens
            guard input <= Int.max - self.totalTokens,
                  cached <= Int.max - self.totalTokens - input,
                  output <= Int.max - self.totalTokens - input - cached
            else { return }

            let tokens = input + cached + output
            self.totalTokens += tokens
            let day = dayCache.dayKey(forEpochSeconds: parsed.epochSeconds)
            let cost = parsed.isUltra ? 0 : (parsed.estimatedUSD ?? 0)
            let usage = GXAnalytics.Calls(
                count: 1,
                tokens: tokens,
                costUSD: cost,
                unpriced: parsed.isUnpriced ? 1 : 0)
            var dayStats = self.localDayStats[day] ?? .init(date: day)
            dayStats.record(usage, ultra: parsed.isUltra, overflow: parsed.isOverflow)
            self.localDayStats[day] = dayStats

            let key = AnalyticsKey(day: day, model: parsed.model ?? "Unattributed model", unpriced: parsed.isUnpriced)
            var totals = self.localDaily[key] ?? AnalyticsTotals()
            totals.add(input: input, cached: cached, output: output, cost: cost, source: parsed.source)
            self.localDaily[key] = totals
        }
    }

    private struct LaneDayCounts: Sendable {
        var completed: Int = 0
        var successful: Int = 0
    }

    private struct LaneAggregate: LedgerAggregate {
        var localDays: [String: LaneDayCounts] = [:]
        var skipped: Int = 0

        mutating func ingestLine(_ line: Data, dayCache: inout LocalDayKeyCache) {
            guard let parsed = GXSpendLedger.parseLaneLine(line) else {
                self.skipped += 1
                return
            }
            let day = dayCache.dayKey(forEpochSeconds: parsed.epochSeconds)
            var counts = self.localDays[day] ?? LaneDayCounts()
            counts.completed += 1
            if parsed.exitCode == 0 { counts.successful += 1 }
            self.localDays[day] = counts
        }
    }

    private protocol LedgerAggregate: Sendable {
        init()
        mutating func ingestLine(_ line: Data, dayCache: inout LocalDayKeyCache)
    }

    // MARK: - Fast JSON Line Parsers

    private struct ParsedSpendLine {
        let epochSeconds: TimeInterval
        let estimatedUSD: Double?
        let isUnpriced: Bool
        let model: String?
        let inputTokens: Int
        let cachedTokens: Int
        let outputTokens: Int
        let source: String
        let isUltra: Bool
        let isOverflow: Bool
    }

    private struct ParsedLaneLine {
        let epochSeconds: TimeInterval
        let exitCode: Int
    }

    @inline(__always)
    private static func isNSBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func parseExactInt(_ num: NSNumber) -> Int? {
        guard !self.isNSBoolean(num) else { return nil }
        if !CFNumberIsFloatType(num) {
            if num.compare(NSNumber(value: Int.min)) == .orderedAscending
                || num.compare(NSNumber(value: Int.max)) == .orderedDescending
            {
                return nil
            }
            return num.intValue
        }
        return Int(exactly: num.doubleValue)
    }

    private static func parseOptionalNonNegativeInt(_ raw: Any?) -> (valid: Bool, value: Int) {
        guard let raw, !(raw is NSNull) else { return (true, 0) }
        guard let num = raw as? NSNumber, let value = self.parseExactInt(num), value >= 0 else {
            return (false, 0)
        }
        return (true, value)
    }

    private static func parseOptionalString(_ raw: Any?) -> (valid: Bool, value: String?) {
        guard let raw, !(raw is NSNull) else { return (true, nil) }
        guard let str = raw as? String else { return (false, nil) }
        return (true, str)
    }

    private static func parseSpendLine(_ line: Data) -> ParsedSpendLine? {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        guard let rawTimestamp = obj["timestamp"] as? String,
              let epoch = FastISO8601Timestamp.parseEpochSeconds(
                  rawTimestamp,
                  trimWhitespace: true,
                  allowSpaceSeparator: true,
                  defaultUTCIfNoOffset: true)
                  ?? Self.parseTimestamp(rawTimestamp)?.timeIntervalSince1970
        else { return nil }

        let modelRes = self.parseOptionalString(obj["model"])
        guard modelRes.valid else { return nil }
        let model = modelRes.value.flatMap { $0.isEmpty ? nil : $0 }

        let inputRes = self.parseOptionalNonNegativeInt(obj["input_tokens"])
        guard inputRes.valid else { return nil }
        let cachedRes = self.parseOptionalNonNegativeInt(obj["cached_tokens"])
        guard cachedRes.valid else { return nil }
        let outputRes = self.parseOptionalNonNegativeInt(obj["output_tokens"])
        guard outputRes.valid else { return nil }

        let sourceRes = self.parseOptionalString(obj["source"])
        guard sourceRes.valid else { return nil }
        let labelRes = self.parseOptionalString(obj["label"])
        guard labelRes.valid else { return nil }
        let source = (sourceRes.value == "t3" || labelRes.value == "t3-neon") ? "t3" : "gx"

        let engineRes = self.parseOptionalString(obj["engine"])
        guard engineRes.valid else { return nil }
        let isUltra = engineRes.value == "agy"

        let isOverflow: Bool
        if let rawOverflow = obj["overflow"], !(rawOverflow is NSNull) {
            guard let num = rawOverflow as? NSNumber, self.isNSBoolean(num) else { return nil }
            isOverflow = num.boolValue && !isUltra
        } else {
            isOverflow = false
        }

        // A non-numeric estimate is an unpriced call, not a bad line (same as gx.py).
        let estimatedUSD: Double? = if let rawEst = obj["estimated_usd"] as? NSNumber, !self.isNSBoolean(rawEst) {
            {
                let v = rawEst.doubleValue
                return (v.isFinite && v >= 0) ? v : nil
            }()
        } else {
            nil
        }

        let hasUnpricedModels: Bool = if let list = obj["unpriced_models"] as? [Any] {
            !list.isEmpty
        } else if let str = obj["unpriced_models"] as? String {
            !str.isEmpty
        } else {
            false
        }

        let isUnpriced = !isUltra && (estimatedUSD == nil || hasUnpricedModels)

        return ParsedSpendLine(
            epochSeconds: epoch,
            estimatedUSD: estimatedUSD,
            isUnpriced: isUnpriced,
            model: model,
            inputTokens: inputRes.value,
            cachedTokens: cachedRes.value,
            outputTokens: outputRes.value,
            source: source,
            isUltra: isUltra,
            isOverflow: isOverflow)
    }

    private static func parseLaneLine(_ line: Data) -> ParsedLaneLine? {
        guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let rawEnd = obj["end"] as? String,
              let epoch = FastISO8601Timestamp.parseEpochSeconds(
                  rawEnd,
                  trimWhitespace: true,
                  allowSpaceSeparator: true,
                  defaultUTCIfNoOffset: true)
                  ?? Self.parseTimestamp(rawEnd)?.timeIntervalSince1970,
              let rawExit = obj["exit"] as? NSNumber,
              let exitCode = self.parseExactInt(rawExit)
        else { return nil }
        return ParsedLaneLine(epochSeconds: epoch, exitCode: exitCode)
    }

    @inline(__always)
    private static func isBlankLine(_ slice: Data.SubSequence) -> Bool {
        slice.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
    }

    private static func ingestSpendData(_ data: Data, into aggregate: inout SpendAggregate, dayCache: inout LocalDayKeyCache) {
        self.ingestData(data, into: &aggregate, dayCache: &dayCache)
    }

    private static func ingestData<A: LedgerAggregate>(_ data: Data, into aggregate: inout A, dayCache: inout LocalDayKeyCache) {
        var start = data.startIndex
        let end = data.endIndex
        while start < end {
            let nl = data[start..<end].firstIndex(of: 0x0A) ?? end
            let line = data[start..<nl]
            if !line.isEmpty, !self.isBlankLine(line) {
                autoreleasepool {
                    aggregate.ingestLine(Data(line), dayCache: &dayCache)
                }
            }
            start = nl < end ? data.index(after: nl) : end
        }
    }

    // MARK: - Incremental Append-Only Ledger Cache

    private static let spendCache = IncrementalLedgerCache<SpendAggregate>()
    private static let laneCache = IncrementalLedgerCache<LaneAggregate>()

    /// Reset caches (used by tests covering truncation, rotation, and cold-load behaviour).
    package static func resetCachesForTesting() {
        self.spendCache.reset()
        self.laneCache.reset()
    }

    /// Incremental append-only cache that retains only compact daily aggregates in RAM
    /// instead of raw JSONL rows. Handles appends, partial trailing lines, truncation,
    /// in-place rewrites, and file rotation / inode changes safely by verifying a full
    /// SHA-256 checksum of the committed prefix before reusing cached aggregates.
    private final class IncrementalLedgerCache<Aggregate: LedgerAggregate>: @unchecked Sendable {
        private static var readChunkSize: Int { 256 * 1024 }

        private struct Entry {
            let url: URL
            let mtimeSec: Int
            let mtimeNsec: Int
            let ctimeSec: Int
            let ctimeNsec: Int
            let fileSize: Int
            let inode: UInt64
            let timeZone: TimeZone
            /// Byte offset immediately after the last newline committed into `committed`.
            let parsedOffset: Int64
            /// Incremental SHA-256 state and finalized digest of bytes `0..<parsedOffset`.
            let prefixHasher: SHA256
            let prefixDigest: SHA256.Digest
            let committed: Aggregate
            /// `committed` plus any trailing incomplete line after `parsedOffset`.
            let effective: Aggregate
        }

        private let lock = NSLock()
        private var cached: Entry?

        func reset() {
            self.lock.withLock { self.cached = nil }
        }

        func load(_ url: URL) throws -> Aggregate {
            try self.lock.withLock {
                var st = stat()
                if stat(url.path, &st) != 0 {
                    let err = errno
                    if err == ENOENT || err == ENOTDIR {
                        if self.cached?.url == url { self.cached = nil }
                        throw GXUsageError.ledgerMissing(url.path)
                    }
                    throw GXUsageError.readFailed(String(cString: strerror(err)))
                }

                let size64 = Int64(st.st_size)
                guard size64 <= Int64(GXSpendLedger.maxLedgerBytes) else {
                    throw GXUsageError.readFailed("ledger is larger than \(GXSpendLedger.maxLedgerBytes / 1_000_000) MB")
                }
                let size = Int(size64)
                #if canImport(Darwin)
                let modified = st.st_mtimespec, changed = st.st_ctimespec
                #else
                let modified = st.st_mtim, changed = st.st_ctim
                #endif
                let mtimeSec = modified.tv_sec
                let mtimeNsec = modified.tv_nsec
                let ctimeSec = changed.tv_sec
                let ctimeNsec = changed.tv_nsec
                let inode = st.st_ino
                let timeZone = TimeZone.current

                if let entry = self.cached,
                   entry.url == url,
                   entry.inode == inode,
                   entry.fileSize == size,
                   entry.mtimeSec == mtimeSec,
                   entry.mtimeNsec == mtimeNsec,
                   entry.ctimeSec == ctimeSec,
                   entry.ctimeNsec == ctimeNsec,
                   entry.timeZone == timeZone
                {
                    return entry.effective
                }

                let handle: FileHandle
                do {
                    handle = try FileHandle(forReadingFrom: url)
                } catch {
                    throw GXUsageError.readFailed(error.localizedDescription)
                }
                defer { try? handle.close() }

                var committed = Aggregate()
                var startOffset: Int64 = 0
                var hasher = SHA256()

                if let entry = self.cached,
                   entry.url == url,
                   entry.inode == inode,
                   entry.timeZone == timeZone,
                   entry.parsedOffset > 0,
                   size64 >= entry.parsedOffset,
                   (size > entry.fileSize || Int64(entry.fileSize) > entry.parsedOffset),
                   self.prefixChecksumMatches(
                       handle: handle,
                       offset: entry.parsedOffset,
                       expectedDigest: entry.prefixDigest)
                {
                    committed = entry.committed
                    startOffset = entry.parsedOffset
                    hasher = entry.prefixHasher
                }

                var dayCache = LocalDayKeyCache()
                let parsed = try self.scanFrom(
                    handle: handle,
                    startOffset: startOffset,
                    committed: &committed,
                    priorHasher: hasher,
                    dayCache: &dayCache)

                self.cached = Entry(
                    url: url,
                    mtimeSec: mtimeSec,
                    mtimeNsec: mtimeNsec,
                    ctimeSec: ctimeSec,
                    ctimeNsec: ctimeNsec,
                    fileSize: size,
                    inode: inode,
                    timeZone: timeZone,
                    parsedOffset: parsed.newOffset,
                    prefixHasher: parsed.hasher,
                    prefixDigest: parsed.digest,
                    committed: committed,
                    effective: parsed.effective)
                return parsed.effective
            }
        }

        private func prefixChecksumMatches(
            handle: FileHandle,
            offset: Int64,
            expectedDigest: SHA256.Digest) -> Bool
        {
            guard offset > 0 else { return true }
            do {
                try handle.seek(toOffset: 0)
                var hasher = SHA256()
                var remaining = offset
                while remaining > 0 {
                    let toRead = Int(min(Int64(Self.readChunkSize), remaining))
                    guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                        return false
                    }
                    hasher.update(data: chunk)
                    remaining -= Int64(chunk.count)
                }
                return hasher.finalize() == expectedDigest
            } catch {
                return false
            }
        }

        private func scanFrom(
            handle: FileHandle,
            startOffset: Int64,
            committed: inout Aggregate,
            priorHasher: SHA256,
            dayCache: inout LocalDayKeyCache) throws -> (
                newOffset: Int64,
                hasher: SHA256,
                digest: SHA256.Digest,
                effective: Aggregate)
        {
            do {
                try handle.seek(toOffset: UInt64(startOffset))
            } catch {
                throw GXUsageError.readFailed(error.localizedDescription)
            }

            var pending = Data()
            var committedOffset = startOffset
            var hasher = priorHasher

            while true {
                let chunk: Data?
                do {
                    chunk = try handle.read(upToCount: Self.readChunkSize)
                } catch {
                    throw GXUsageError.readFailed(error.localizedDescription)
                }
                guard let chunk, !chunk.isEmpty else { break }

                pending.append(chunk)
                var cursor = pending.startIndex
                let end = pending.endIndex
                while cursor < end, let nl = pending[cursor..<end].firstIndex(of: 0x0A) {
                    let line = pending[cursor..<nl]
                    let lineByteLength = Int64(pending.distance(from: cursor, to: nl) + 1)
                    if !line.isEmpty, !GXSpendLedger.isBlankLine(line) {
                        autoreleasepool {
                            committed.ingestLine(Data(line), dayCache: &dayCache)
                        }
                    }
                    committedOffset += lineByteLength
                    cursor = pending.index(after: nl)
                }
                if cursor > pending.startIndex {
                    hasher.update(data: pending[pending.startIndex..<cursor])
                    pending = cursor == end ? Data() : Data(pending[cursor..<end])
                }
            }

            var effective = committed
            if !pending.isEmpty, !GXSpendLedger.isBlankLine(pending[...]) {
                autoreleasepool {
                    effective.ingestLine(pending, dayCache: &dayCache)
                }
            }
            let digestCopy = hasher
            return (committedOffset, hasher, digestCopy.finalize(), effective)
        }
    }

    /// Accepts Python isoformat output: any number of fractional digits and a Z or +HH:MM offset.
    /// A timestamp with no offset is read as UTC (gx always writes UTC).
    static func parseTimestamp(_ raw: String, formatter: ISO8601DateFormatter? = nil) -> Date? {
        if let parsed = FastISO8601Timestamp.parseDate(
            raw,
            trimWhitespace: true,
            allowSpaceSeparator: true,
            defaultUTCIfNoOffset: true)
        {
            return parsed
        }
        // Fallback only for exotic ISO-8601 shapes outside the fast ASCII grammar.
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
            guard !digits.isEmpty, let value = Double("0." + digits.prefix(6)) else { return nil }
            fraction = value
            text.removeSubrange(dot..<end)
        }

        let timePart = text.drop(while: { $0 != "T" }).dropFirst()
        if !timePart.contains("Z"), !timePart.contains("+"), !timePart.contains("-") {
            text += "Z"
        }

        let fmt = formatter ?? Self.makeTimestampFormatter()
        return fmt.date(from: text)?.addingTimeInterval(fraction)
    }

    static let maxLedgerBytes = 64_000_000

    /// Built once per summary and reused for every row, not once per row.
    static func makeTimestampFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }
}
